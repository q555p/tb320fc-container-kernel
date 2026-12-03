#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""按侧清单过滤并归一化模块索引（路线乙打包兜底草案）。

背景：CI 回收的 modules.dep / modules.alias / modules.softdep 是整套
（ramdisk 侧 + dlkm 侧混合）的裸名索引。打 vendor_dlkm 镜像时，只应保留
dlkm 侧 ko 的条目，并把 dep 行字段归一化到运行时路径前缀。

原厂实测口径（artifact/stock/dlkm-extract）:
  - modules.dep      : 主条目与依赖项均带 ``/vendor/lib/modules/<name>.ko`` 前缀；
  - modules.alias    : ``alias <pattern> <ko>``，末字段裸 ko 名（无路径、无 .ko）；
  - modules.softdep  : ``softdep <ko> pre: <ko> ...``，字段均裸名（无路径）；
  - 注释行 ``#`` 与空行原样透传。

双侧 dep 经核验完全自洽：dlkm 侧引用全部在 /vendor/lib/modules，ramdisk 侧
全部在 /lib/modules，不存在跨侧条目，因此按主条目所属侧过滤是安全的。

优先策略：打包机若有 kmod/depmod，应在 staging 目录内重新 depmod 生成本侧索引；
本脚本是 depmod 不可用时的兜底过滤 + 前缀归一化，不替代 depmod 的依赖拓扑计算。

用法:
  filter_idx.py --release <release_dir> --side-list <dlkm_side.txt> \
      --out <stage_dir> [--dep-prefix /vendor/lib/modules]

输入 side-list：一行一个裸名（可带 .ko，可带 # 注释）。
输出：<stage_dir>/modules.dep、modules.alias、modules.softdep。
"""
import argparse
import os
import sys


def base(name: str) -> str:
    return name[:-3] if name.endswith(".ko") else name


def load_side(path: str) -> set:
    side = set()
    with open(path) as f:
        for ln in f:
            n = ln.strip()
            if not n or n.startswith("#"):
                continue
            side.add(base(n))
    return side


def normalize_dep_token(tok: str, prefix: str) -> str:
    if tok.startswith("/"):
        return tok
    return prefix.rstrip("/") + "/" + tok


def filter_dep(rel: str, side: set, prefix: str, out: str) -> tuple[int, int]:
    src = os.path.join(rel, "modules.dep")
    kept = dropped = 0
    if not os.path.exists(src):
        return 0, 0
    with open(src) as f, open(os.path.join(out, "modules.dep"), "w") as w:
        for ln in f:
            s = ln.rstrip("\n")
            if not s.strip() or s.startswith("#"):
                w.write(ln)
                continue
            main, _, rest = s.partition(":")
            if base(main.strip()) not in side:
                dropped += 1
                continue
            # 依赖项仅保留同侧 ko；跨侧依赖（ramdisk 侧基础 ko 或 built-in）由
            # 对应侧索引声明，按原厂口径不列入本侧 dep（见原厂 dlkm dep 全在
            # /vendor/lib/modules、无跨侧引用）。
            deps = [
                normalize_dep_token(t, prefix)
                for t in rest.split()
                if base(t) in side
            ]
            main_n = normalize_dep_token(main.strip(), prefix)
            w.write(main_n + ":" + (" " + " ".join(deps) if deps else "") + "\n")
            kept += 1
    return kept, dropped


def filter_alias(rel: str, side: set, out: str) -> tuple[int, int]:
    src = os.path.join(rel, "modules.alias")
    kept = dropped = 0
    if not os.path.exists(src):
        return 0, 0
    with open(src) as f, open(os.path.join(out, "modules.alias"), "w") as w:
        for ln in f:
            s = ln.rstrip("\n")
            if not s.strip() or s.startswith("#"):
                w.write(ln)
                continue
            fields = s.split()
            if base(fields[-1]) not in side:
                dropped += 1
                continue
            w.write(s + "\n")
            kept += 1
    return kept, dropped


def filter_softdep(rel: str, side: set, out: str) -> tuple[int, int]:
    src = os.path.join(rel, "modules.softdep")
    kept = dropped = 0
    if not os.path.exists(src):
        return 0, 0
    with open(src) as f, open(os.path.join(out, "modules.softdep"), "w") as w:
        for ln in f:
            s = ln.rstrip("\n")
            if not s.strip() or s.startswith("#"):
                w.write(ln)
                continue
            fields = s.split()
            # softdep <ko> pre: ... ；ko 在第二字段
            if len(fields) < 2 or base(fields[1]) not in side:
                dropped += 1
                continue
            w.write(s + "\n")
            kept += 1
    return kept, dropped


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--release", required=True)
    ap.add_argument("--side-list", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--dep-prefix", default="/vendor/lib/modules")
    a = ap.parse_args()

    if not os.path.isdir(a.release):
        print(f"::error::release 目录缺失: {a.release}", file=sys.stderr)
        return 1
    if not os.path.isfile(a.side_list):
        print(f"::error::side-list 缺失: {a.side_list}", file=sys.stderr)
        return 1
    os.makedirs(a.out, exist_ok=True)

    side = load_side(a.side_list)
    dk, dd = filter_dep(a.release, side, a.dep_prefix, a.out)
    ak, ad = filter_alias(a.release, side, a.out)
    sk, sd = filter_softdep(a.release, side, a.out)

    print(f"::filter-idx::side={len(side)}  dep 保留 {dk} 滤除 {dd}；"
          f"alias 保留 {ak} 滤除 {ad}；softdep 保留 {sk} 滤除 {sd}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
