#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# reassemble.sh — 路线乙上半镜像重组（换核 boot + 重算 boot footer + 聚合主 vbmeta）草案
#
# 链路（v1 最小切片，不换 ramdisk / 不换 dtbo）:
#   1. patch-boot.py        以新编裸 Image 原地替换原厂 boot 内核段（模式 A 优先）；
#   2. ref_hash_footer.py   剥旧 footer, 按 boot 基线参数重算 AVB Hash footer (NONE, 沿用原厂 salt);
#   3. rebuild_vbmeta.py   include 旧主 vbmeta + 新 vendor_dlkm_full + 新 boot, 同名条目覆盖,
#                           回读断言 digest 更新 / 其余条目不丢 / Prop 不冲突。
#
# 签名口径: CI / 本脚本缺省 --algorithm NONE, 出未签名 vbmeta; 原厂根钥重签留本地打包机,
#   私钥不入库、不进 CI、不录 Secret。vendor_boot / dtbo 本切片沿用原厂, 不重打, 旧条目保留。
#
# 用法:
#   reassemble.sh --kernel <Image> --dlkm-img <vendor_dlkm_full.img> \
#       --baseline <dir: boot_factory.img + vbmeta.img> --out <dir> \
#       [--avbtool <path|cmd>] [--algorithm NONE|SHA256_RSA4096] [--key <priv.pem>]
#
#     --kernel     新编裸 arm64 Image（release/Image；不接受 vmlinux/ELF）
#     --dlkm-img   package job 产出的 vendor_dlkm_full.img（含 hashtree/FEC/footer）
#     --baseline   Release 基线目录（boot_factory.img / vbmeta.img；vendor_boot/dtbo 本切片不用）
#     --out        输出目录: boot.img / vbmeta.img / REASSEMBLE_MANIFEST.txt
#     --avbtool    avbtool 命令或 .py 路径；缺省 PATH 中的 avbtool
#     --algorithm  缺省 NONE；非 NONE 须配 --key（正式签名只在本地打包机执行）
#     --key        RSA 私钥路径（仅本地重签用，CI 不传）
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

KIMG=""; DLKM=""; BASE=""; OUT=""; AVBTOOL="avbtool"; ALGO="NONE"; KEY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kernel) KIMG="$2"; shift 2;;
    --dlkm-img) DLKM="$2"; shift 2;;
    --baseline) BASE="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --avbtool) AVBTOOL="$2"; shift 2;;
    --algorithm) ALGO="$2"; shift 2;;
    --key) KEY="$2"; shift 2;;
    *) echo "::error::未知参数 $1" >&2; exit 1;;
  esac
done

[ -n "$KIMG" ] && [ -f "$KIMG" ] || { echo "::error::--kernel 缺失或不存在: $KIMG" >&2; exit 1; }
[ -n "$DLKM" ] && [ -f "$DLKM" ] || { echo "::error::--dlkm-img 缺失或不存在: $DLKM" >&2; exit 1; }
[ -n "$BASE" ] && [ -f "$BASE/boot_factory.img" ] && [ -f "$BASE/vbmeta.img" ] \
  || { echo "::error::--baseline 目录缺 boot_factory.img / vbmeta.img" >&2; exit 1; }
[ -n "$OUT" ] || { echo "::error::--out 缺失" >&2; exit 1; }

mkdir -p "$OUT"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PATCHED="$WORK/boot_patched.img"
BOOT="$OUT/boot.img"
VBMETA="$OUT/vbmeta.img"

PY="python3"
AVB_ARG=("--avbtool" "$AVBTOOL")

echo "::reassemble::1/3 换核 (patch-boot)"
"$PY" "$ROOT/patch-boot.py" --kernel "$KIMG" --stock "$BASE/boot_factory.img" --out "$PATCHED"

echo "::reassemble::2/3 重算 boot Hash footer (NONE)"
"$PY" "$HERE/ref_hash_footer.py" --partition boot \
  --image "$PATCHED" --output "$BOOT" "${AVB_ARG[@]}"

echo "::reassemble::3/3 聚合主 vbmeta (algorithm=$ALGO)"
RB_ARGS=(--base-vbmeta "$BASE/vbmeta.img" --dlkm-image "$DLKM" \
  --extra-image "$BOOT" --output "$VBMETA" --algorithm "$ALGO" "${AVB_ARG[@]}")
if [ -n "$KEY" ]; then RB_ARGS+=(--key "$KEY"); fi
"$PY" "$HERE/rebuild_vbmeta.py" "${RB_ARGS[@]}"

# 产物清单 + 指纹（供离线核对；不签名定型）
MANIFEST="$OUT/REASSEMBLE_MANIFEST.txt"
{
  echo "route-b reassemble 产物清单  $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo "algorithm=$ALGO  key=${KEY:-<none>}"
  for f in "$BOOT" "$VBMETA"; do
    echo "--- $(basename "$f")"
    sha256sum "$f"
    stat -c 'bytes=%s' "$f"
  done
  echo "--- 输入"
  echo "kernel=$(sha256sum "$KIMG" | awk '{print $1}') ($(stat -c %s "$KIMG") B)"
  echo "dlkm=$(sha256sum "$DLKM" | awk '{print $1}') ($(stat -c %s "$DLKM") B)"
} > "$MANIFEST"

echo "::reassemble::完成 -> $OUT"
echo "::reassemble::注: 本切片未换 vendor_boot/dtbo; 输出为未签名草案, 定型根钥重签留本地打包机。"
