#!/usr/bin/env bash
# B 方案最后一环【通用兜底版】: 用 magiskboot 拆原厂 boot.img, 只换 kernel, 重打包
# 保留 ramdisk / dtb / header(os_version, os_patch_level, cmdline, pagesize) 全部原样
# → vendor_boot / vendor_dlkm / dtbo 一律不动, 原厂触摸/WiFi/音频模块照常加载
#
# ⚠ 对已实测的 TB320FC 原厂 boot.img, 优先用 patch-boot.py:
#     python3 patch-boot.py --kernel Image --stock boot_orig.img --out 新包.img
#   它是字节级替换, 额外保留 AVB vbmeta blob (fingerprint / security_patch) 和 AVBf footer,
#   且不需要下载 Magisk APK。本脚本留作其他机型 / 其他 header 布局的通用兜底。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
log() { printf '\n\033[1;32m>>> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m!!! %s\033[0m\n' "$*" >&2; exit 1; }

KERNEL=""; STOCK=""; OUT=""; MAGISKBOOT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kernel) KERNEL="$2"; shift 2 ;;
    --stock)  STOCK="$2"; shift 2 ;;
    --out)    OUT="$2"; shift 2 ;;
    --magiskboot) MAGISKBOOT="$2"; shift 2 ;;
    -h|--help)
      echo "用法: $0 --kernel <Image|Image.gz> --stock <原厂boot.img> --out <new-boot.img> [--magiskboot <path>]"; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done
[ -n "$KERNEL" ] && [ -f "$KERNEL" ] || die "缺 --kernel, 先跑 build-local.sh"
[ -n "$STOCK" ]  && [ -f "$STOCK" ]  || die "缺 --stock 原厂 boot.img (B 方案必需输入)"
OUT="${OUT:-$HERE/tb320fc-container-boot.img}"
# 后续会 cd 进临时目录, 这里先把三个路径固定成绝对路径
KERNEL="$(realpath "$KERNEL")"
STOCK="$(realpath "$STOCK")"
case "$OUT" in /*) ;; *) OUT="$HERE/$OUT" ;; esac

# ---- 1. 准备 magiskboot ----
if [ -n "$MAGISKBOOT" ]; then
  command -v "$MAGISKBOOT" >/dev/null || die "magiskboot 不可用: $MAGISKBOOT"
else
  if command -v magiskboot >/dev/null 2>&1; then
    MAGISKBOOT="$(command -v magiskboot)"
  else
    for p in "$HERE/bin/magiskboot" "$HERE/magiskboot"; do
      [ -x "$p" ] && MAGISKBOOT="$p" && break
    done
  fi
fi
if [ -z "$MAGISKBOOT" ]; then
  log "未找到 magiskboot, 尝试从 Magisk APK 提取"
  APK="${MAGISK_APK:-}"
  if [ -z "$APK" ] || [ ! -f "$APK" ]; then
    APK="$HERE/Magisk.apk"
    curl -sSL -o "$APK" \
      https://github.com/topjohnwu/Magisk/releases/download/v29.0/Magisk-v29.0.apk || true
  fi
  [ -f "$APK" ] || die "请手动下载 Magisk APK 放到 $APK, 或 --magiskboot 指定路径"
  TMPAPK="$(mktemp -d)"
  unzip -o -q "$APK" 'lib/x86_64/libmagiskboot.so' -d "$TMPAPK"
  [ -f "$TMPAPK/lib/x86_64/libmagiskboot.so" ] || die "APK 里没找到 libmagiskboot.so"
  mkdir -p "$HERE/bin"
  cp -f "$TMPAPK/lib/x86_64/libmagiskboot.so" "$HERE/bin/magiskboot"
  chmod +x "$HERE/bin/magiskboot"
  MAGISKBOOT="$HERE/bin/magiskboot"
  rm -rf "$TMPAPK"
fi
log "magiskboot: $MAGISKBOOT"

# ---- 2. 内核统一成【裸 Image】 ----
# unpack 默认把原厂 kernel 解压成裸 Image; repack 会按原厂检测到的格式重新压缩。
# 若直接塞 Image.gz 会造成双重压缩 -> 黑屏。这里统一解压。
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
RAW="$WORKDIR/Image"
MAGIC="$(od -An -tx1 -N4 "$KERNEL" | tr -d ' \n')"
case "$MAGIC" in
  1f8b*)  log "输入是 gzip, 解压为裸 Image"; gunzip -c "$KERNEL" > "$RAW" ;;
  04224d18|02214c18) log "输入是 lz4, 解压为裸 Image"; lz4 -dc "$KERNEL" > "$RAW" 2>/dev/null || \
      python3 -c "import lz4.frame,sys;sys.stdout.buffer.write(lz4.frame.open(sys.argv[1],'rb').read())" "$KERNEL" > "$RAW" ;;
  *)      log "输入已是裸 Image"; cp -f "$KERNEL" "$RAW" ;;
esac
# ARM64 Image magic: MZ 跳转头后 0x14000000 附近, 只做大小合理性检查
SZ="$(stat -c %s "$RAW")"
[ "$SZ" -gt 5000000 ] || die "解压后只有 ${SZ} 字节, 不像 arm64 kernel Image, 检查 --kernel 是否传错"
log "裸 Image 大小: $SZ 字节"

# ---- 3. 拆原厂 boot.img (-h 导出 header, 保留补丁级别/防回滚信息) ----
log "拆解原厂 boot.img"
cd "$WORKDIR"
mkdir unpack && cd unpack
"$MAGISKBOOT" unpack -h "$STOCK" 2>&1 | tee "$WORKDIR/unpack.log" || \
  die "unpack 失败: 这不是有效的 Android boot/init_boot 镜像?"
ls -lh
[ -f kernel ] || die "没解出 kernel 文件, 该镜像可能是 init_boot / vendor_boot, 请确认取的是 boot 分区"
log "原厂 kernel 压缩格式: $(grep -i 'KERNEL_FMT' "$WORKDIR/unpack.log" || echo '见 unpack.log')"
log "原厂 header 摘要:"; grep -iE 'HEADER_VER|OS_VERSION|PATCH_LEVEL|PAGESIZE|CMDLINE|RAMDISK' "$WORKDIR/unpack.log" || true

# ---- 4. 只换 kernel ----
cp -f "$RAW" kernel
log "已替换 kernel, 其余组件保持原样:"
ls -lh | sed 's/^/    /'

# ---- 5. 重打包 ----
log "repack -> $OUT"
"$MAGISKBOOT" repack "$STOCK" "$OUT"
[ -f "$OUT" ] || die "repack 没生成产物"
ls -lh "$OUT"

# ---- 6. 回读自检: 解出来 kernel 必须是我们那颗 ----
mkdir verify && cd verify
"$MAGISKBOOT" unpack "$OUT" >/dev/null 2>&1 || die "新镜像解不开"
NEW_SZ="$(stat -c %s kernel)"
[ "$NEW_SZ" = "$SZ" ] || die "回读 kernel 大小不一致 ($NEW_SZ vs $SZ), 打包有误"
log "回读校验通过: kernel ${NEW_SZ} 字节, 与裸 Image 一致"

cat <<EOF

完成: $OUT

刷入顺序 (务必先试启动):
  adb reboot bootloader
  fastboot getvar current-slot                 # 记下 a / b
  fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img   # 只需一次, 会清数据
  fastboot boot $OUT                            # 临时启动, 开不了机重启即回原样
  # 确认: 触摸 / WiFi / 声音 / 144Hz 都正常, root 在, droidspaces check 全绿
  fastboot flash boot_a $OUT                    # 按 current-slot 换成 boot_b
  fastboot reboot

回退: fastboot flash boot_a 原厂boot.img ; fastboot reboot
EOF
