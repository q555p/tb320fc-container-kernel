#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
rebuild_vbmeta.py — 主 vbmeta descriptor 重组（路线乙打包侧草案，不含签名定型）

背景：重打 vendor_dlkm（及 boot / vendor_boot / dtbo）后，其 root digest / image size /
tree / FEC 布局随之改变。主 vbmeta 中对应条目必须同步指向新值，否则校验失败。本工具复用
avbtool `make_vbmeta_image --include_descriptors_from_image` 的聚合能力（同名分区 descriptor
保留最后一个）：

  1. include 旧主 vbmeta：带入未改动分区的 Hash / Hashtree / Chain descriptor、全部 Prop；
  2. include 新打的镜像：其 footer 内 descriptor 同名覆盖旧条目，带入新 digest / 布局。

签名（先不管）：缺省 `--algorithm NONE` 出未签名 vbmeta。设备固化原厂 RSA4096
公钥（sha1 2597c218…），NONE 或 testkey 自签均验不过；正式定型需原厂私钥（本机无），
或解锁 BL 下关校验临时引导（真机环节由用户执行）。

本工具不执行任何刷写；只在打包机/本地重组 vbmeta 镜像。

覆盖范围：`--dlkm-image` 同步 vendor_dlkm Hashtree；`--extra-image <img>` 可重复传入，
同步已重打的 boot / vendor_boot / dtbo（Hash descriptor）。odm / vendor 分区本路线不改，
不传即保留旧条目。

用法:
  rebuild_vbmeta.py --base-vbmeta <stock_vbmeta.img> --dlkm-image <vendor_dlkm_full.img> \
      --output <new_vbmeta.img> [--extra-image <new_boot.img> ...] \
      [--algorithm NONE] [--key <priv>] [--public-key-metadata <pkmd>] \
      [--rollback-index 0] [--avbtool <path>]
"""

import argparse
import re
import subprocess
import sys

# 旧主 vbmeta 基线（stock/vbmeta.img，2025-12-24 PRC 1.1.478），仅作对照打印
BASELINE_DLKM = {
    "partition": "vendor_dlkm",
    "image_size": 121085952,
    "tree_offset": 121085952,
    "tree_size": 958464,
    "fec_offset": 122044416,
    "fec_size": 966656,
    "hash_algorithm": "sha256",
    "root_digest": "98a3ac1ac4a73b64398b5faf1804216a593747d91bdaf2f7c06d9db35f7818b0",
}


def _run_avbtool(avbtool, args):
    """调 avbtool；avbtool 可为可执行名或 .py 路径（.py 用 python3 调）。"""
    cmd = []
    if avbtool.endswith(".py"):
        cmd += [sys.executable, avbtool]
    else:
        cmd += [avbtool]
    cmd += args
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("avbtool 失败: %s" % " ".join(cmd))
    return proc.stdout


def info_image(avbtool, image):
    return _run_avbtool(avbtool, ["info_image", "--image", image])


def parse_descriptors(text):
    """粗解析 info_image 文本，按 descriptor 块抽字段。返回 {partition_name: fields}。"""
    blocks = re.split(r"\n    (Hash descriptor|Hashtree descriptor|Chain Partition descriptor|Prop):", text)
    # blocks: [头文本, 类型1, 体1, 类型2, 体2, ...]
    out = {}
    for i in range(1, len(blocks) - 1, 2):
        dtype, body = blocks[i], blocks[i + 1]
        fields = {"type": dtype.replace(" descriptor", "").strip()}
        m = re.search(r"Partition Name:\s*(\S+)", body)
        if m:
            fields["partition"] = m.group(1)
        for key, label in (
            ("image_size", "Image Size"),
            ("tree_offset", "Tree Offset"),
            ("tree_size", "Tree Size"),
            ("fec_offset", "FEC offset"),
            ("fec_size", "FEC size"),
            ("root_digest", "Root Digest"),
            ("digest", "Digest"),
            ("salt", "Salt"),
            ("hash_algorithm", "Hash Algorithm"),
        ):
            mm = re.search(label + r":\s*(\S+)", body)
            if mm:
                fields[key] = mm.group(1)
        if "partition" in fields:
            out[fields["partition"]] = fields
    return out


def parse_props(text):
    """解析 info_image 文本里的 Prop，返回 {key: [value, ...]}（保留重复顺序）。"""
    props = {}
    for m in re.finditer(r"Prop:\s*(\S+)\s*->\s*'([^']*)'", text):
        props.setdefault(m.group(1), []).append(m.group(2))
    return props


def _fmt(d, key):
    return d.get(key, "-") if d else "-"


def _digest(desc):
    """Hashtree 取 root_digest，Hash 取 digest。"""
    return desc.get("root_digest") or desc.get("digest") if desc else None


def main(argv):
    ap = argparse.ArgumentParser(description="Rebuild main vbmeta descriptors")
    ap.add_argument("--base-vbmeta", required=True, help="旧主 vbmeta 镜像")
    ap.add_argument("--dlkm-image", required=True, help="新 vendor_dlkm_full.img")
    ap.add_argument("--extra-image", action="append", default=[],
                    help="已重打的 boot/vendor_boot/dtbo 镜像，可重复传入；同名条目覆盖旧值")
    ap.add_argument("--output", required=True)
    ap.add_argument("--algorithm", default="NONE", help="签名算法，缺省 NONE（不签名）")
    ap.add_argument("--key", default=None, help="RSA 私钥；未定型可留空")
    ap.add_argument("--public-key-metadata", default=None)
    ap.add_argument("--rollback-index", type=int, default=0)
    ap.add_argument("--rollback-index-location", type=int, default=0)
    ap.add_argument("--flags", type=int, default=0)
    ap.add_argument("--avbtool", default="avbtool")
    args = ap.parse_args(argv)

    # 1. 回读各新镜像 descriptor 做对照
    base_text = info_image(args.avbtool, args.base_vbmeta)
    base_desc = parse_descriptors(base_text)
    base_props = parse_props(base_text)
    replacements = []  # (partition, image, new_desc)

    dlkm_desc = parse_descriptors(info_image(args.avbtool, args.dlkm_image))
    new_dlkm = dlkm_desc.get("vendor_dlkm")
    if new_dlkm is None:
        raise SystemExit("错误: dlkm 镜像内未找到 vendor_dlkm descriptor")
    replacements.append(("vendor_dlkm", args.dlkm_image, new_dlkm))

    for img in args.extra_image:
        d = parse_descriptors(info_image(args.avbtool, img))
        if not d:
            raise SystemExit("错误: extra 镜像内无 descriptor: %s" % img)
        for part, desc in d.items():
            replacements.append((part, img, desc))

    print("::vbmeta::旧主 vbmeta 条目数: %d" % len(base_desc))
    for part, img, new_desc in replacements:
        old_desc = base_desc.get(part)
        print("::vbmeta::%s 条目对照（旧 -> 新）: %s" % (part, img))
        for key in ("image_size", "tree_offset", "tree_size", "fec_offset",
                     "fec_size", "root_digest", "digest"):
            if key in new_desc or key in (old_desc or {}):
                print("  %-13s %s -> %s" % (
                    key, _fmt(old_desc, key), _fmt(new_desc, key)))

    # 2. 重组 vbmeta：base 先入，新镜像按顺序后入（同名覆盖）
    cmd = [
        "make_vbmeta_image",
        "--output", args.output,
        "--algorithm", args.algorithm,
        "--rollback_index", str(args.rollback_index),
        "--rollback_index_location", str(args.rollback_index_location),
        "--flags", str(args.flags),
        "--include_descriptors_from_image", args.base_vbmeta,
    ]
    for _part, img, _desc in replacements:
        cmd += ["--include_descriptors_from_image", img]
    if args.key:
        cmd += ["--key", args.key]
    if args.public_key_metadata:
        cmd += ["--public_key_metadata", args.public_key_metadata]

    avbtool = args.avbtool
    if avbtool.endswith(".py"):
        subprocess.run([sys.executable, avbtool] + cmd, check=True)
    else:
        subprocess.run([avbtool] + cmd, check=True)

    # 3. 回读断言：被替换分区已指向新 digest；其余分区条目仍在
    out_desc = parse_descriptors(info_image(avbtool, args.output))
    replaced_parts = {part for part, _img, _desc in replacements}
    for part, _img, new_desc in replacements:
        if part not in out_desc:
            raise SystemExit("错误: 重组后缺 %s descriptor" % part)
        if _digest(out_desc[part]) != _digest(new_desc):
            raise SystemExit("错误: 重组后 %s digest 未更新" % part)

    kept = sorted(p for p in base_desc if p not in replaced_parts)
    missing = [p for p in kept if p not in out_desc]
    if missing:
        raise SystemExit("错误: 重组后丢失条目: %s" % ", ".join(missing))

    # 4. Prop 重复检测：avbtool 对无 partition_name 的 Prop 不去重，include 新镜像会
    # 把其 footer 内嵌 Prop 一并 extend。取值相同（本路线 fingerprint/patch 未变）则
    # libavb 运行时取首条，不影响校验；取值冲突才是真风险，直接报错。
    out_props = parse_props(info_image(avbtool, args.output))
    dup_same, dup_diff = [], []
    for key, vals in out_props.items():
        if len(vals) > 1:
            (dup_same if len(set(vals)) == 1 else dup_diff).append(key)
    if dup_diff:
        raise SystemExit("错误: 存在取值冲突的重复 Prop: %s" % ", ".join(dup_diff))

    print("::vbmeta::重组完成 -> %s" % args.output)
    for part, _img, new_desc in replacements:
        print("::vbmeta::%s digest = %s" % (part, _digest(out_desc[part])))
    print("::vbmeta::保留其余条目 %d 个: %s" % (len(kept), ", ".join(kept)))
    print("::vbmeta::Prop %d 条（基底 %d 条）" % (
        sum(len(v) for v in out_props.values()),
        sum(len(v) for v in base_props.values())))
    if dup_same:
        print("::warning::重复 Prop 取值相同、取首条生效（不影响校验）: %s"
              % ", ".join(dup_same))
    if args.algorithm == "NONE":
        print("::warning::当前为 NONE 未签名；设备原厂公钥验不过，须关校验或定型签名（真机环节）")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
