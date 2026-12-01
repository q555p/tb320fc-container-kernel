#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
vendor_boot.img 整镜像段拼回工具（TB320FC / SM8475，VNDRBOOT v4，page 4096）。

在 vb_ramdisk.py（cpio/lz4 ramdisk 闭环）之上，负责整镜像的分段解析与重排：
  header -> vendor ramdisk(s) -> dtb -> vendor ramdisk table -> bootconfig -> AVB0 blob -> [零填充] -> AVBf footer

已从原厂 stock/vendor_boot.img 实测核对的字段偏移（小端 header，大端 footer）：
  header:
    0x08  u32 header_version
    0x0c  u32 page_size
    0x18  u32 vendor_ramdisk_size
    0x830 u32 header_size
    0x834 u32 dtb_size
    0x838 u64 dtb_addr
    0x840 u32 vendor_ramdisk_table_size
    0x844 u32 table_entry_num
    0x848 u32 table_entry_size
    0x84c u32 bootconfig_size
  table entry (v4): u32 ramdisk_size, u32 ramdisk_offset, u32 ramdisk_type, u8 name[32], 余保留到 entry_size
  footer (AVBf, 大端):
    0x00 magic[4] "AVBf"
    0x04 u32 version_major / 0x08 u32 version_minor
    0x0c u64 original_image_size
    0x14 u64 vbmeta_offset
    0x1c u64 vbmeta_size
    0x24 reserved[28]

注意：AVB0 blob 内部记录各段哈希/偏移；本工具只重排段、同步 header 段大小与 footer 偏移，
不重算 AVB 签名。替换 ramdisk 后 AVB 校验会失效，需在打包阶段另行重算 AVB 或关闭校验。
本工具不执行任何刷写。
"""
import struct
import hashlib

PAGE = 4096
FOOTER_LEN = 64
AVB0_MAGIC = b"AVB0"
FOOTER_MAGIC = b"AVBf"

# header 字段偏移
O_VERSION = 0x08
O_PAGE = 0x0c
O_RSIZE = 0x18
O_HSIZE = 0x830
O_DTBSZ = 0x834
O_DTBADDR = 0x838
O_TABSZ = 0x840
O_TENUM = 0x844
O_TESZ = 0x848
O_BOOTCFG = 0x84c


def _align(x: int, page: int) -> int:
    return ((x + page - 1) // page) * page


def parse(img: bytes) -> dict:
    if img[0:8] != b"VNDRBOOT":
        raise ValueError("不是 vendor_boot（magic 不符）")
    page = struct.unpack_from("<I", img, O_PAGE)[0]
    rsize = struct.unpack_from("<I", img, O_RSIZE)[0]
    dtbsz = struct.unpack_from("<I", img, O_DTBSZ)[0]
    tabsz = struct.unpack_from("<I", img, O_TABSZ)[0]
    tesz = struct.unpack_from("<I", img, O_TESZ)[0]
    bootcfg = struct.unpack_from("<I", img, O_BOOTCFG)[0]

    off = page
    ramdisk = img[off:off + rsize]
    off = _align(off + rsize, page)
    dtb = img[off:off + dtbsz]
    off = _align(off + dtbsz, page)
    table = img[off:off + tabsz]
    off = _align(off + tabsz, page)
    bootconfig = img[off:off + bootcfg]
    content_end = _align(off + bootcfg, page)

    footer = img[-FOOTER_LEN:]
    if footer[0:4] != FOOTER_MAGIC:
        raise ValueError("尾部不是 AVBf footer")
    orig_size, voffset, vsize = struct.unpack_from(">QQQ", footer, 0x0c)
    avb_blob = img[voffset:voffset + vsize]
    if avb_blob[0:4] != AVB0_MAGIC:
        raise ValueError("AVB blob magic 不符")

    return dict(
        page=page, rsize=rsize, dtbsz=dtbsz, tabsz=tabsz, tesz=tesz, bootcfg=bootcfg,
        header=img[0:page], ramdisk=ramdisk, dtb=dtb, table=table, bootconfig=bootconfig,
        avb_blob=avb_blob, footer=footer, orig_size=orig_size, voffset=voffset, vsize=vsize,
        total_size=len(img), content_end=content_end,
    )


def rebuild(parsed: dict, new_ramdisk: bytes | None = None) -> bytes:
    """按页对齐重排各段；new_ramdisk 给定时替换 vendor ramdisk 并同步 header/table 大小。"""
    page = parsed["page"]
    header = bytearray(parsed["header"])
    ramdisk = parsed["ramdisk"] if new_ramdisk is None else new_ramdisk

    struct.pack_into("<I", header, O_RSIZE, len(ramdisk))

    # table 首条目：同步 ramdisk_size / offset=0（多条目场景本轮未涉及）
    tabsz = parsed["tabsz"]
    table = bytearray(parsed["table"])
    if tabsz >= 12:
        struct.pack_into("<II", table, 0, len(ramdisk), 0)

    out = bytearray()
    out += header                                  # 0 .. page
    out += ramdisk
    out += b"\0" * (_align(len(out), page) - len(out))
    out += parsed["dtb"]
    out += b"\0" * (_align(len(out), page) - len(out))
    out += bytes(table)
    out += b"\0" * (_align(len(out), page) - len(out))
    out += parsed["bootconfig"]
    out += b"\0" * (_align(len(out), page) - len(out))

    avb_offset = len(out)
    out += parsed["avb_blob"]

    # footer（大端）：original_image_size / vbmeta_offset 指向新内容尾；vbmeta_size 不变
    footer = bytearray(parsed["footer"])
    struct.pack_into(">QQQ", footer, 0x0c, avb_offset, avb_offset, parsed["vsize"])
    out += b"\0" * (parsed["total_size"] - FOOTER_LEN - len(out))
    out += footer

    if len(out) != parsed["total_size"]:
        raise ValueError(f"重排后大小 {len(out)} != 原分区 {parsed['total_size']}")
    return bytes(out)


if __name__ == "__main__":
    import sys, tempfile, os
    if len(sys.argv) < 2:
        print("用法: pack_vb.py <vendor_boot.img>  # 整镜像 round-trip 自检")
        sys.exit(1)
    img = open(sys.argv[1], "rb").read()
    p = parse(img)
    print(f"page={p['page']} rsize={p['rsize']} dtbsz={p['dtbsz']} tabsz={p['tabsz']} "
          f"entry_size={p['tesz']} bootcfg={p['bootcfg']}")
    print(f"avb_offset={p['voffset']} vbmeta_size={p['vsize']} total={p['total_size']}")

    rebuilt = rebuild(p)
    if rebuilt == img:
        print("整镜像 round-trip OK: 无改动重排后逐字节一致")
    else:
        # 定位首个差异便于排查
        for i, (a, b) in enumerate(zip(img, rebuilt)):
            if a != b:
                print(f"首个差异 @0x{i:x}: 原 {a:02x} vs 重排 {b:02x}")
                break
        raise SystemExit("整镜像 round-trip 不一致")

    # 替换为相同 ramdisk 再拼回，验证大小/字段同步路径不报错且内容一致
    rebuilt2 = rebuild(p, new_ramdisk=p["ramdisk"])
    assert rebuilt2 == img, "同内容替换 ramdisk 后应与原镜像一致"
    print("同内容替换 ramdisk 路径 OK: header/table 大小同步后仍逐字节一致")
