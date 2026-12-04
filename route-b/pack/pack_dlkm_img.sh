#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# vendor_dlkm.img 重打 · 路线乙打包模块草案（P1）
#
# 背景：原厂 vendor_dlkm 为 super 内逻辑分区，dm-10 数据视图 / dm-5 整卷已取回解包
# （artifact/ROUTE_B_VENDOR_DLKM_IMG_REVIEW.md、ROUTE_B_VENDOR_DLKM_FULL_REVIEW.md）。
# 本脚本把 #17 产物中 dlkm 侧 ko + 索引按原厂 ext4 目录结构铺排，打数据镜像；
# AVB hashtree/FEC 重建段在 runner 带 avbtool 时可选执行。
#
# 原厂基线（从 dm-5 整卷实体解出，勿改）:
#   分区名        vendor_dlkm
#   文件系统      ext4, block 4096, 卷名 vendor_dlkm
#   数据区上限    121,085,952 B（dm-10 视图；dm-verity image_size）
#   整卷上限      123,109,376 B（含 tree 958,464 + FEC 966,656 + pad 98,304）
#   hash 算法     sha256；data/hash block 4096；fec_num_roots 2
#   目录结构      /lib/modules/ 平铺 *.ko + 5 索引（无 <release> 版本子目录）
#   索引文件      modules.dep / modules.alias / modules.load / modules.softdep / modules.blocklist
#   root digest   98a3ac1ac4a73b64398b5faf1804216a593747d91bdaf2f7c06d9db35f7818b0
#   salt          53d2169f97e123fb6a9114d0da5a48dafe40d9d0e9cc33e55d723e9d7bdb8e00
#                 （digest/salt 为原厂基线对照；重打后由新数据区重算，不复用）
#
# 用法:
#   pack_dlkm_img.sh --release <release_dir> --side-list <dlkm_side.txt> \
#       [--strip-dir <strip-ko-dir>] [--factory-blocklist <modules.blocklist>] \
#       [--factory-etc <etc_dir>] --out <out_dir> [--avb] [--img-cap <bytes>]
#
#     --release        #17 release 目录（含 ko/、modules.dep/alias/softdep、
#                      #                modules.load.vendor_dlkm、System.map）
#     --side-list      dlkm 侧裸名清单（一行一个，无 .ko 后缀；取自 ko_split.json
#                      #                的 dlkm_side）
#     --strip-dir      strip 后 ko 目录（优先）；缺省回退 release/ko/（raw）
#     --factory-blocklist 原厂 modules.blocklist（打包机侧参照，不进 CI 树）
#     --out            输出目录（stage/、ext4.img、可选 full.img、manifest）
#     --avb            调 avbtool 追加 hashtree/FEC/footer；缺省只出裸 ext4
#     --img-cap        数据区容量闸门，默认 121,085,952 B
#
# 已本地实测对齐（#17 干跑 dumpe2fs 对照原厂 dm-10 superblock）:
#   - features：关 has_journal/64bit/flex_bg/metadata_csum/resize_inode，开 uninit_bg；
#     #     signed_directory_hash 为默认 flags；inode 384 / inode size 256；block 4096；reserved 0。
#   - 属主：staging chown -R 0:0（需 root；非 root 降级 warning，runner 以 root 执行）。
#   - 唯一 feature 差：shared_blocks（后处理共享块特性，mke2fs 创建阶段不支持；新建 ko
#     #     独立块，不影响功能；是否需后处理开启留 runner 对照原厂定）。
#
# 待 runner 实跑确认:
#   - SELinux xattr（vendor_file:s0）：mke2fs -d 不设 security xattr；优先 setfattr，
#     #     缺 attr 包时 Python os.setxattr 兜底（均需 root），或确认 init 挂载后上下文按
#     #     fstab/file_contexts 恢复；
#   - dep 行前缀：dlkm 侧运行时路径 /vendor/lib/modules，与原厂索引字段对齐；
#   - avbtool 是否随 runner 提供；add_hashtree_footer 产出的 tree/FEC 偏移、
#     #     digest 与本基线参数逐项复核；
#   - inode 余量：-N 384（276 ko + 索引 + 目录约 284 项，留约 100 余量）；若 ko 继续
#     增多需再放宽 -N。
#   - inode 时间戳原厂为 2009-01-01 规范时间；不影响启动，可选对齐。
#
# 降级纪律：avbtool / depmod 缺失只 warning 跳过，不阻断数据镜像产出。
# 硬闸门（默认失败即退出，--allow-degraded 可降级为 warning，产物标 degraded 不得上真机）:
#   - /etc 元数据来源缺失；- chown 0:0 失败；- SELinux xattr 写入失败；
#   - 打镜像后 debugfs 回读属主/label 不符。
set -u

REL=""; SIDE=""; STRIP=""; BLK=""; OUT=""; ETC=""; AVB=0; DEGRADED=0; CAP=121085952
while [ $# -gt 0 ]; do
  case "$1" in
    --release) REL="$2"; shift 2;;
    --side-list) SIDE="$2"; shift 2;;
    --strip-dir) STRIP="$2"; shift 2;;
    --factory-blocklist) BLK="$2"; shift 2;;
    --factory-etc) ETC="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --avb) AVB=1; shift;;
    --allow-degraded) DEGRADED=1; shift;;
    --img-cap) CAP="$2"; shift 2;;
    *) echo "::error::未知参数 $1" >&2; exit 1;;
  esac
done

# 硬闸门：degraded 下降级为 warning 并打标；否则 error 退出。
gate() {
  # $1=消息  $2=诊断标签
  if [ "$DEGRADED" -eq 1 ]; then
    echo "::warning::[degraded] $1" >&2
  else
    echo "::error::$1" >&2
    exit 1
  fi
}

[ -n "$REL" ] && [ -d "$REL" ] || { echo "::error::--release 目录缺失" >&2; exit 1; }
[ -n "$SIDE" ] && [ -f "$SIDE" ] || { echo "::error::--side-list 缺失" >&2; exit 1; }
[ -n "$OUT" ] || { echo "::error::--out 缺失" >&2; exit 1; }

# 选 ko 来源目录：优先 strip 产物；逐 ko 在 strip 目录缺名时回退 raw ko/。
RAW="$REL/ko"
KO_SRC="$RAW"
if [ -n "$STRIP" ] && [ -d "$STRIP" ]; then KO_SRC="$STRIP"; fi
[ -d "$RAW" ] || { echo "::error::raw ko 目录不存在: $RAW" >&2; exit 1; }

STAGE="$OUT/stage/lib/modules"
mkdir -p "$STAGE"

# 1. 铺排 dlkm 侧 ko（平铺，无版本子目录）
#    清单保序去重：同名条目只首次拷贝，重复计入 dup 不重复覆盖；计数报唯一 ko 数。
declare -a MISSING=()
declare -A SEEN=()
copied=0; from_strip=0; from_raw=0; dup=0
while IFS= read -r name; do
  [ -z "$name" ] && continue
  if [ -n "${SEEN[$name]:-}" ]; then dup=$((dup+1)); continue; fi
  SEEN[$name]=1
  src=""
  if [ -n "$STRIP" ] && [ -f "$STRIP/$name.ko" ]; then
    src="$STRIP/$name.ko"; from_strip=$((from_strip+1))
  elif [ -f "$RAW/$name.ko" ]; then
    src="$RAW/$name.ko"; from_raw=$((from_raw+1))
  fi
  if [ -n "$src" ]; then
    cp -f "$src" "$STAGE/$name.ko"
    copied=$((copied+1))
  else
    MISSING+=("$name")
  fi
done < "$SIDE"

echo "::dlkm-img::铺排 唯一ko=$copied  strip=$from_strip raw=$from_raw 重复=$dup  优先=$KO_SRC"
if [ ${#MISSING[@]} -gt 0 ]; then
  echo "::warning::未找到 ko（${#MISSING[@]}）: ${MISSING[*]}" >&2
fi

# 2. 铺排索引（文件名对齐原厂镜像口径）
#    dep/alias/softdep 经 filter_idx.py 按 dlkm 侧清单过滤：dep 字段归一化到
#    /vendor/lib/modules，alias/softdep 保持裸名；跨侧依赖（ram 侧基础 ko）不列。
#    打包机若有 kmod/depmod，优先在 staging 内重新 depmod；此处为兜底过滤。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if command -v python3 >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/filter_idx.py" ]; then
  python3 "$SCRIPT_DIR/filter_idx.py" \
    --release "$REL" --side-list "$SIDE" --out "$STAGE" \
    --dep-prefix /vendor/lib/modules \
    || echo "::warning::filter_idx.py 过滤失败，索引回退整套复制" >&2
fi

# 兜底：filter_idx 未产出时回退整套复制（口径未经侧过滤，仅防缺文件）
for _pair in "modules.dep" "modules.alias" "modules.softdep"; do
  if [ ! -f "$STAGE/$_pair" ] && [ -f "$REL/$_pair" ]; then
    cp -f "$REL/$_pair" "$STAGE/$_pair"
    echo "::dlkm-img::索引 $_pair（回退整套，未侧过滤）"
  fi
done

# load 清单裸名口径（dlkm 档已由 merge_load_lists.py 按侧分流）；保序去重同名条目
if [ -f "$REL/modules.load.vendor_dlkm" ]; then
  cp -f "$REL/modules.load.vendor_dlkm" "$STAGE/modules.load"
  awk '!seen[$0]++' "$STAGE/modules.load" > "$STAGE/modules.load.tmp" \
    && mv -f "$STAGE/modules.load.tmp" "$STAGE/modules.load"
  echo "::dlkm-img::索引 modules.load（去重后 $(wc -l < "$STAGE/modules.load") 行）"
fi
if [ -n "$BLK" ] && [ -f "$BLK" ]; then
  cp -f "$BLK" "$STAGE/modules.blocklist"
  echo "::dlkm-img::索引 modules.blocklist（原厂参照）"
else
  echo "::warning::未提供 --factory-blocklist，modules.blocklist 留空" >&2
fi

# 2a. /etc 元数据目录（原厂 dm-10：build.prop 分区标识属性、NOTICE.xml.gz 占位、
#     fs_config_dirs/files 空表）。属性不参与 verity 校验，但 init 挂载后会读 ro.* 标识；
#     由 --factory-etc 指向原厂解包的 etc 目录（参考素材留存打包侧 artifact）；未提供则
#     降级 warning，staging 不带 /etc（不阻塞镜像产出）。
#     属主/selinux xattr 由下方 2b/2c 段对整个 staging 递归覆盖。
ETC_SRC="$ETC"
if [ -n "$ETC_SRC" ] && [ -d "$ETC_SRC" ] && [ -n "$(ls -A "$ETC_SRC" 2>/dev/null)" ]; then
  mkdir -p "$OUT/stage/etc"
  cp -f "$ETC_SRC/"* "$OUT/stage/etc/" 2>/dev/null || true
  # NOTICE.xml.gz 为空 license 占位（64B 明文 <licenses>），二进制不入仓；现场 gzip 生成。
  # fs_config_dirs/files 原厂为 0B 空表，亦现场 touch，不入库（MCP 不接受空内容文件）。
  OUT_ETC="$OUT/stage/etc" python3 - <<'PY'
import gzip, os
etc = os.environ['OUT_ETC']
for empty in ('fs_config_dirs', 'fs_config_files'):
    p = os.path.join(etc, empty)
    if not os.path.exists(p):
        open(p, 'w').close()
notice = os.path.join(etc, 'NOTICE.xml.gz')
if not os.path.exists(notice):
    xml = '<?xml version="1.0" encoding="utf-8"?>\n<licenses>\n\n\n</licenses>\n'
    with gzip.open(notice, 'wt', encoding='utf-8') as f:
        f.write(xml)
PY
  echo "::dlkm-img::/etc 元数据 <- $ETC_SRC ($(ls -1 "$OUT/stage/etc" | wc -l) 项)"
else
  gate "未提供 /etc 元数据来源（--factory-etc），staging 不带 /etc；真机不可用" "etc"
fi

# 2b. 属主对齐原厂 root/root（0:0）；须 root 执行。非 root / chown 失败硬闸门。
if [ "$(id -u)" != "0" ]; then
  gate "当前非 root（uid=$(id -u)），无法 chown 0:0；打包步须以 root 执行（sudo -E）" "chown"
elif command -v chown >/dev/null 2>&1; then
  chown -R 0:0 "$OUT/stage" 2>/dev/null \
    || gate "chown 0:0 失败（需 root），文件保留构建属主" "chown"
else
  gate "chown 不可用，无法对齐属主 0:0" "chown"
fi

# 2c. SELinux xattr 对齐原厂：security.selinux = u:object_r:vendor_file:s0（ko 与目录同标签，
#     原值 26 B 含结尾 NUL）。security.* xattr 需 root/CAP_SYS_ADMIN；优先 setfattr，
#     缺 attr 包时用 Python os.setxattr 兜底；任一失败走硬闸门（不依赖 init restorecon）。
SELINUX_LABEL="u:object_r:vendor_file:s0"
xattr_fail=0
if command -v setfattr >/dev/null 2>&1; then
  while IFS= read -r -d '' p; do
    setfattr -n security.selinux -v "$SELINUX_LABEL" "$p" 2>/dev/null || xattr_fail=1
  done < <(find "$OUT/stage" -depth -print0)
elif command -v python3 >/dev/null 2>&1; then
  LABEL="$SELINUX_LABEL" OUT_STAGE="$OUT/stage" python3 - <<'PY' || xattr_fail=1
import os, sys
label = os.environ['LABEL'].encode() + b'\0'
root = os.environ['OUT_STAGE']
failed = False
for dirpath, dirnames, filenames in os.walk(root, topdown=False):
    for p in [dirpath] + [os.path.join(dirpath, f) for f in filenames]:
        try:
            os.setxattr(p, 'security.selinux', label)
        except OSError:
            failed = True
if failed:
    sys.stderr.write('::error::部分路径 setxattr 失败（需 root/CAP_SYS_ADMIN）\n')
    sys.exit(1)
PY
else
  xattr_fail=1
fi
[ "$xattr_fail" -eq 0 ] || gate "SELinux xattr 写入失败（需 root/CAP_SYS_ADMIN）；若 mke2fs -d 带不住 security.*，改 e2fsdroid 分支" "xattr"

# 3. 容量闸门（块占用，4K 对齐）
stage_bytes=$(du -sb "$OUT/stage" | awk '{print $1}')
aligned=$(( (stage_bytes + 4095) / 4096 * 4096 ))
echo "::dlkm-img::stage 占用 ${stage_bytes} B，4K 对齐 ${aligned} B，闸门上限 ${CAP} B"
if [ "$aligned" -gt "$CAP" ]; then
  echo "::error::超出数据区上限 $(( (aligned-CAP)/1024 )) KiB，需 lpunpack/lpmake 扩 super 或再裁剪" >&2
  exit 2
fi

# 4. 打 ext4 数据镜像（不超原厂整卷 123,109,376；30,056 块）
IMG="$OUT/vendor_dlkm.ext4.img"
BLOCK=4096
data_blocks=$(( aligned / BLOCK ))
meta_blocks=2048   # inode 表/组表/目录块余量（无 journal，见下）
blocks=$(( data_blocks + meta_blocks ))
[ "$blocks" -gt 30056 ] && blocks=30056

if ! command -v mke2fs >/dev/null 2>&1; then
  echo "::error::mke2fs 不可用，无法生成 ext4" >&2; exit 1
fi
rm -f "$IMG"
# feature 对齐原厂 dm-10 superblock：
#   关 has_journal/64bit/flex_bg/metadata_csum/resize_inode；开 uninit_bg；
#   signed_directory_hash 为默认 flags（已对齐）；-m 0 保留块为 0；-N 384 inode。
#   shared_blocks 为后处理共享块特性，mke2fs 创建阶段不支持开启（新建 ko 独立块，不影响功能）。
mke2fs -t ext4 -b "$BLOCK" -m 0 -N 384 \
  -O ^has_journal,^64bit,^flex_bg,^metadata_csum,^resize_inode,uninit_bg \
  -L vendor_dlkm -d "$OUT/stage" -F "$IMG" "$blocks" >/dev/null 2>&1 \
  || { echo "::error::mke2fs 失败" >&2; exit 1; }
echo "::dlkm-img::ext4 数据镜像 -> $IMG ($(stat -c%s "$IMG") B)"

# 4.5 镜像回读校验：mke2fs -d 之后用 debugfs 读回 inode，核对属主 0:0 与 SELinux label。
#     这是验证 -d 是否真正携带属主/security.* xattr 的唯一闭环；不符则硬闸门。
if ! command -v debugfs >/dev/null 2>&1; then
  gate "debugfs 不可用，无法回读校验镜像属主/上下文" "verify"
else
  IMG="$IMG" SELINUX_LABEL="$SELINUX_LABEL" python3 - <<'PY' || gate "镜像回读校验未通过（属主/SELinux context 不符）；若 -d 带不住 security.*，切 e2fsdroid 分支" "verify"
import os, re, subprocess, sys
img = os.environ['IMG']
label = os.environ['SELINUX_LABEL']

def dbgfs(cmd):
    r = subprocess.run(['debugfs', '-R', cmd, img], capture_output=True, text=True)
    return r.stdout + r.stderr

def ls_names(path):
    out = dbgfs(f'ls {path}')
    names = []
    # debugfs 一行平铺多个条目（inode (mode) name ...），须全局匹配，不能只取行末。
    for m in re.finditer(r'\)\s+([^\s]+)', out):
        name = m.group(1)
        if name not in ('.', '..'):
            names.append(name)
    return names

paths = ['/lib', '/lib/modules', '/etc']
for n in ls_names('/lib/modules'):
    paths.append('/lib/modules/' + n)
for n in ls_names('/etc'):
    paths.append('/etc/' + n)

fail = []
for p in paths:
    st = dbgfs(f'stat {p}')
    mu = re.search(r'User:\s+(\d+)\s+Group:\s+(\d+)', st)
    if not mu:
        fail.append(f'{p}: 读不到 inode 属主')
    elif mu.group(1) != '0' or mu.group(2) != '0':
        fail.append(f'{p}: 属主 {mu.group(1)}:{mu.group(2)} 非 0:0')
    ea = dbgfs(f'ea_list {p}')
    if label not in ea:
        fail.append(f'{p}: 缺 security.selinux={label}')

if fail:
    sys.stderr.write('::error::回读校验失败条目 %d:\n' % len(fail))
    for f in fail[:20]:
        sys.stderr.write('  - ' + f + '\n')
    sys.exit(1)
print(f'::dlkm-img::回读校验通过：{len(paths)} 个路径属主 0:0、label {label}')
PY
fi

# 5. AVB hashtree/FEC 重建（可选；runner 带 avbtool）
#    注意：add_hashtree_footer 就地改写 --image，无 --output 参数；先复制裸 ext4 到
#    FULL 再就地追加，保留 IMG 为裸数据镜像。哈希算法用 --hash_algorithm（--algorithm
#    是签名算法，不传 --key 即 NONE）。FEC 调外部 fec：优先系统 fec，缺省回退同目录
#    fec_compat.py 纯 Python 垫片；再缺才降级 --do_not_generate_fec 不生成 FEC。
if [ "$AVB" -eq 1 ]; then
  FULL="$OUT/vendor_dlkm_full.img"
  if ! command -v avbtool >/dev/null 2>&1; then
    echo "::warning::avbtool 不可用，跳过 hashtree/FEC 重建；裸 ext4 已留存" >&2
  else
    SALT=$(openssl rand -hex 32 2>/dev/null || echo "0000000000000000000000000000000000000000000000000000000000000000")
    cp -f "$IMG" "$FULL"
    FEC_ARGS=()
    if command -v fec >/dev/null 2>&1; then
      FEC_ARGS=(--fec_num_roots 2)
    elif [ -f "$SCRIPT_DIR/fec_compat.py" ]; then
      # 回退：同目录纯 Python 兼容 fec 垫片，包装成 avbtool 期望的 `fec` 命令名进 PATH
      FEKDIR=$(mktemp -d)
      printf '#!/bin/sh\nexec python3 "%s/fec_compat.py" "$@"\n' "$SCRIPT_DIR" > "$FEKDIR/fec"
      chmod +x "$FEKDIR/fec"
      export PATH="$FEKDIR:$PATH"
      FEC_ARGS=(--fec_num_roots 2)
      echo "::dlkm-img::使用 fec_compat.py 垫片生成 FEC(roots=2)；编码兼容性待真机验" >&2
    else
      FEC_ARGS=(--do_not_generate_fec)
      echo "::warning::fec 二进制与垫片均缺失，本次不生成 FEC；完整 FEC(roots=2) 待 runner 装 fec" >&2
    fi
    avbtool add_hashtree_footer \
      --image "$FULL" \
      --partition_name vendor_dlkm \
      --partition_size 123109376 \
      --hash_algorithm sha256 \
      --block_size 4096 \
      "${FEC_ARGS[@]}" \
      --salt "$SALT" \
      || { echo "::error::add_hashtree_footer 失败" >&2; exit 1; }
    echo "::dlkm-img::整卷(含树/FEC) -> $FULL"
    # 回读 descriptor 参数，写 manifest 供主 vbmeta 回写
    avbtool info_image --image "$FULL" >> "$OUT/avb_manifest.txt" 2>&1 \
      || echo "::warning::info_image 回读失败" >&2
  fi
else
  echo "::dlkm-img::未启用 --avb；AVB 段待 runner 重建"
fi

echo "::dlkm-img::完成。stage=$OUT/stage  ext4=$IMG"
