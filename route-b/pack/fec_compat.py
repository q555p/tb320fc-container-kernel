#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
fec_compat.py — AVB/dm-verity FEC 兼容编码器（路线乙打包垫片）

背景：avbtool `add_hashtree_footer` 生成 FEC 时调用外部 `fec` 二进制：
  fec --print-fec-size <image_size> --roots <n>
  fec --encode --roots <n> <input> <fec_out>

官方 fec 来自 AOSP system/extras（verity/fec CLI + libfec + libfec_rs），
其 RS 库与 libbase/libsparse 等 Android 专有依赖在本地打包环境凑不齐。本垫片
用纯 Python 复刻其编码与磁盘格式，接口/字段/交错/参数对齐 AOSP 10.0.0+r36
源码（artifact/fec-src/.../verity/fec、libfec/include/fec/{ecc.h,io.h}）：

  - RS(255, 255-roots)，symsize=8，gfpoly=0x11d，fcr=0，prim=1，pad=0
    （即 FEC_PARAMS(roots)，见 ecc.h）；Karn 标准系统码移位寄存器编码。
  - 块大小 FEC_BLOCKSIZE=4096；blocks=ceil(size/4096)；rounds=ceil(blocks/rs_n)。
  - 字节交错：offset(i) = (i // rs_n) + (i % rs_n) * rounds * 4096，越界补 0。
  - 输出 = fec 奇偶数据(rounds*roots*4096) + 4096 字节 footer 块；footer 末尾
    60 字节 fec_header（与 AOSP io.h struct fec_header 对齐，avbtool 按
    FEC_FOOTER_FORMAT='<LLLLLQ32s' 回读），头部另存一份副本，中间填 0。

注意：FEC 仅用于坏块纠错，不参与 verity 完整性判定。编码侧代数自洽已由 `--selftest`
校验（syndrome 全 0 / 错码可检出 / footer 回读自洽）；纠错解码由设备内核 dm-verity-fec
完成，解码兼容性须真机回环确认；首验可走 --do_not_generate_fec（roots=0）降级路径。
"""

import argparse
import hashlib
import os
import struct
import sys

FEC_BLOCKSIZE = 4096
FEC_RSM = 255
FEC_DEFAULT_ROOTS = 2
FEC_MAGIC = 0xFECFECFE
FEC_VERSION = 0
# struct fec_header { u32 magic, version, size, roots, fec_size; u64 inp_size; u8 hash[32] }
FEC_HEADER_FORMAT = "<LLLLLQ32s"
FEC_HEADER_SIZE = struct.calcsize(FEC_HEADER_FORMAT)  # 60


def div_round_up(x, y):
    return (x // y) + (1 if x % y > 0 else 0)


def fec_ecc_get_size(file_size, roots):
    """对齐 ecc.h fec_ecc_get_size：含 footer 块的总 FEC 字节数。"""
    rs_n = FEC_RSM - roots
    blocks = div_round_up(file_size, FEC_BLOCKSIZE)
    rounds = div_round_up(blocks, rs_n)
    return rounds * roots * FEC_BLOCKSIZE + FEC_BLOCKSIZE


class RSCodec:
    """Karn/Phil Karn GF(256) 系统码编码器，参数对齐 libfec FEC_PARAMS。"""

    def __init__(self, nroots, symsize=8, gfpoly=0x11D, fcr=0, prim=1):
        self.mm = symsize
        self.nn = (1 << symsize) - 1  # 255
        self.fcr = fcr
        self.prim = prim
        self.nroots = nroots
        self.rs_n = self.nn - nroots

        # 生成伽罗瓦域对数/反对数表（照搬内核 codec_init GF 表构建）
        self.alpha_to = [0] * (self.nn + 1)
        self.index_of = [self.nn] * (self.nn + 1)
        sr = 1
        for i in range(self.nn):
            self.index_of[sr] = i
            self.alpha_to[i] = sr
            sr <<= 1
            if sr & (1 << symsize):
                sr ^= gfpoly
            sr &= self.nn
        self.alpha_to[self.nn] = 0

        # 由根 fcr*prim + i*prim 生成生成多项式（指数形式 → 转 index 形式）
        genpoly = [1]
        for i in range(nroots):
            root = fcr * prim + i * prim
            genpoly.append(1)
            for j in range(i, 0, -1):
                if genpoly[j] != 0:
                    genpoly[j] = genpoly[j - 1] ^ self._alpha(
                        self._log(genpoly[j]) + root)
                else:
                    genpoly[j] = genpoly[j - 1]
            genpoly[0] = self._alpha(self._log(genpoly[0]) + root)
        self.genpoly = [self.index_of[g] for g in genpoly]

    def _log(self, x):
        return self.index_of[x]

    def _alpha(self, exp):
        return self.alpha_to[exp % self.nn]

    def encode(self, data):
        """系统码编码：输入 rs_n 字节，返回 roots 字节奇偶校验。"""
        if len(data) != self.rs_n:
            raise ValueError("RS data length %d != rs_n %d" % (len(data), self.rs_n))
        par = [0] * self.nroots
        nn = self.nn
        for i in range(len(data)):
            fb = self.index_of[((data[i] ^ par[0]) & nn)]
            if fb != nn:
                for j in range(1, self.nroots):
                    par[j] ^= self._alpha(
                        fb + self.genpoly[self.nroots - j])
            par = par[1:]
            if fb != nn:
                par.append(self._alpha(fb + self.genpoly[0]))
            else:
                par.append(0)
        return bytes(par)


def _interleaved_byte(data, inp_size, i, rs_n, rounds):
    offset = (i // rs_n) + (i % rs_n) * rounds * FEC_BLOCKSIZE
    if offset >= inp_size:
        return 0
    return data[offset]


def encode_image(inp, roots):
    """对整卷输入编码，返回含 footer 的完整 FEC blob（对齐 image_ecc_save）。"""
    inp_size = len(inp)
    if inp_size % FEC_BLOCKSIZE != 0:
        raise ValueError("input size %d not multiple of %d" %
                         (inp_size, FEC_BLOCKSIZE))
    rs = RSCodec(roots)
    rs_n = rs.rs_n
    blocks = div_round_up(inp_size, FEC_BLOCKSIZE)
    rounds = div_round_up(blocks, rs_n)

    fec_size = rounds * roots * FEC_BLOCKSIZE
    fec = bytearray(fec_size)
    pos = 0
    total_words = rounds * FEC_BLOCKSIZE
    for w in range(total_words):
        base = w * rs_n
        word = bytes(
            _interleaved_byte(inp, inp_size, base + j, rs_n, rounds)
            for j in range(rs_n))
        parity = rs.encode(word)
        fec[pos:pos + roots] = parity
        pos += roots

    digest = hashlib.sha256(bytes(fec)).digest()
    header = struct.pack(
        FEC_HEADER_FORMAT,
        FEC_MAGIC,          # magic
        FEC_VERSION,        # version
        FEC_HEADER_SIZE,    # size
        roots,               # roots
        fec_size,           # fec_size
        inp_size,           # inp_size
        digest,             # hash
    )
    footer = bytearray(FEC_BLOCKSIZE)
    footer[0:FEC_HEADER_SIZE] = header                       # 头部副本
    footer[FEC_BLOCKSIZE - FEC_HEADER_SIZE:] = header        # 末尾回读副本
    return bytes(fec) + bytes(footer)


def _gfmul(rs, a, b):
    if a == 0 or b == 0:
        return 0
    return rs.alpha_to[(rs.index_of[a] + rs.index_of[b]) % rs.nn]


def _syndrome(rs, word):
    """合法 RS 码字在生成多项式根 alpha^(fcr+prim*i) 处求值应为 0。"""
    out = []
    for i in range(rs.nroots):
        root = rs.alpha_to[(rs.fcr + rs.prim * i) % rs.nn]
        val = 0
        for k in range(rs.nn):
            val = _gfmul(rs, val, root) ^ word[k]
        out.append(val)
    return out


def _selftest():
    """本地数学自洽自检（不依赖真机/外部 fec）：
    - GF(256) 本原双射；
    - 各 roots 随机编码码字 syndrome 全 0（编码为合法 RS 系统码）；
    - 注入单符号错码 syndrome 非零（可检出）；
    - 整卷编码 footer magic/roots/fec_size/inp_size/hash 回读自洽、体积公式对齐。
    注：此处只验证编码侧代数自洽；纠错解码由设备内核 dm-verity-fec 完成，
    解码兼容性仍须真机回环确认。
    """
    import random
    rnd = random.Random(20261203)

    # GF 双射
    for roots in (2,):
        rs = RSCodec(roots)
        assert len(set(rs.alpha_to[:rs.nn])) == rs.nn, "alpha_to 非双射"

    # syndrome 全 0 + 错码可检出
    for roots in (1, 2, 3, 4, 6, 8):
        rs = RSCodec(roots)
        for _ in range(120):
            data = bytes(rnd.randrange(256) for _ in range(rs.rs_n))
            word = bytes(data) + rs.encode(data)
            assert len(word) == rs.nn
            if any(s != 0 for s in _syndrome(rs, word)):
                raise AssertionError("roots=%d 编码码字 syndrome 非零" % roots)
        # 注入错码应被检出
        data = bytes(rnd.randrange(256) for _ in range(rs.rs_n))
        word = bytearray(bytes(data) + rs.encode(data))
        word[100] ^= 0xFF
        if all(s == 0 for s in _syndrome(rs, bytes(word))):
            raise AssertionError("roots=%d 注入错码未检出" % roots)

    # 整卷 footer 回读 + 体积公式
    for roots in (2,):
        rs = RSCodec(roots)
        inp = bytes(rnd.randrange(256) for _ in range(4 * FEC_BLOCKSIZE))
        blob = encode_image(inp, roots)
        expect = fec_ecc_get_size(len(inp), roots)
        assert len(blob) == expect, (len(blob), expect)
        fec_part = blob[:-FEC_BLOCKSIZE]
        footer = blob[-FEC_BLOCKSIZE:]
        hdr = footer[:FEC_HEADER_SIZE]
        magic, version, size, hroots, fec_size, inp_size, digest = struct.unpack(
            FEC_HEADER_FORMAT, hdr)
        assert magic == FEC_MAGIC
        assert version == FEC_VERSION
        assert size == FEC_HEADER_SIZE
        assert hroots == roots
        assert inp_size == len(inp)
        assert fec_size == len(fec_part)
        assert digest == hashlib.sha256(fec_part).digest()
        # 末尾副本一致
        assert footer[FEC_BLOCKSIZE - FEC_HEADER_SIZE:] == hdr

    print("fec_compat selftest OK: GF 双射 / syndrome 全 0 / 错码可检出 / footer 回读自洽")
    return 0


def cmd_print_size(args):
    size = fec_ecc_get_size(args.print_fec_size, args.roots)
    print("%d" % size)
    return 0


def cmd_encode(args):
    with open(args.input, "rb") as f:
        inp = f.read()
    blob = encode_image(inp, args.roots)
    with open(args.output, "wb") as f:
        f.write(blob)
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description="AVB FEC compatible encoder")
    ap.add_argument("--roots", "-r", type=int, default=FEC_DEFAULT_ROOTS)
    ap.add_argument("--encode", "-e", action="store_true")
    ap.add_argument("--print-fec-size", "-s", type=int, default=None,
                    dest="print_fec_size")
    ap.add_argument("--selftest", action="store_true",
                    help="run local math self-check and exit")
    ap.add_argument("input", nargs="?")
    ap.add_argument("output", nargs="?")
    args = ap.parse_args(argv)

    if not (0 < args.roots < FEC_RSM):
        print("invalid roots", file=sys.stderr)
        return 1

    if args.selftest:
        return _selftest()
    if args.print_fec_size is not None:
        return cmd_print_size(args)
    if args.input and args.output:
        return cmd_encode(args)
    ap.print_help()
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))