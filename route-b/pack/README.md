# 路线乙打包工具（route-b/pack）

> 状态：ramdisk cpio/lz4 闭环、整镜像段拼回（`pack_vb.py`）、depmod/strip/merge 草案、
> vendor_dlkm ext4 重打、FEC 兼容垫片（`fec_compat.py`）、主 vbmeta descriptor 重组
> （`rebuild_vbmeta.py`）均已本地干跑/演练通过；AVB 签名定型与真机首验待 runner/用户。
> 本目录所有工具只做解包/打包演练，不执行任何刷写。

## vb_ramdisk.py

vendor_boot.img ramdisk 读写库 + 自检入口。

### 已核实布局（见 `../../artifact/ROUTE_B_PACKAGING_PLAN.txt` §2.5）
- VNDRBOOT v4，page 4096；ramdisk 为 lz4 legacy cpio（magic `02 21 4c 18`）。
- cpio newc，ko 平铺 `lib/modules/`；索引 modules.dep/alias/softdep/load/load.recovery/blocklist。
- 条目简单：334 文件 + 4 目录 + 1 trailer，无符号链接、无设备节点，uid/gid 全 0。

### 提供的能力
- `legacy_decompress(stream)` / `legacy_compress(raw)`：lz4 legacy 逐块（块上限 8MB）解压/压缩。
- `cpio_parse(data)` → 条目列表（name/ino/mode/uid/gid/nlink/mtime/size/dev/rdev/chksum/content）。
- `cpio_build(entries)` → newc cpio 字节流。
- `dump_tree(entries, dir)`：解目录树 + `.cpio-manifest.json` 元数据。
- `load_tree(dir)`：按 manifest 重建条目（内容以磁盘文件为准）。
- `extract_ramdisk(img_path)` → `(img, cpio_bytes, (ramdisk_off, ramdisk_end))`。

### 自检（对原厂 stock/vendor_boot.img）
```
python3 vb_ramdisk.py ../../stock/vendor_boot.img
```
预期输出：
- `cpio round-trip OK: 339 条目逐一致`
- `lz4 legacy round-trip OK: ... 解压逐字节一致`
- `目录树 dump/load round-trip OK: 条目/权限/内容逐一致`

### 替换 ko/索引的后续用法（打包阶段）
1. `extract_ramdisk` 取 cpio → `dump_tree` 解出目录树。
2. 替换 `lib/modules/` 下 ko 与索引（dep/alias/softdep 由 depmod 生成，路径前缀 `/lib/modules/<ko>`）。
3. `load_tree` 重建条目 → `cpio_build` → `legacy_compress` → 交整镜像拼回工具替换 ramdisk 段。

## zip7_list.py

7z 尾目录定向解析器（**不下载/不解压归档文件数据**，只读尾部目录头）。Range 取签名头 →
EncodedHeader → 目录压缩流 → LZMA1 raw 解压主目录，列出每个条目所属 solid block、解压大小、块内次序。

- 在线：`python3 zip7_list.py --url "<临时直链>" --csv out.csv`（rkey/fldc 短期有效）。
- 离线：`python3 zip7_list.py --header <解压后目录头.bin> --csv out.csv`。
- 本对象结论：3 solid block；super_1..4 在 block0（4.19GiB），super_5..7 在 block1（652MiB），
  block2 仅 QPST Windows 工具。solid LZMA 不可分片定向提取，取 super 基本等于下整包。
  清单见 `../../artifact/layout-review/zip7_block_mapping.csv`，缓存头在 `../../artifact/layout-review/zip7-cache/`。

## pack_vb.py

vendor_boot.img 整镜像段拼回工具（VNDRBOOT v4，page 4096）。在 vb_ramdisk.py 的 ramdisk 闭环之上，
负责分段解析与按页对齐重排：header → ramdisk → dtb → ramdisk table → bootconfig → AVB0 blob → 零填充 → AVBf footer。

### 已实测核对的字段（原厂 stock/vendor_boot.img）
- header（小端）：version@0x08、page@0x0c、vendor_ramdisk_size@0x18、header_size@0x830、dtb_size@0x834、
  dtb_addr@0x838(u64)、table_size@0x840、entry_num@0x844、entry_size@0x848、bootconfig_size@0x84c。
- table entry：`u32 ramdisk_size, u32 ramdisk_offset, u32 type, u8 name[32]`，entry_size=108。
- footer（AVBf，**大端**）：original_image_size@0x0c、vbmeta_offset@0x14、vbmeta_size@0x1c；AVB0 blob 仅 640B，其后到 footer 为零填充。
- 段边界与实测 magic 逐一对上：ramdisk@4096、DTB@10,919,936、AVB0@17,055,744、footer@100,663,232。

### 能力与自检
- `parse(img)` → 各段字节 + header/footer 字段；`rebuild(parsed, new_ramdisk=...)` → 重排镜像。
- 替换 ramdisk 时自动同步 header `vendor_ramdisk_size` 与 table 首条目 `ramdisk_size/offset`，
  后续 dtb/table/bootconfig/AVB blob 顺移保留，footer `original_image_size/vbmeta_offset` 跟随重算，分区总尺寸不变。
- 自检：`python3 pack_vb.py ../../stock/vendor_boot.img`
  - 无改动重排逐字节一致；同内容替换 ramdisk 路径一致；变长/变短后 dtb/bootconfig/avb 段指纹不变，table 仅 size 字段更新。

### 已知边界（打包阶段处理）
- **不重算 AVB**：AVB0 blob 内部记录各段哈希/偏移，替换 ramdisk 后校验会失效；届时需重算 AVB 或配合 vbmeta 关校验。
- table 仅同步首条目（本机 entry_num=1）；多 ramdisk 片段场景需扩展逐条同步。

## depmod_index.sh

depmod 索引生成的 CI 候选草案（方案 C1）。`depmod_index.sh <release_dir> [dep_prefix] [out_dir]`：
从 ko vermagic 提取 release 名 → 搭 `lib/modules/<release>/` staging → `depmod -b staging -F System.map <release>`
→ 回收 `modules.dep/alias/softdep`；dep 行前缀归一化为 `<prefix>/`（默认 `/lib/modules`，原厂 ramdisk 口径）。

- 本地干跑：release 提取、383 ko 识别、dep 前缀 sed 归一化均正确；无 kmod 时 warning 降级 exit 0，不阻断 ko 收集。
- 进 CI 前待验证：runner 是否带 kmod；x86_64 depmod 解析 aarch64 ko 是否正确；输出注释头/字段顺序是否与原厂一致。
- vendor_dlkm 侧前缀 `/vendor/lib/modules`（镜像布局已核：`/lib/modules` 平铺）。

## strip_ko.sh

ko strip-debug 打包前置（`strip_ko.sh <release_dir> [out_subdir]`，默认子目录 `strip-ko/`）。
- raw ko 保留在 `ko/` 供 audit/符号复核；strip 产物另置 `strip-ko/`，附 `strip_size.tsv`（basename.raw.strip 三列）与 `strip-strip.log`。
- 只去 `.debug_*` 段，保留 `.modinfo/.symtab/__versions/__ksymtab*/重定位节`；**不用** `--strip-unneeded`（REL ko 去本地符号有破坏重定位风险）。
- 工具优先级：`llvm-strip --strip-debug` → `aarch64-linux-gnu-strip --strip-debug` → `objcopy -I elf64-little -O elf64-little --strip-debug`（通用 ELF 后端兜底）；不调裸 `strip`（未编 aarch64 后端的 host binutils 报 format 错）。
- 工具缺失/个别 ko 失败降级 warning，不阻断产物收集。#17 离线实测：385/385 成功，全量 1130.4→72.4 MiB；runner 侧应优先 llvm-strip 复跑确认。

## merge_load_lists.py

load 清单合并（打包机侧工具，`merge_load_lists.py --release <dir> --factory-first <...> --factory-recovery <...> --factory-dlkm <...> --out <dir>`）。
- 以产物现有 load 清单为基底，按原厂真机索引补回「已编出 ∩ 原厂列出 − 基底已有」的 ko；未编出项（blocklist 测试模块、未载 WLAN 变体）跳过。
- 输入 `built-modules.list` + 三档 `modules.load.*` + 原厂三份索引；输出合并后三档清单 + `merge-report.txt`。
- **定位打包机侧**：原厂索引（rom_config/、dlkm-index/）当前在本地 artifact，不绑进可编译树；CI 收集段仍只复制社区设备树清单。
- #17 干跑：first_stage 无追加；recovery 补 smsc/smsc95xx/nt36523-spi 全覆盖原厂；dlkm 补同 3 个，跳过 mmrm_test_module、qca_cld3_kiwi。

## filter_idx.py

模块索引按侧过滤与前缀归一化（depmod 不可用时的兜底）。
`filter_idx.py --release <dir> --side-list <side.txt> --out <stage_dir> [--dep-prefix /vendor/lib/modules]`。
- dep：主条目 ∈ side 才保留；依赖项仅留同侧 ko，字段归一化到 `/vendor/lib/modules/`；跨侧依赖
  （ramdisk 基础 ko / built-in）按原厂口径不列本侧 dep。
- alias/softdep：按所属侧过滤，保持裸名（原厂口径）；注释行/空行透传。
- 双侧 dep 已核验自洽：dlkm 引用全在 `/vendor/lib/modules`、ram 全在 `/lib/modules`，无跨侧；
  打包机有 kmod 时优先在 staging 内重新 depmod，本脚本不替代 depmod 的依赖拓扑计算。
- r18 产物 + 279 侧清单干跑：dep 279 / alias 452 / softdep 15。

## pack_dlkm_img.sh

vendor_dlkm.img 重打模块草案（P1）。把 dlkm 侧 ko + 索引按原厂 ext4 布局铺排，打数据镜像；
`--avb` 时调 avbtool 追加 hashtree/FEC/footer。
- 用法：`pack_dlkm_img.sh --release <dir> --side-list <dlkm_side.txt> [--strip-dir <dir>]
  [--factory-blocklist <file>] [--factory-etc <etc_dir>] --out <dir> [--avb] [--img-cap <bytes>]`。
- `/etc` 元数据：`--factory-etc` 指向原厂解包的 etc 目录（build.prop / NOTICE.xml.gz /
  fs_config_dirs / fs_config_files）；属主/selinux 随 staging 递归覆盖。素材留存打包侧
  artifact，不入仓；未提供时降级 warning，staging 不带 /etc（不阻断镜像产出）。
- 布局对齐原厂 dm-5 实体：`/lib/modules/` 平铺 ko + `modules.dep/alias/load/softdep/blocklist`，
  无 `<release>` 版本子目录；ext4 4K 块、卷名 vendor_dlkm、`-m 0`、`^has_journal`（原厂无日志）。
- dep/alias/softdep 由 `filter_idx.py` 按 side-list 过滤生成（dep 归一化 `/vendor/lib/modules`，
  alias/softdep 裸名）；load 复制 `modules.load.vendor_dlkm`；blocklist 取 `--factory-blocklist`。
- 容量闸门：stage 4K 对齐后 ≤ 数据区 121,085,952 B；超界退出 2，需 lpunpack/lpmake 扩 super。
- AVB 基线（实体解出）：sha256、block 4096、fec_roots=2；salt 重建时新生成，不复用原厂 digest。
- #17 干跑：279 ko + 5 索引入镜像，stage 66.7 MiB、ext4 75.1 MiB，远低于整卷 117.4 MiB。
- superblock 已对照原厂 dm-10 实测对齐：features（关 journal/64bit/flex_bg/csum/resize_inode、
  开 uninit_bg）、signed_directory_hash、inode 320/256、block 4096、reserved 0；唯一差
  shared_blocks（后处理特性，创建时不可开）。
- runner 待验证：属主 root/root（chown 段本地非 root 降级）、vendor_file:s0 xattr、
  dep 前缀 `/vendor/lib/modules`、avbtool 复核 descriptor。

## fec_compat.py

AVB/dm-verity FEC 纯 Python 兼容编码器（垫片）。官方 `fec` 二进制依赖 Android 专有库在
打包环境凑不齐，本垫片复刻 RS(255,255-roots) 编码、4096 块交错与 footer 格式，接口对齐
avbtool 外部 fec 调用：`--print-fec-size <size> --roots <n>`、`--encode --roots <n> <in> <out>`。

- 参数：GF(256) poly 0x11d、fcr 0、prim 1；RS(255,255-roots)；块 4096；roots 默认 2。
- footer：magic `0xFECFECFE`、`<LLLLLQ32s>` header 60 B，头尾各一份副本，SHA256(fec 数据)。
- 自检：`python3 fec_compat.py --selftest` —— GF 双射、各 roots 随机码字 syndrome 全 0、
  注入错码可检出、footer 字段回读自洽。
- 打包脚本接入：优先系统 `fec`，缺省回退同目录本垫片（mktemp 包装成 `fec` 命令进 PATH），
  再缺才 `--do_not_generate_fec` 降级。
- 遗留：解码侧纠错未做本地回环，与内核 dm-verity-fec 的纠错兼容性须真机验；FEC 仅冗余，
  不参与 verity 完整性判定，不阻塞启动判定。

## rebuild_vbmeta.py

主 vbmeta descriptor 重组（不签名草案）。重打 vendor_dlkm（及 boot/vendor_boot/dtbo）后其
digest/tree/FEC 布局改变，主 vbmeta 中对应条目须同步。复用 avbtool
`--include_descriptors_from_image` 聚合：旧主 vbmeta 带入未改动分区的 Hash/Hashtree/Chain、
全部 Prop；新打镜像同名覆盖对应条目。

- 用法：`rebuild_vbmeta.py --base-vbmeta <stock_vbmeta.img> --dlkm-image <vendor_dlkm_full.img>
  [--extra-image <new_boot.img> ...] --output <new_vbmeta.img>
  [--algorithm NONE] [--key <priv>] [--avbtool <path>]`。
- 前置回读：打印旧→新各分区的 image_size/tree/fec/digest 对照；重组后断言 digest 已更新、
  其余分区条目无丢失。
- 覆盖范围：`--dlkm-image` 同步 vendor_dlkm Hashtree；`--extra-image` 可重复传入，同步已重打的
  boot / vendor_boot / dtbo Hash descriptor。odm / vendor 本路线不改，不传即保留旧条目。
- **Prop 重复口径**：avbtool 对无 `partition_name` 的 Prop 不去重，include 新镜像会把其 footer
  内嵌 Prop 一并 extend（本路线 fingerprint/patch 未变，重复值相同，libavb 取首条生效，不影响
  校验）；脚本回读检测，取值冲突即报错、同值重复仅 warning。定型期若要精简 vbmeta，可先构造
  descriptor-only 临时镜像再 include。
- 签名：缺省 NONE 未签名。设备固化原厂 RSA4096 公钥（sha1 `2597c218…`），NONE/testkey 验不过；
  正式定型需原厂私钥（本机无），或解锁 BL 关校验临时引导——真机环节由用户执行。
- 本地演练（NONE）：旧 vbmeta + 新 dlkm（含 extra boot）重组成功，digest 落地，其余条目保留。

## audit_undef_syms.py

全量 ko 未定义符号悬空静态核查。遍历 `release/ko/*.ko`，取 `.symtab` 的 SHN_UNDEF 符号为需求，
供给 = vmlinux `System.map` ∪ 各 ko `__ksymtab_strings`（EXPORT_SYMBOL）；差集即悬空符号。

- 运行：`python3 audit_undef_syms.py [release_dir]`（不传参取 `$RELEASE_DIR` 或本地 r16 默认路径；CI 传 `$REL`）。
- 有悬空符号退出码 1，无 ko/缺依赖降级退出 0 并 warning。
- r16 结果：383 ko 未定义符号全部有供给，无真悬空；相机族 11 ko 悬空=0，二阶依赖 14 ko 全编出（见方案 C8）。
- **口径注意**：r16 回收的 `Module.symvers` 未并入 external ko 导出，不能当整套白名单；本脚本不依赖它，仅作旁证打印。
- 局限：只判符号名是否存在，不校 CRC/vermagic；跨 ko 是否允许引用以 EXPORT_SYMBOL 为准（已按 ksymtab 收紧）。

## 打包机依赖与执行顺序

CI（`build-eth.yml`/`build-eth.sh`）只负责编译并回收 release 子集（Image/ko/符号/`.config`/
索引/audit），不打镜像；下列工具在打包机侧另跑。

### 打包机依赖

| 依赖 | 用途 | 缺失兜底 |
|---|---|---|
| `e2fsprogs`（mke2fs/debugfs/e2fsck 1.46.5） | 打 ext4 vendor_dlkm 镜像 | 无替代，必须装 |
| `avbtool` | hashtree/FEC footer、vbmeta 重组 | 可用仓内回收的 `tools/avbtool.py`（python3 调）；打包脚本 `--avbtool` 指定路径 |
| `kmod`（depmod/modinfo） | 真实依赖拓扑重算 | 缺则 `filter_idx.py` 兜底（跨侧剥除为简化口径） |
| `openssl` | FEC salt 生成 | 缺则脚本回退全 0 salt |
| `attr`（setfattr） | SELinux xattr | 缺则 Python `os.setxattr` 兜底（需 root/CAP_SYS_ADMIN） |
| `fec`（系统二进制） | FEC 编码 | 缺则 `fec_compat.py` 垫片；再缺 `--do_not_generate_fec` |
| python3 + lz4 | cpio/lz4 ramdisk、脚本运行 | — |

### 建议执行顺序（打包机侧，不刷机）

1. **回收 CI release 子集**：`Image`、`ko/`、`strip-ko/`、`System.map`、`Module.symvers`、
   `.config`、三档 `modules.load.*`、built-modules.list。
2. **分流双侧**：按 `ko_split.json` 的 `ram_side` / `dlkm_side` 切分；depmod 双侧各跑一次
   （ramdisk 前缀 `/lib/modules`，dlkm 前缀 `/vendor/lib/modules`）。
3. **vendor_dlkm 镜像**：`pack_dlkm_img.sh --release <dir> --side-list <dlkm_side.txt>
   --factory-etc <原厂解包 etc> --strip-dir <strip-ko> --out <dir> --avb`，出裸 ext4 + 整卷。
4. **ramdisk / vendor_boot**：`vb_ramdisk.py` 换 ko/索引 → `pack_vb.py` 拼回 vendor_boot。
5. **boot**：`patch-boot.py` 换核（模式 A 原地覆盖；新内核更大走模式 B 重建布局）。
6. **主 vbmeta 重组**：`rebuild_vbmeta.py --base-vbmeta <stock_vbmeta.img>
   --dlkm-image <新 dlkm 整卷> [--extra-image <新 boot.img> --extra-image <新 vendor_boot.img>
   --extra-image <新 dtbo.img>] --output <new_vbmeta.img>`；各重打镜像的 Hash/Hashtree 条目
   随之一并 include 覆盖，odm/vendor 保留旧条目。
7. **签名/校验**：签名路径定型前，vbmeta 出 NONE；真机临时引导用 `--disable-verity
   --disable-verification` 关校验，固化须签名配套（真机环节，用户执行）。

## 待办
- ~~vendor_dlkm.img 解包/重打~~：dm-10/dm-5 整卷已取回解包（见 artifact 两份 review），
  布局/AVB 基线核对闭合；重打模块 `pack_dlkm_img.sh` 已落地并干跑通过；主 vbmeta 重组
  `rebuild_vbmeta.py` 草案本地演练通过。剩余 runner 侧：feature/属主/xattr 对齐、avbtool
  重建树/FEC 实跑、boot/vendor_boot Hash 条目随新镜像回算。
- depmod 双侧分流：CI 整套 depmod 仅作旁证；打包机侧按 ram_side/dlkm_side 各跑一次
  （前缀 `/lib/modules`、`/vendor/lib/modules`），待 runner depmod 解析 aarch64 ko 验证通过。
- strip/merge/dlkm-img 草案已入仓 main；**触发 CI 编译、刷写设备仍属外部写操作，需明确确认**。
  runner 侧待验证：llvm-strip 产物与 objcopy 兜底一致性、depmod 索引字段与原厂对齐、
  mke2fs feature/属主/xattr 与原厂 superblock 对齐、avbtool descriptor 复核。
