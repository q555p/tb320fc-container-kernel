#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
TB320FC 专用 boot.img 字节级换核工具（B 方案最后一环，推荐替代 make-boot.sh）

针对已实测的联想 TB320FC 原厂 boot.img：
  Android boot header v4 / page 4096 / kernel = 裸 arm64 Image（未压缩）
  ramdisk = lz4-legacy / 尾部有 AVB vbmeta blob 与 AVBf footer / 分区镜像 96 MiB

比 magiskboot repack 更稳的地方：
  * 不改 header 里除 kernel_size 之外的任何字段（os_version / cmdline / signature_size 原样）
  * 保留 AVB vbmeta blob 里的 fingerprint 与 security_patch（防回滚关键）
  * 保留文件末尾 AVBf footer
  * 新内核 <= 原内核时走「原地覆盖 + 补零」，整镜像 96 MiB 只有 kernel 区域变化

用法:
  python3 patch-boot.py --kernel out-tb320fc/Image --stock boot_orig.img --out tb320fc-container-boot.img
  # 也接受 Image.gz / Image.lz4，会自动解压成裸 Image
"""
import argparse
import gzip
import hashlib
import os
import struct
import subprocess
import sys

PAGE = 4096
HDR_MAGIC = b"ANDROID!"
ARM64_MAGIC = b"\x4d\x5a\x00\x91"   # "MZ" + 0x91 (ARM64 Image 跳转头)
AVB0 = b"AVB0"
AVBF = b"AVBf"


def align(n, a=PAGE):
    return ((n + a - 1) // a) * a


def die(msg):
    print("!!! " + msg, file=sys.stderr)
    sys.exit(1)


def parse_header(b):
    if b[:8] != HDR_MAGIC:
        die("不是 Android boot.img（magic 不是 ANDROID!）")
    # boot_img_hdr_v4 = v3 + signature_size，全部小端
    vals = struct.unpack_from("<8sIIII16sI1536sI", b, 0)
    (magic, kernel_size, ramdisk_size, os_version, header_size,
     reserved, header_version, cmdline, signature_size) = vals
    if header_version not in (3, 4):
        die(f"只处理 header v3/v4，遇到 v{header_version}")
    if signature_size != 0:
        die(f"signature_size={signature_size} 非 0，本脚本未覆盖这种布局")
    return {
        "kernel_size": kernel_size,
        "ramdisk_size": ramdisk_size,
        "os_version": os_version,
        "header_size": header_size,
        "header_version": header_version,
        "cmdline": cmdline.split(b"\0")[0].decode("utf-8", "replace"),
        "signature_size": signature_size,
    }


def load_kernel(path):
    raw = open(path, "rb").read()
    if raw[:2] == b"\x1f\x8b":
        print("  输入是 gzip，解压为裸 Image")
        raw = gzip.decompress(raw)
    elif raw[:4] in (b"\x02\x21\x4c\x18", b"\x04\x22\x4d\x18"):
        print("  输入是 lz4，解压为裸 Image")
        try:
            import lz4.block  # type: ignore
            raw = lz4.block.decompress(raw[4:], uncompressed_size=64 * 1024 * 1024)
        except Exception:
            try:
                raw = subprocess.check_output(
                    ["lz4", "-dc", path], stderr=subprocess.DEVNULL)
            except Exception as e:
                die("lz4 解压失败，请 `pip install lz4` 或 `apt install lz4`：" + str(e))
    if raw[:4] != ARM64_MAGIC:
        die("内核不是裸 arm64 Image（开头应为 4d 5a 00 91）。"
            "请传 arch/arm64/boot/Image，不要传 vmlinux / ELF / 压缩格式")
    if len(raw) < 5 * 1024 * 1024:
        die(f"内核只有 {len(raw)} 字节，太小，检查 --kernel 是否传错")
    print(f"  裸 Image：{len(raw)} 字节 / {len(raw)/1024/1024:.2f} MiB")
    return raw


def describe(b, h):
    koff = PAGE
    kend = koff + h["kernel_size"]
    roff = align(kend)
    rend = roff + h["ramdisk_size"]
    aoff = align(rend)
    info = {
        "koff": koff, "kend": kend, "roff": roff, "rend": rend, "aoff": aoff,
        "ramdisk": b[roff:rend],
        "avb_page": b[aoff:aoff + PAGE],
        "footer": b[-64:],
    }
    print(f"  header v{h['header_version']}  pagesize={PAGE}  header_size={h['header_size']}")
    print(f"  os_version=0x{h['os_version']:08x}  cmdline={h['cmdline']!r}")
    print(f"  kernel      {koff} .. {kend}  ({h['kernel_size']/1024/1024:.2f} MiB)")
    print(f"  kernel magic {b[koff:koff+8].hex()}  -> {'裸 Image' if b[koff:koff+4]==ARM64_MAGIC else '非裸 Image!'}")
    print(f"  ramdisk     {roff} .. {rend}  ({h['ramdisk_size']/1024/1024:.2f} MiB)  magic={b[roff:roff+4].hex()}")
    print(f"  AVB blob    {aoff} .. {aoff+PAGE}  magic={b[aoff:aoff+4]!r}")
    print(f"  AVB footer  {len(b)-64} .. {len(b)}  magic={b[-64:-60]!r}")
    print(f"  整镜像      {len(b)} 字节 = {len(b)/1024/1024:.2f} MiB")
    return info


def main():
    ap = argparse.ArgumentParser(description="TB320FC boot.img 字节级换核")
    ap.add_argument("--kernel", required=True, help="编译产物 Image / Image.gz / Image.lz4")
    ap.add_argument("--stock", required=True, help="原厂 boot.img（本工具按 TB320FC 布局硬校验）")
    ap.add_argument("--out", default="tb320fc-container-boot.img")
    ap.add_argument("--force-rebuild", action="store_true",
                    help="强制走重建布局（即使新内核更小）")
    args = ap.parse_args()

    for p in (args.kernel, args.stock):
        if not os.path.isfile(p):
            die("文件不存在：" + p)
    if os.path.abspath(args.stock) == os.path.abspath(args.out):
        die("--out 不能和 --stock 是同一个文件")

    b = open(args.stock, "rb").read()
    h = parse_header(b)
    info = describe(b, h)
    if info["avb_page"][:4] != AVB0:
        die("没在预期位置找到 AVB vbmeta blob（AVB0），这份镜像不是实测的 TB320FC 布局，请改用 make-boot.sh")
    if info["footer"][:4] != AVBF:
        die("没找到 AVBf footer，这份镜像不是实测的 TB320FC 布局，请改用 make-boot.sh")
    if b[info["koff"]:info["koff"] + 4] != ARM64_MAGIC:
        die("原厂 kernel 不是裸 Image，与实测不符，请改用 make-boot.sh")

    new = load_kernel(args.kernel)
    orig_ksz = h["kernel_size"]

    # ---------- 模式 A: 原地覆盖 + 补零（最稳，header/AVB/footer 全不动） ----------
    if not args.force_rebuild and len(new) <= orig_ksz:
        print("\n>>> 模式 A：原地覆盖 + 尾部补零（整镜像结构完全不变）")
        out = bytearray(b)
        out[info["koff"]:info["koff"] + len(new)] = new
        out[info["koff"] + len(new):info["kend"]] = b"\0" * (orig_ksz - len(new))
        # header 里 kernel_size 保持原值：bootloader 多载入的补零会被内核忽略
        out_roff = info["roff"]
        out_aoff = info["aoff"]
        out_ksz = orig_ksz
        mode = "A(原地覆盖)"
    # ---------- 模式 B: 重建布局（新内核更大时） ----------
    else:
        if not args.force_rebuild:
            print(f"\n>>> 新内核比原厂大 {len(new)-orig_ksz} 字节，自动切到模式 B")
        print(">>> 模式 B：重建布局（header 只改 kernel_size，ramdisk/AVB/footer 原样搬移）")
        out = bytearray(len(b))          # 保持 96 MiB 分区大小
        hdr = bytearray(b[:PAGE])
        struct.pack_into("<I", hdr, 8, len(new))
        out[:PAGE] = hdr
        out[PAGE:PAGE + len(new)] = new
        out_roff = align(PAGE + len(new))
        out[out_roff:out_roff + h["ramdisk_size"]] = info["ramdisk"]
        out_aoff = align(out_roff + h["ramdisk_size"])
        out[out_aoff:out_aoff + PAGE] = info["avb_page"]
        out[-64:] = info["footer"]
        out_ksz = len(new)
        mode = "B(重建布局)"

    # ---------- 回读自检 ----------
    o = bytes(out)
    h2 = parse_header(o)
    assert h2["kernel_size"] == out_ksz, "kernel_size 回读不一致"
    assert o[PAGE:PAGE + len(new)] == new, "kernel 回读不一致"
    if mode.startswith("A"):
        assert o[info["koff"] + len(new):info["kend"]] == b"\0" * (orig_ksz - len(new)), "补零区异常"
    else:
        # 模式 B：新 kernel 之后到 ramdisk 起始之间应是 4096 对齐的零填充
        assert o[PAGE + len(new):out_roff] == b"\0" * (out_roff - PAGE - len(new)), "对齐填充异常"
    assert o[out_roff:out_roff + h["ramdisk_size"]] == info["ramdisk"], "ramdisk 被改动"
    assert o[out_aoff:out_aoff + PAGE] == info["avb_page"], "AVB vbmeta blob 被改动"
    assert o[-64:] == info["footer"], "AVB footer 被改动"
    # header 除 kernel_size 外必须逐字节一致
    a, c = bytearray(b[:PAGE]), bytearray(o[:PAGE])
    a[8:12] = c[8:12] = b"\0" * 4
    assert a == c, "header 除 kernel_size 外出现了意外改动"

    if mode.startswith("B"):
        print("  注意：重建后 AVB footer 里的 vbmeta_offset 仍是旧值；"
              "刷机前必须 `fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img`")

    open(args.out, "wb").write(o)
    md5 = hashlib.md5(o).hexdigest()
    sha1 = hashlib.sha1(o).hexdigest()
    print(f"\n>>> 完成 [{mode}]")
    print(f"  产物      {args.out}  {len(o)} 字节 ({len(o)/1024/1024:.2f} MiB)")
    print(f"  MD5       {md5}")
    print(f"  SHA1      {sha1}")
    print(f"  kernel    {len(new)} 字节 (原厂 {orig_ksz})")
    print(f"  ramdisk   @ {out_roff}  (原厂 @ {info['roff']})")
    print("""
下一步（顺序别反）:
  adb reboot bootloader
  fastboot getvar unlocked                     # 必须 yes
  fastboot getvar current-slot                # a 还是 b
  fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img   # 只需一次, 会清数据
  fastboot boot <产物>                         # 先临时启动, 开不了机重启即回原样
  # 确认触摸/WiFi/声音/root 都正常后:
  fastboot flash boot_a <产物>                 # 按 current-slot 换成 boot_b
  fastboot reboot
回退: fastboot flash boot_a 原厂boot.img ; fastboot reboot
""")


if __name__ == "__main__":
    main()
