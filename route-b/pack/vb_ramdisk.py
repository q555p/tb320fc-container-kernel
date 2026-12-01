#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
vendor_boot.img ramdisk 解包 / 重打工具（TB320FC / SM8475，VNDRBOOT v4）

已核实布局（见 artifact/ROUTE_B_PACKAGING_PLAN.txt §2.5）：
  - header @0；ramdisk lz4 legacy @page(4096)；DTB 集合；AVB0 blob；AVBf footer。
  - ramdisk 内为 newc cpio，ko 平铺 lib/modules/，索引 dep/alias/softdep/load/load.recovery/blocklist。
  - lz4 legacy：magic 0x184c2102，其后 uint32 LE 压缩块长 + 块数据，结束块长=0。

本模块只负责 ramdisk 的 cpio <-> lz4 legacy 闭环与条目读写；整镜像段拼回见 pack_vb.py。
不做任何刷写。
"""
import os
import struct

PAGE = 4096
LZ4_LEGACY_MAGIC = b"\x02\x21\x4c\x18"
CPIO_MAGIC = b"070701"
BLOCK_RAW = 8 * 1024 * 1024  # legacy 块解压上限 8MB（实测块解压后 ≤ 此值）


# ---------------------------------------------------------------- lz4 legacy
def legacy_decompress(stream: bytes) -> bytes:
    import lz4.block
    if stream[:4] != LZ4_LEGACY_MAGIC:
        raise ValueError("不是 lz4 legacy 流（magic 不符）")
    p = 4
    out = bytearray()
    while p < len(stream):
        sz = struct.unpack_from("<I", stream, p)[0]
        if sz == 0:
            break
        comp = stream[p + 4:p + 4 + sz]
        out += lz4.block.decompress(comp, uncompressed_size=BLOCK_RAW)
        p += 4 + sz
    return bytes(out)


def legacy_compress(raw: bytes) -> bytes:
    import lz4.block
    buf = bytearray(LZ4_LEGACY_MAGIC)
    for off in range(0, len(raw), BLOCK_RAW):
        block = raw[off:off + BLOCK_RAW]
        comp = lz4.block.compress(block, store_size=False, mode="high_compression")
        buf += struct.pack("<I", len(comp)) + comp
    buf += struct.pack("<I", 0)  # 结束块
    return bytes(buf)


# ----------------------------------------------------------------- newc cpio
def _hex8(v: int) -> str:
    return f"{v & 0xFFFFFFFF:08x}"


def cpio_parse(data: bytes):
    entries = []
    pos = 0
    while pos + 110 <= len(data):
        if data[pos:pos + 6] != CPIO_MAGIC:
            break
        h = data[pos:pos + 110].decode("ascii")
        fields = [int(h[i:i + 8], 16) for i in range(6, 110, 8)]
        (ino, mode, uid, gid, nlink, mtime, filesize,
         devmaj, devmin, rdevmaj, rdevmin, namesize, chksum) = fields
        name = data[pos + 110:pos + 110 + namesize - 1].decode("utf-8", "replace")
        d = pos + 110 + namesize
        d = (d + 3) & ~3
        content = data[d:d + filesize]
        nxt = (d + filesize + 3) & ~3
        entries.append(dict(name=name, ino=ino, mode=mode, uid=uid, gid=gid, nlink=nlink,
                            mtime=mtime, size=filesize, devmaj=devmaj, devmin=devmin,
                            rdevmaj=rdevmaj, rdevmin=rdevmin, chksum=chksum,
                            content=content))
        pos = nxt
    return entries


def cpio_build(entries) -> bytes:
    out = bytearray()
    for e in entries:
        name = e["name"].encode("utf-8") + b"\0"
        hdr = "".join([
            CPIO_MAGIC.decode(),
            _hex8(e["ino"]), _hex8(e["mode"]), _hex8(e["uid"]), _hex8(e["gide"] if False else e["gid"]),
            _hex8(e["nlink"]), _hex8(e["mtime"]), _hex8(e["size"]),
            _hex8(e["devmaj"]), _hex8(e["devmin"]),
            _hex8(e["rdevmaj"]), _hex8(e["rdevmin"]),
            _hex8(len(name)), _hex8(e["chksum"]),
        ])
        out += hdr.encode("ascii") + name
        out += b"\0" * ((-len(out)) & 3)
        out += e["content"]
        out += b"\0" * ((-len(out)) & 3)
    return bytes(out)


# ------------------------------------------------------------- vendor_boot
def dump_tree(entries, outdir: str, manifest_name: str = ".cpio-manifest.json"):
    """把条目解到目录树；元数据写 manifest JSON，供 load_tree 原样重建。"""
    import json
    os.makedirs(outdir, exist_ok=True)
    manifest = []
    for e in entries:
        if e["name"] != "TRAILER!!!":
            rel = e["name"].lstrip("/")
            dst = os.path.join(outdir, rel)
            if e["mode"] & 0o170000 == 0o040000:  # dir
                os.makedirs(dst, exist_ok=True)
            else:
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as f:
                    f.write(e["content"])
        manifest.append({k: e[k] for k in
                          ("name", "ino", "mode", "uid", "gid", "nlink", "mtime",
                           "size", "devmaj", "devmin", "rdevmaj", "rdevmin", "chksum")})
    with open(os.path.join(outdir, manifest_name), "w") as f:
        json.dump(manifest, f, indent=0)
    return manifest


def load_tree(outdir: str, manifest_name: str = ".cpio-manifest.json"):
    """按 manifest 从目录树重建条目列表（内容以磁盘文件为准）。"""
    import json
    with open(os.path.join(outdir, manifest_name)) as f:
        manifest = json.load(f)
    entries = []
    for m in manifest:
        rel = m["name"].lstrip("/")
        dst = os.path.join(outdir, rel)
        if m["name"] == "TRAILER!!!":
            m["content"] = b""
        elif m["mode"] & 0o170000 == 0o040000:
            m["content"] = b""
        else:
            with open(dst, "rb") as f:
                m["content"] = f.read()
        m["size"] = len(m["content"])
        entries.append(m)
    return entries


def find_ramdisk_stream(img: bytes):
    """返回 (ramdisk 流起始, 流结束)；ramdisk 在 page1 起的 lz4 legacy 段。"""
    off = img.find(LZ4_LEGACY_MAGIC, PAGE)
    if off < 0:
        raise ValueError("镜像内未找到 lz4 legacy magic")
    p = off + 4
    while p < len(img):
        sz = struct.unpack_from("<I", img, p)[0]
        if sz == 0:
            return off, p + 4
        p += 4 + sz
    raise ValueError("ramdisk 流未遇到结束块")


def extract_ramdisk(img_path: str):
    img = open(img_path, "rb").read()
    soff, eoff = find_ramdisk_stream(img)
    cpio = legacy_decompress(img[soff:eoff])
    return img, cpio, (soff, eoff)


if __name__ == "__main__":
    import sys, hashlib
    if len(sys.argv) < 2:
        print("用法: vb_ramdisk.py <vendor_boot.img>  # round-trip 自检")
        sys.exit(1)
    img, cpio, (soff, eoff) = extract_ramdisk(sys.argv[1])
    entries = cpio_parse(cpio)
    ko = [e for e in entries if e["name"].endswith(".ko")]
    print(f"ramdisk 流 @{soff}..{eoff}  cpio={len(cpio)}B  entries={len(entries)}  ko={len(ko)}")

    # round-trip: cpio -> build -> parse 比对
    rebuilt = cpio_build(entries)
    rt = cpio_parse(rebuilt)
    assert len(rt) == len(entries), f"条目数不一致 {len(rt)} vs {len(entries)}"
    for a, b in zip(entries, rt):
        assert a["name"] == b["name"], (a["name"], b["name"])
        assert a["mode"] == b["mode"] and a["size"] == b["size"]
        assert hashlib.sha1(a["content"]).hexdigest() == hashlib.sha1(b["content"]).hexdigest()
    print(f"cpio round-trip OK: {len(rt)} 条目逐一致 (name/mode/size/content)")

    # round-trip: legacy 压缩 -> 解压 比对
    re_lz = legacy_compress(cpio)
    rt_cpio = legacy_decompress(re_lz)
    assert rt_cpio == cpio, "lz4 legacy round-trip 解压内容不一致"
    print(f"lz4 legacy round-trip OK: 原 {len(cpio)}B -> 压缩 {len(re_lz)}B -> 解压逐字节一致")

    # round-trip: 解目录树 -> 按 manifest 重建 cpio 比对
    import tempfile, hashlib
    with tempfile.TemporaryDirectory() as d:
        dump_tree(entries, d)
        rt_entries = load_tree(d)
        assert len(rt_entries) == len(entries), f"树重建条目数 {len(rt_entries)} vs {len(entries)}"
        for a, b in zip(entries, rt_entries):
            assert a["name"] == b["name"] and a["mode"] == b["mode"]
            assert hashlib.sha1(a["content"]).hexdigest() == hashlib.sha1(b["content"]).hexdigest()
        rt_cpio2 = cpio_build(rt_entries)
        assert cpio_parse(rt_cpio2) and len(cpio_parse(rt_cpio2)) == len(entries)
    print("目录树 dump/load round-trip OK: 条目/权限/内容逐一致")
