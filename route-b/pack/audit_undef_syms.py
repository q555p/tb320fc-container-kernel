#!/usr/bin/env python3
"""全量 ko 未定义符号悬空核查（离线静态）。

对 release/ko 下每个 ko：
  需求 = .symtab 中 SHN_UNDEF 的非空符号名（nm -u 口径）
  供给 = vmlinux System.map 符号  ∪  全套 ko 定义的全局符号
  悬空 = 需求 - 供给

输出每 ko 悬空符号；并汇总按前缀族（isp/icp/jpeg/cam/video/...）。
仅静态判断符号名是否存在，不校验 CRC/vermagic（那走 L1_CRC 流程）。
"""
import os, re, sys, glob
from elftools.elf.elffile import ELFFile
from elftools.elf.sections import SymbolTableSection

# release 目录优先级: argv[1] > $RELEASE_DIR > 本地 r16 复算默认路径
_DEFAULT = os.path.normpath(os.path.join(os.path.dirname(__file__), "..", "..", "..",
                   "artifact", "route-b-r16", "out-b", "release"))
REL = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("RELEASE_DIR", _DEFAULT)
KO_DIR = os.path.join(REL, "ko")
SYSMAP = os.path.join(REL, "System.map")
SYMVERS = os.path.join(REL, "Module.symvers")

def load_sysmap():
    names = set()
    with open(SYSMAP) as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 3:
                names.add(parts[2])
    return names

def load_symvers():
    """整套编译导出白名单：符号名集合（权威，含 vmlinux 与各 ko 导出）。"""
    names = set()
    if not os.path.exists(SYMVERS):
        return names
    with open(SYMVERS) as f:
        for line in f:
            parts = line.split("\t")
            if len(parts) >= 2 and parts[1]:
                names.add(parts[1])
    return names

def ko_symbols(path):
    """返回 (undef_set, exported_set, defined_global_set)。"""
    undef, exported, defined = set(), set(), set()
    with open(path, "rb") as f:
        e = ELFFile(f)
        for sec in e.iter_sections():
            if sec.name == "__ksymtab_strings":
                for n in sec.data().split(b"\x00"):
                    if n:
                        exported.add(n.decode("utf-8", "replace"))
            if not isinstance(sec, SymbolTableSection):
                continue
            for s in sec.iter_symbols():
                n = s.name
                if not n:
                    continue
                info = s["st_info"]
                bind = info["bind"]
                if s["st_shndx"] == "SHN_UNDEF":
                    undef.add(n)
                elif bind in ("STB_GLOBAL", "STB_WEAK"):
                    defined.add(n)
    return undef, exported, defined

def main():
    ko_files = sorted(glob.glob(os.path.join(KO_DIR, "*.ko")))
    if not ko_files:
        print(f"::warning::无 ko 可核查（{KO_DIR}），跳过悬空符号检查", file=sys.stderr)
        return 0

    sysmap = load_sysmap()
    symvers = load_symvers()
    per_ko, exported_all = {}, set()
    for p in ko_files:
        undef, exported, _defined = ko_symbols(p)
        per_ko[os.path.basename(p)] = undef
        exported_all |= exported
    # 离线可得最准供给：vmlinux System.map  ∪  全套 ko 的 EXPORT_SYMBOL(ksymtab_strings)。
    # 注：r16 回收的 Module.symvers 未并入 external ko 导出，不能当权威白名单，仅旁证。
    supply = sysmap | exported_all
    print(f"ko 总数 {len(ko_files)}；System.map {len(sysmap)}；"
          f"ko 导出 {len(exported_all)}；供给合计 {len(supply)}；"
          f"symvers 旁证 {len(symvers)}（回收不全）")

    dangling = {}
    for name, undef in per_ko.items():
        miss = sorted(u for u in undef if u not in supply)
        if miss:
            dangling[name] = miss

    if not dangling:
        print("\n[OK] 全部 ko 未定义符号均有供给（vmlinux 或其它 ko）。")
        return 0

    print(f"\n[!] {len(dangling)} 个 ko 存在悬空符号：")
    pat = re.compile(r"isp|icp|jpeg|spectra|cam|sensor|cci|video|eva|cvp|fd_", re.I)
    for name, miss in dangling.items():
        cam = [m for m in miss if pat.search(m)]
        print(f"\n{name}  悬空 {len(miss)}（相机类 {len(cam)}）")
        for m in miss[:12]:
            tag = "  [cam]" if pat.search(m) else ""
            print(f"    {m}{tag}")
        if len(miss) > 12:
            print(f"    ... 另 {len(miss)-12}")
    return 1

if __name__ == "__main__":
    sys.exit(main() or 0)
