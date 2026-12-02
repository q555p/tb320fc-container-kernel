#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# depmod 索引生成 · CI 候选草案（路线乙打包前置 C1）
#
# 背景：CI 目前只编 ko，未跑 depmod；modules.dep / modules.alias / modules.softdep
# 是 modprobe 依赖解析必需件。本脚本把 release 目录里平铺的 ko 搭成 staging，
# 调 depmod 生成三索引，并按原厂 ramdisk 口径归一化 dep 行前缀。
#
# 用法:
#   depmod_index.sh <release_dir> [dep_prefix] [out_dir]
#     release_dir  含 ko/ 平铺 *.ko 与 System.map 的产物目录
#     dep_prefix   dep 行 ko 路径前缀，默认 /lib/modules（原厂 ramdisk 口径）；
#                  vendor_dlkm 侧前缀用 /vendor/lib/modules（镜像布局已核：/lib/modules 平铺）。
#     out_dir      三索引输出目录，默认 release_dir。
#
# 未验证事项（进 CI 前需在 runner 实跑确认）:
#   - runner 是否带 kmod/depmod；
#   - x86_64 主机 depmod 能否正确解析 aarch64 ko 的 modinfo / 符号表；
#   - depmod 输出与原厂索引字段顺序/注释头是否一致。
#  depmod 缺失或失败时降级为 warning 跳过，不阻断 ko 产物收集。
set -u

REL="${1:?release dir required}"
PREFIX="${2:-/lib/modules}"
OUT="${3:-$REL}"

[ -d "$REL/ko" ] || { echo "::error::$REL/ko 不存在" >&2; exit 1; }
mapfile -t KOS < <(find "$REL/ko" -maxdepth 1 -type f -name '*.ko' | sort)
[ ${#KOS[@]} -gt 0 ] || { echo "::error::$REL/ko 无 ko" >&2; exit 1; }

# 1. 从首个 ko 的 vermagic 提取 release 名（首字段，去掉 SMP/preempt/.../aarch64 后缀）
VERMAGIC="$(strings "${KOS[0]}" | awk '/^vermagic=/{sub(/^vermagic=/,"");print;exit}')"
RELEASE="${VERMAGIC%% *}"
echo "::depmod:: release=$RELEASE  ko=${#KOS[@]}  prefix=$PREFIX"

if ! command -v depmod >/dev/null 2>&1; then
  echo "::warning::depmod(kmod) 不可用，跳过索引生成（ko 产物不受影响）" >&2
  exit 0
fi

# 2. 搭 staging: lib/modules/<release>/ 平铺 ko
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/lib/modules/$RELEASE"
cp -f "${KOS[@]}" "$STAGE/lib/modules/$RELEASE/"

# 3. depmod（-F 用产物 System.map 解析内核符号）
SYSMAP="$REL/System.map"
DEPOPT=()
[ -f "$SYSMAP" ] && DEPOPT=(-F "$SYSMAP")
if ! depmod -b "$STAGE" "${DEPOPT[@]}" "$RELEASE"; then
  echo "::warning::depmod 执行失败，跳过索引生成" >&2
  exit 0
fi

SRC="$STAGE/lib/modules/$RELEASE"
[ -f "$SRC/modules.dep" ] || { echo "::warning::depmod 未产出 modules.dep" >&2; exit 0; }

# 4. 回收并归一化 dep 前缀：
#    depmod 输出相对路径 lib/modules/<release>/<ko>.ko；原厂 ramdisk 口径为 <prefix>/<ko>.ko。
mkdir -p "$OUT"
sed -E "s#(^|[[:space:]])lib/modules/$RELEASE/#$PREFIX/#g" \
  "$SRC/modules.dep" > "$OUT/modules.dep"
cp -f "$SRC/modules.alias" "$OUT/modules.alias"
[ -f "$SRC/modules.softdep" ] && cp -f "$SRC/modules.softdep" "$OUT/modules.softdep"

echo "::depmod::索引已生成: $(ls -1 "$OUT"/modules.{dep,alias,softdep} 2>/dev/null | tr '\n' ' ')"
