# TB320FC 跑 Linux · B 方案构建套件 v3

**目标机**：LENOVO TB320FC（拯救者 Y700 2023 / Legion Tab），SM8475 骁龙 8+ Gen 1，Android 15 ZUXOS 1.1.478_251224
**内核锚点**：`5.10.233-android12-9-g9d81188ebb2f-ab178`
→ KMI = `android12-5.10` gen **9**，4 KiB page，aarch64
**目标**：编一颗带容器支持、但 **KMI / kABI 不变** 的 GKI 内核，只换 boot 里的 kernel，`vendor_dlkm` 几百个原厂模块全部照常加载。

> v3 修正：补齐 IPC 命名空间依赖链（`SYSVIPC / POSIX_MQUEUE / IPC_NS`）；验收脚本改为按运行时 `/proc/self/ns` 判定命名空间是否生效。

---

## 仓库目录结构

```
tb320fc-container-kernel/
├── .github/workflows/
│   └── build-gki.yml          # GitHub Actions 云编译（海外 runner 直连 googlesource）
├── container.fragment         # 要补的 CONFIG（命名空间 / cgroups / 网络 / 文件系统）
├── build-local.sh             # 同步 ACK、合并 fragment、可选集成 KernelSU、编译、收集产物
├── patch-boot.py              # 推荐：字节级换核，保留 AVB blob 与 footer
├── make-boot.sh               # 通用兜底（magiskboot 拆包重打包）
├── verify.sh                  # 刷机后验收：CONFIG / 模块加载 / 运行时命名空间 / root
└── README.md
```

## 当前进度

| 输入 | 状态 |
|---|---|
| 原厂 `boot.img` | 需自备（官方完整 ROM 用 payload-dumper-go 解出，或 root 后 `dd /dev/block/by-name/boot_a`） |
| 编译产物 `Image` | ⏳ 由 Actions 或本地 `build-local.sh` 产出 |
| 最终可刷 `boot.img` | ⏳ 拿到 `Image` 后用 `patch-boot.py` 一条命令生成 |

原厂布局实测：header v4 / page 4096 / kernel 是裸 arm64 Image 未压缩 / ramdisk lz4-legacy / 带 AVB vbmeta blob 与 AVBf footer / 96 MiB 分区镜像。

---

## 第一步：拿到 `Image`

### 推荐：云编译（GitHub Actions）

1. 新建 GitHub 空仓库，把本目录全部内容推上去；workflow 已就位在 `.github/workflows/build-gki.yml`。
2. Actions → **Build TB320FC container GKI kernel** → Run workflow。
3. 参数保持默认：`common-android12-5.10`、`integrate_ksu=1`。
4. 下载 artifact，得到 `Image`（或 `Image.gz`）、`gki_defconfig.merged`、`Module.symvers`、`build.log`。

海外 runner 直连 `android.googlesource.com`；国内本地跑 `build-local.sh`，默认走清华镜像。

### 本地跑

```bash
# Ubuntu 20.04/22.04, >=16G RAM (推荐 24G), >=100G 空余磁盘
chmod +x *.sh
./build-local.sh                      # 约 20~60 分钟
# 不想集成内核级 root: INTEGRATE_KSU=0 ./build-local.sh
# 24G+ 内存想贴近原厂: LTO=full ./build-local.sh（原厂就是 Full LTO）
```

`LTO=thin` 是 16G 内存能跑完的关键，别在 16G 机器上硬改 full。产物在 `out-tb320fc/`。

**已实测的编译锚点**（写进脚本注释）：
- 原厂 clang **12.0.5 / r416183b**，`CONFIG_LTO_CLANG_FULL=y`
- 原厂 commit 短 hash **`9d81188ebb2f`**；`ORIGIN_COMMIT` 可设完整 40 位 hash 逐字对齐 vermagic，短 hash fetch 不到时脚本自动跳过，不影响 KMI
- ACK manifest 分支用 `common-android12-5.10`

> 编译日志若报 **KMI / ABI symbol CRC 不一致**：说明 fragment 里某项改了结构体布局。删那一行或改 `=m` 重试，**不要跳过 ABI 检查**。

---

## 第二步：生成可刷镜像

```bash
python3 patch-boot.py \
  --kernel out-tb320fc/Image \
  --stock  boot_orig.img \
  --out    tb320fc-container-boot.img
```

脚本做的关键处理：

- 自动识别 `Image` / `Image.gz` / `Image.lz4`，统一解压成**裸 Image**（原厂就是裸的，避免双重压缩黑屏）
- 校验 ARM64 Image 头 `4d5a0091`，防止误传 `vmlinux` / ELF
- **模式 A**（新 kernel ≤ 原厂 44.81 MiB）：原地覆盖 + 补零，整镜像 96 MiB 里只有 kernel 区域变化，header / ramdisk / AVB blob / footer 全不动
- **模式 B**（新 kernel 更大）：重建布局，header 只改 `kernel_size`，ramdisk / AVB vbmeta blob / AVBf footer 原样搬移
- 回读自检：kernel、ramdisk、AVB blob、footer、header 逐字节比对

**为什么要保留 AVB blob**：里面写着 `com.android.build.boot.security_patch = 2025-02-05` 和 boot fingerprint，这是防回滚门槛。`magiskboot repack` 会把它丢掉；`patch-boot.py` 原样保留。

> 其他机型 / 其他 header 布局用 `./make-boot.sh --kernel Image --stock 原厂boot.img --out 新包.img` 兜底。

---

## 第三步：刷入（顺序别反）

```bash
adb reboot bootloader
fastboot getvar unlocked            # 必须是 yes
fastboot getvar current-slot        # a 还是 b，记下来

# ① 关 AVB，只需一次，会清数据 → 先备份（boot 分区带 AVBf footer，不关会校验失败）
fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img

# ② 先临时启动，开不了机重启就自动回原样，零风险
fastboot boot tb320fc-container-boot.img

# ③ 确认触摸 / 144Hz / WiFi / 声音 / root 全正常后，才永久写
fastboot flash boot_a tb320fc-container-boot.img    # 按 current-slot 换成 boot_b
fastboot reboot
```

```bash
./verify.sh
# 或 adb shell 内：su -c 'droidspaces check'
```

装 DroidSpaces 起 Debian/Ubuntu arm64 容器，5.10 上 systemd、Docker/Podman 嵌套容器可直接跑。

---

## 回退

```bash
fastboot flash boot_a boot_orig.img
fastboot reboot
# 仍起不来 → 重刷 vbmeta → 最后线刷官方完整包
```

**别动** `vendor_boot` / `vendor_dlkm` / `dtbo` / `init_boot`，这是小问题变砖的分界线。

---

## 坑位速查

| 现象 | 原因 / 处理 |
|---|---|
| 编译报 KMI / ABI symbol CRC 不一致 | fragment 里某项改了结构体布局；删该项或改 `=m` 重试，**不要跳过 ABI 检查** |
| 开机卡 logo / 无限重启 fastboot | KMI 或压缩格式不对、安全补丁早于 **2025-02-05**、AVB 没关；刷回原厂 |
| 触摸 / WiFi / 声音失效 | `dmesg` 有 `vermagic` / `Protected symbol` / `Unknown symbol` → vendor 模块没加载，KMI 没对齐，立刻回退 |
| 刷完 root 没了 | 编译用了 `INTEGRATE_KSU=0`；重新装 LKM 或 Magisk 修补 `init_boot` |
| `BL unlocked = no` | 你是 CVE 提权的内存态 root，刷不进任何内核，只能退档 1（Termux/proot/chroot） |
| `patch-boot.py` 说布局不符 | 换了别的机型/别的固件；改用 `make-boot.sh` 通用兜底 |
| 选包困惑 | 只看 `android12-5.10`，`.233` 是 LTS 小版本；系统 Android 15 与内核版本无关（boot 分区指纹其实是 Android 13） |

---

## 为什么这套配置是「kABI 安全」的

`container.fragment` 只开编译期开关，不改结构体、不新增导出符号，因此 `abi_gki_aarch64.xml` 里的 KMI 符号 CRC 不变 → 原厂 `vendor_dlkm` 模块能按原样加载。
`patch-boot.py` 又完全不动 `vendor_boot` / `vendor_dlkm` / `dtbo` / ramdisk，刷错只回退一个 `boot` 分区就能复原。

缺项后果很具体：`PID_NS` / `USER_NS` 缺了容器直接起不来；`IPC_NS` 缺了 System V IPC 无隔离（v3 已补依赖链）；`NET_NS` + `VETH` / `BRIDGE` 缺了 NAT 模式不可用（原厂已开）；OverlayFS 缺了只是没有「用后即焚」模式（原厂已开）；`DEVTMPFS` 缺了 DroidSpaces 检查会报红叉。
