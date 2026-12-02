#!/usr/bin/env python3
"""load 清单合并（路线乙打包辅助草案，方案 §5b）。

背景：CI 回收的 modules.load.* 是从社区设备树固定配置复制的原厂子集；#17 新编出、
但社区清单漏列的 ko（smsc/smsc95xx/nt36523-spi）需按**原厂真机索引**补回对应分层。

规则:
  每档以产物现有清单为基底，追加「原厂该档清单列出 ∩ 本次已编出(built-modules.list) − 基底已有」的 ko。
  未编出的原厂 ko（blocklist 测试模块、未载 WLAN 变体）不补。

用法:
  merge_load_lists.py --release <release_dir> \
      --factory-first <原厂 ramdisk modules.load> \
      --factory-recovery <原厂 modules.load.recovery> \
      --factory-dlkm <原厂 dlkm modules.load> \
      --out <输出目录>

输入清单内条目为裸 ko 名（basename.ko），输出同口径。
"""
import argparse, os, sys

def load_names(p):
    out = []
    if not os.path.exists(p):
        return out
    for ln in open(p):
        n = ln.strip()
        if n and not n.startswith("#"):
            out.append(n)
    return out

def base(n):
    return n[:-3] if n.endswith(".ko") else n

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--release", required=True)
    ap.add_argument("--factory-first", required=True)
    ap.add_argument("--factory-recovery", required=True)
    ap.add_argument("--factory-dlkm", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()

    built = {base(x) for x in load_names(os.path.join(a.release, "built-modules.list"))}

    tiers = [
        ("modules.load.first_stage",
         os.path.join(a.release, "modules.load.first_stage"), a.factory_first),
        ("modules.load.recovery",
         os.path.join(a.release, "modules.load.recovery"), a.factory_recovery),
        ("modules.load.vendor_dlkm",
         os.path.join(a.release, "modules.load.vendor_dlkm"), a.factory_dlkm),
    ]

    os.makedirs(a.out, exist_ok=True)
    report = []
    for name, prod_p, fac_p in tiers:
        base_list = load_names(prod_p)
        fac_list = load_names(fac_p)
        base_set = {base(x) for x in base_list}
        append, skip = [], []
        for n in fac_list:
            b = base(n)
            if b in base_set:
                continue
            if b in built:
                append.append(n)          # 已编出，补入
            else:
                skip.append(n)            # 未编出，不补
        merged = base_list + append
        with open(os.path.join(a.out, name), "w") as f:
            f.write("\n".join(merged) + "\n")
        report.append(
            f"[{name}] 基底 {len(base_list)} + 追加 {len(append)} = {len(merged)}；"
            f"跳过未编出 {len(skip)}: {skip}")
        if append:
            report.append(f"    追加: {[base(x) for x in append]}")

    print("\n".join(report))
    with open(os.path.join(a.out, "merge-report.txt"), "w") as f:
        f.write("\n".join(report) + "\n")

if __name__ == "__main__":
    main()
