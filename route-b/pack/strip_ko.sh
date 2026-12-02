#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# ko strip-debug · 路线乙打包前置草案
#
# 背景：编出的 *.ko 带大量 .debug_* 段，打包前去调试段缩体积（#17 实测全量
# 1130.4 MiB → strip-debug 72.4 MiB，压缩比 6.4%；dlkm 侧 63.5 MiB < dlkm 数据区可用上限 ≈113.6 MiB）。
#
# 纪律:
#   - 只去 .debug_* 段, 保留 .modinfo/.symtab/__versions/__ksymtab*/重定位节;
#     不用 --strip-unneeded (REL ko 去本地符号有破坏重定位风险)。
#   - raw ko 不覆盖: 输出另置 <release>/strip-ko/, 供 audit/符号复核仍用 ko/ 原件。
#   - 工具缺失或个别 ko 失败均降级 warning, 不阻断产物收集。
#
# 用法:
#   strip_ko.sh <release_dir> [out_subdir]
#     release_dir  含 ko/平铺 *.ko 的产物目录
#     out_subdir   strip 产物子目录名, 默认 strip-ko
#
# 工具优先级 (runner 应带 LLVM; 本机 x86_64 无 aarch64 后端, 只能 objcopy 兜底):
#   1. llvm-strip --strip-debug
#   2. aarch64-linux-gnu-strip --strip-debug  (交叉 binutils)
#   3. objcopy -I elf64-little -O elf64-little --strip-debug (通用 ELF 后端, 不解析架构)
#   注: 不调用裸 `strip` —— 未编 aarch64 后端的 host binutils 会报 "Unable to recognise format"。
set -u

REL="${1:?release dir required}"
SUBDIR="${2:-strip-ko}"
SRC="$REL/ko"
DST="$REL/$SUBDIR"

[ -d "$SRC" ] || { echo "::error::$SRC 不存在" >&2; exit 1; }
mapfile -t KOS < <(find "$SRC" -maxdepth 1 -type f -name '*.ko' | sort)
[ ${#KOS[@]} -gt 0 ] || { echo "::warning::$SRC 无 ko, 跳过 strip" >&2; exit 0; }

# 选 strip 工具 (命令回显到 STRIP_BIN, 参数回显到 STRIP_ARGS)
# 语义分两种:
#   strip / llvm-strip: 第二位置参数仍是输入文件, 输出必须用 -o <out>;
#   objcopy: 第二位置参数是输出 (infile outfile)。
# 历史 bug: 曾把 strip 当 objcopy 传 "$ko" "$out", strip 把不存在的 out 当输入打开
#   → 385 个全报 No such file, 反把第一个参数 $ko 原地 strip, 副本目录/TSV 落空。
STRIP_BIN=""
STRIP_ARGS=()
STRIP_MODE=""
if command -v llvm-strip >/dev/null 2>&1; then
  STRIP_BIN="llvm-strip"; STRIP_ARGS=(--strip-debug); STRIP_MODE=strip
elif command -v aarch64-linux-gnu-strip >/dev/null 2>&1; then
  STRIP_BIN="aarch64-linux-gnu-strip"; STRIP_ARGS=(--strip-debug); STRIP_MODE=strip
elif command -v objcopy >/dev/null 2>&1; then
  STRIP_BIN="objcopy"; STRIP_ARGS=(-I elf64-little -O elf64-little --strip-debug); STRIP_MODE=objcopy
else
  echo "::warning::无 llvm-strip / 交叉 strip / objcopy, 跳过 strip (ko 产物不受影响)" >&2
  exit 0
fi

mkdir -p "$DST"
TSV="$REL/strip_size.tsv"
: > "$TSV"

ok=0; fail=0
for ko in "${KOS[@]}"; do
  base="$(basename "$ko")"
  raw="$(stat -c %s "$ko" 2>/dev/null || echo 0)"
  out="$DST/$base"
  if [ "$STRIP_MODE" = "strip" ]; then
    # strip/llvm-strip: -o 指定输出, 输入 $ko 保持原样
    "$STRIP_BIN" "${STRIP_ARGS[@]}" -o "$out" "$ko" 2>>"$REL/strip-strip.log"
  else
    # objcopy: 位置参数 infile outfile
    "$STRIP_BIN" "${STRIP_ARGS[@]}" "$ko" "$out" 2>>"$REL/strip-strip.log"
  fi
  if [ $? -eq 0 ]; then
    [ -s "$out" ] || { echo "::warning::$base strip 后为空, 丢弃" >&2; rm -f "$out"; fail=$((fail+1)); continue; }
    st="$(stat -c %s "$out" 2>/dev/null || echo 0)"
    printf '%s\t%s\t%s\n' "$base" "$raw" "$st" >> "$TSV"
    ok=$((ok+1))
  else
    echo "::warning::$base strip 失败, 保留 raw" >&2
    rm -f "$out"
    fail=$((fail+1))
  fi
done

raw_total="$(awk '{s+=$2} END{print s}' "$TSV")"
strip_total="$(awk '{s+=$3} END{print s}' "$TSV")"
echo "::strip:: $STRIP_BIN ${STRIP_ARGS[*]}  ok=$ok fail=$fail  raw=${raw_total}B  strip=${strip_total}B"
[ "$fail" -gt 0 ] && echo "::warning::$fail 个 ko strip 失败, 详见 strip-strip.log" >&2
exit 0
