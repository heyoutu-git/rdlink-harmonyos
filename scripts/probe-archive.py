#!/usr/bin/env python3
"""统计一个 ar 归档（.a）里各成员对象的目标文件格式。

为什么需要它：链接 HAP 时报
    ld.lld: error: librustdesk_core.a(libsodium_la-xxx.o): not an ELF file
但归档里有 567 个成员，靠逐文件 `od` 太慢（Windows 上 fork 代价高，几分钟跑不完）。
这里一次顺序读完，直接把"哪些成员不是 ELF"列出来 —— 关键是回答
「是整库都错」还是「只有某一组 C 依赖错」，这决定了修法完全不同。

用法：
    python scripts/probe-archive.py core/librustdesk_core.a
    python scripts/probe-archive.py core/librustdesk_core.a --nonelf-only
"""
import argparse
import collections
import os
import struct
import sys

MAGICS = {
    b"\x7fELF": "ELF",
    b"\x00asm": "Wasm",
    b"!<ar": "thin-ar",
    b"BC\xc0\xde": "LLVM-bitcode",
    b"\xde\xc0\x17\x0b": "LLVM-bitcode(rev)",
}
# COFF 的头两字节是机器码：0x014c=i386, 0x8664=x86-64, 0xaa64=ARM64
COFF_MACHINE = {
    0x014C: "COFF/i386(PE32)",
    0x8664: "COFF/x86-64(PE32+)",
    0x01C0: "COFF/ARM",
    0xAA64: "COFF/ARM64",
    0x0200: "COFF/IA64",
}


def classify(head: bytes) -> str:
    for magic, name in MAGICS.items():
        if head.startswith(magic):
            return name
    if len(head) >= 2:
        machine = struct.unpack_from("<H", head, 0)[0]
        if machine in COFF_MACHINE:
            return COFF_MACHINE[machine]
    return "unknown:" + head[:4].hex()


def _read_ar(path: str):
    """顺序扫 ar 归档，yield (raw_name, offset, size)。

    ⚠️ GNU ar 的长名机制：名字超过 15 字符的成员，名字被放进 `//` 字符串表，
    成员头的名字字段只写 `/<表内偏移>`。**不做这层解析就会把成员名读成 "/76"
    这种偏移量**（本脚本初版就是这样，白丢掉了"是哪些文件错了"这个关键信息）。
    """
    with open(path, "rb") as fh:
        if fh.read(8) != b"!<arch>\n":
            raise SystemExit(f"不是 ar 归档: {path}")
        while True:
            header = fh.read(60)
            if len(header) < 60:
                return
            name = header[:16].decode("ascii", "replace").strip()
            try:
                size = int(header[48:58].decode("ascii").strip())
            except ValueError:
                return
            data_off = fh.tell()
            yield name, data_off, size
            fh.seek(data_off + size + (size & 1))


def parse_members(path: str):
    """yield (name, offset, size)，已把 GNU 长名还原成真实文件名。"""
    # 第一遍：取出 `//` 长名表
    longnames = b""
    for name, off, size in _read_ar(path):
        if name == "//":
            with open(path, "rb") as fh:
                fh.seek(off)
                longnames = fh.read(size)
            break

    for name, off, size in _read_ar(path):
        if name in ("//", "/", "/SYM64/"):
            continue
        if name.startswith("/") and name[1:].isdigit():
            start = int(name[1:])
            end = longnames.find(b"/\n", start)
            if end < 0:
                end = longnames.find(b"\n", start)
            if end < 0:
                end = len(longnames)
            name = longnames[start:end].decode("ascii", "replace")
        yield name.rstrip("/"), off, size


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("archive")
    ap.add_argument("--nonelf-only", action="store_true",
                    help="只打印非 ELF 成员及按前缀的汇总")
    ap.add_argument("--strict", action="store_true",
                    help="只要存在非 ELF 成员就以非零退出（供其他脚本当门禁调用）")
    args = ap.parse_args()

    path = os.path.abspath(args.archive)
    total = 0
    kinds = collections.Counter()
    groups = collections.Counter()      # 非 ELF 成员的"前缀族"统计
    nonelf = []

    with open(path, "rb") as fh:
        for name, off, size in parse_members(path):
            total += 1
            fh.seek(off)
            head = fh.read(8)
            kind = classify(head)
            kinds[kind] += 1
            if kind != "ELF":
                # 归档成员名形如 "libsodium_la-aead.o" —— 取 '-'/'/' 之前的族名，
                # 这样一眼能看出是"某一组 C 依赖整组错"还是"零散几个"
                family = name.split("-")[0].rstrip("/")
                groups[family] += 1
                nonelf.append((name.rstrip("/"), kind))

    print(f"归档      : {path}")
    print(f"成员总数  : {total}")
    print("格式分布  :")
    for kind, n in kinds.most_common():
        print(f"    {n:5d}  {kind}")

    if nonelf:
        print()
        print(f"⚠️  非 ELF 成员 {len(nonelf)} 个，按前缀族汇总：")
        for fam, n in groups.most_common():
            print(f"    {n:5d}  {fam}")
        print()
        print("样例（最多 8 条）：")
        for name, kind in nonelf[:8]:
            print(f"    [{kind}] {name}")
        print()
        print("解读：若非 ELF 成员集中在同一前缀族，说明**那一组 C 依赖没按目标三元组编译**，")
        print("      修的是那个 crate 的 build.rs / cc 配置；不是整个静态库的问题。")
        if args.strict:
            return 1
    else:
        print()
        print("✅ 全部成员均为 ELF —— 链接器那关不该再报 'not an ELF file'。")

    return 0


if __name__ == "__main__":
    sys.exit(main())
