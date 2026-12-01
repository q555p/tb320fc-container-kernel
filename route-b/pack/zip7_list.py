#!/usr/bin/env python3
"""
7z 尾目录定向解析器（不解压任何归档文件数据）。

用途：在只有 HTTP Range 访问、不下载整包的前提下，读出 7z 尾部目录头，
列出每个归档条目所属的 solid block、解压大小与块内次序，用于判断某个大镜像
（如 super_*.img）落在哪个 solid 块、能否低成本定向提取。

已验证对象：TB320FC_ZUX_OS_1.1.478_Tool.7z（5,190,859,394 B，3 solid block）。

两种用法：
  1) 在线（需可访问的临时直链，rkey/fldc 会过期）：
       python3 zip7_list.py --url "<multimedia .../download?...>" --csv out.csv
  2) 离线缓存（已落盘的头/目录压缩流/解压后目录头）：
       python3 zip7_list.py --nh nh.bin --dir-comp dir-comp.bin --header header.bin --csv out.csv

依赖：py7zr（复用其 PackInfo/UnpackInfo/FilesInfo 与 variant 解析）、标准 lzma。
注意：packpos 在 7z 中相对 32B 签名头，绝对偏移 = 32 + packpos。
"""
import argparse
import csv
import io
import struct
import sys
import urllib.request
import lzma

from py7zr import archiveinfo as A

MAGIC = bytes.fromhex("377abcaf271c")
SIG_SIZE = 32


def http_get(url: str, start: int, end: int) -> bytes:
    req = urllib.request.Request(url, headers={"Range": f"bytes={start}-{end}"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read()


def decode_lzma1(props: bytes, comp: bytes, out_size: int) -> bytes:
    filt = [lzma._decode_filter_properties(lzma.FILTER_LZMA1, props)]
    dec = lzma.LZMADecompressor(format=lzma.FORMAT_RAW, filters=filt)
    return dec.decompress(comp, max_length=out_size)


def load_header_online(url: str) -> bytes:
    sig = http_get(url, 0, SIG_SIZE - 1)
    if sig[:6] != MAGIC:
        sys.exit("not a 7z archive")
    nho, nhs = struct.unpack_from("<QQ", sig, 12)
    nh_start = SIG_SIZE + nho
    nh = http_get(url, nh_start, nh_start + nhs - 1)

    buf = io.BytesIO(nh)
    if buf.read(1) != bytes([0x11]):  # kEncodedHeader
        sys.exit("next header is not EncodedHeader (plain header unsupported here)")
    hs = A.HeaderStreamsInfo.retrieve(buf)
    pi, ui = hs.packinfo, hs.unpackinfo
    folder = ui.folders[0]
    coder = folder.coders[0]
    comp_start = SIG_SIZE + pi.packpos
    comp = http_get(url, comp_start, comp_start + pi.packsizes[0] - 1)
    method = coder["method"].hex()
    if method == "030101":  # LZMA1
        return decode_lzma1(coder["properties"], comp, folder.unpacksizes[-1])
    # LZMA2 (21) 目录头在本对象未出现；如需要可在此扩展 FORMAT_RAW LZMA2。
    sys.exit(f"unsupported header coder {method}")


def parse_header(header: bytes):
    b = io.BytesIO(header)
    if b.read(1) != bytes([0x01]):  # kHeader
        sys.exit("decoded header is not kHeader")
    if b.read(1) != bytes([0x04]):  # kMainStreamsInfo
        sys.exit("missing MainStreamsInfo")
    si = A.StreamsInfo.retrieve(b)
    b.read(1)  # kFilesInfo
    fi = A.FilesInfo.retrieve(b)

    sizes = si.substreamsinfo.unpacksizes
    counts = si.substreamsinfo.num_unpackstreams_folders
    packs = si.packinfo.packsizes
    files = [f for f in fi.files if not f.get("emptystream")]

    bounds, acc = [], 0
    for n in counts:
        bounds.append((acc, acc + n))
        acc += n

    def folder_of(i):
        for k, (a, c) in enumerate(bounds):
            if a <= i < c:
                return k
        return -1

    rows = []
    for i, f in enumerate(files):
        rows.append({
            "idx": i,
            "block": folder_of(i),
            "unpack_size": sizes[i],
            "path": f["filename"],
        })
    return rows, counts, sizes, packs, si


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url")
    ap.add_argument("--nh")
    ap.add_argument("--dir-comp")
    ap.add_argument("--header")
    ap.add_argument("--csv", required=True)
    args = ap.parse_args()

    if args.url:
        header = load_header_online(args.url)
    else:
        header = open(args.header, "rb").read()

    rows, counts, sizes, packs, si = parse_header(header)

    with open(args.csv, "w", newline="") as fp:
        w = csv.DictWriter(fp, fieldnames=["idx", "block", "unpack_size", "path"])
        w.writeheader()
        w.writerows(rows)

    for k, (a, c) in enumerate(zip(range(len(counts)), counts)):
        lo = sum(counts[:k])
        hi = lo + counts[k]
        coders = [x["method"].hex() for x in si.unpackinfo.folders[k].coders]
        print(f"block{k}: files {counts[k]}, unpack {sum(sizes[lo:hi]):,}, "
              f"pack {packs[k]:,}, coder {coders}")
    print(f"wrote {len(rows)} rows -> {args.csv}")


if __name__ == "__main__":
    main()
