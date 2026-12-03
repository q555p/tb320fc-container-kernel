#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ref_hash_footer.py — 为 boot / vendor_boot / dtbo 重算 AVB Hash footer（路线乙打包侧）。

背景：这三个分区在原厂镜像里 footer 均为 ``Algorithm: NONE``（不自签），只内嵌
Hash descriptor；完整性由主 vbmeta 顶层根钥签名保护。换核 / 换 ramdisk / 换 dtbo 后，
分区内容改变，旧 footer 的 digest 随之失效。本工具：

  1. 剥掉输入镜像尾部旧的 AVBf footer / AVB0 vbmeta blob（若是裸内容则原样保留）；
  2. 调 avbtool ``add_hash_footer`` 按分区基线参数重算 Hash footer（footer 保持 NONE，
     不传私钥；分区不各自签名）；
  3. 回读 info_image 对账：partition_name / hash_algorithm / salt / image_size / digest，
     产出的整卷镜像交给 ``rebuild_vbmeta.py --extra-image`` 聚合进主 vbmeta，再由根钥重签。

基线（stock/ 原厂镜像实测，2025-12-24 PRC 1.1.478）：salt 沿用原厂，partition_size
为整卷分区大小；digest_ref 为原厂值，仅作对照打印（新内容 digest 必然不同）。

用法:
  ref_hash_footer.py --partition boot --image <in.img> --output <out.img> \
      [--avbtool <path>] [--salt <hex>] [--partition-size <bytes>]

本工具不执行任何刷写；只在打包机/本地重算分区 footer。
"""
import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

FOOTER_LEN = 64
FOOTER_MAGIC = b"AVBf"

# 分区基线：partition_size 整卷；salt 沿用原厂；digest_ref 原厂对照值（新镜像不相等）。
BASELINE = {
    "boot": {
        "partition_size": 100663296,
        "salt": "29e6604a3fbf2ac63c17d232a172e9e63e80392da2c45c850b398eff1a4685a3",
        "digest_ref": "983287cd8bf0edd52fa98341b71a33027ba937bd66a84d3736327041dd97ebc1",
    },
    "vendor_boot": {
        "partition_size": 100663296,
        "salt": "752648bb7063c713110e96d27947571247ae3221cfb77ef05d704044e5ca03b1",
        "digest_ref": "9dbe52f019a71200397dd1af8b4176a9746aba7a3271cf74b69ee4129f36cfba",
    },
    "dtbo": {
        "partition_size": 24117248,
        "salt": "752648bb7063c713110e96d27947571247ae3221cfb77ef05d704044e5ca03b1",
        "digest_ref": "6e5718bafc94ba60a883400a0ff02bc2baf5fdc20f62c7bef8270d7f48be91d7",
    },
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


def strip_footer(img: bytes) -> bytes:
    """尾部带 AVBf 时按 original_image_size 截断剥掉旧 footer/vbmeta blob；否则原样。"""
    if len(img) >= FOOTER_LEN and img[-FOOTER_LEN:-FOOTER_LEN + 4] == FOOTER_MAGIC:
        orig = struct.unpack_from(">Q", img, len(img) - FOOTER_LEN + 0x0c)[0]
        if 0 < orig <= len(img):
            return img[:orig]
    return img


def info_image(avbtool, image):
    return _run_avbtool(avbtool, ["info_image", "--image", image])


def parse_hash_desc(text: str) -> dict:
    """抽首个 Hash descriptor 的字段。"""
    fields = {}
    m = re.search(r"Hash descriptor:.*?Partition Name:\s*(\S+)", text, re.S)
    if m:
        fields["partition"] = m.group(1)
    for key, label in (
        ("image_size", "Image Size"),
        ("hash_algorithm", "Hash Algorithm"),
        ("salt", "Salt"),
        ("digest", "Digest"),
        ("flags", "Flags"),
    ):
        mm = re.search(label + r":\s*(\S+)", text)
        if mm:
            fields[key] = mm.group(1)
    return fields


def main(argv):
    ap = argparse.ArgumentParser(description="Recompute AVB Hash footer for boot/vendor_boot/dtbo")
    ap.add_argument("--partition", required=True, choices=sorted(BASELINE),
                    help="分区名，基线参数内置")
    ap.add_argument("--image", required=True, help="输入镜像（可带旧 footer，会先剥除）")
    ap.add_argument("--output", required=True, help="重算 footer 后的整卷镜像")
    ap.add_argument("--avbtool", default="avbtool")
    ap.add_argument("--salt", default=None, help="覆盖基线 salt（hex）；默认沿用原厂")
    ap.add_argument("--partition-size", type=int, default=None,
                    help="覆盖基线整卷分区大小（字节）；默认按基线")
    args = ap.parse_args(argv)

    base = BASELINE[args.partition]
    salt = args.salt or base["salt"]
    part_size = args.partition_size or base["partition_size"]

    if not os.path.isfile(args.image):
        raise SystemExit("错误: 输入镜像不存在: %s" % args.image)
    img = open(args.image, "rb").read()
    content = strip_footer(img)
    print("::footer::%s 输入 %d B，剥旧 footer 后内容 %d B"
          % (args.partition, len(img), len(content)))

    # add_hash_footer 就地在工作副本上追加 vbmeta blob + footer
    with tempfile.TemporaryDirectory() as td:
        work = os.path.join(td, "work.img")
        open(work, "wb").write(content)
        _run_avbtool(args.avbtool, [
            "add_hash_footer",
            "--image", work,
            "--partition_size", str(part_size),
            "--partition_name", args.partition,
            "--hash_algorithm", "sha256",
            "--salt", salt,
            "--rollback_index", "0",
        ])
        shutil.copyfile(work, args.output)

    text = info_image(args.avbtool, args.output)
    desc = parse_hash_desc(text)

    # 对账：分区名 / 算法 / salt 必须与基线一致；digest 新内容不与原厂对照值相等属正常
    if desc.get("partition") != args.partition:
        raise SystemExit("错误: 回读分区名不符: %s" % desc.get("partition"))
    if desc.get("hash_algorithm") != "sha256":
        raise SystemExit("错误: hash 算法不符: %s" % desc.get("hash_algorithm"))
    if desc.get("salt") != salt:
        raise SystemExit("错误: salt 回读不符: %s" % desc.get("salt"))

    print("::footer::%s 重算完成 -> %s" % (args.partition, args.output))
    print("  partition_size = %d" % part_size)
    print("  hash_algorithm = %s" % desc.get("hash_algorithm"))
    print("  salt           = %s" % desc.get("salt"))
    print("  image_size     = %s" % desc.get("image_size", "-"))
    print("  digest         = %s" % desc.get("digest", "-"))
    if base["digest_ref"] != desc.get("digest"):
        print("::footer::注: digest 与原厂 %s 不同（内容已换，属预期）；原厂对照 %s"
              % (desc.get("digest", "-"), base["digest_ref"]))
    else:
        print("::footer::digest 与原厂一致（内容未变 round-trip 复原）")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
