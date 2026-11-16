#!/usr/bin/env python3
"""把 app 包内的 Frameworks 二进制改成 macCatalyst 平台标签（仅试运行用）。

Catalyst 进程只接受 platform = macCatalyst(6) 的 dylib；这里是就地改标签，
不动机器码，所以设备那份 iOS 产物完全不受影响。
"""
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))
import macho

MAC_CATALYST = 6
MINOS = 16 << 16


def binary_of(item: Path) -> Path:
    return item / item.name.removesuffix(".framework") if item.is_dir() else item


def patch(path: Path):
    data = bytearray(path.read_bytes())
    updated = []
    old_platform = None
    for kind, _offset, command in macho.commands(data):
        if kind == macho.LC_CODE_SIGNATURE:
            continue                                    # 改动已让旧签名失效
        if kind == macho.LC_BUILD_VERSION:
            old_platform = struct.unpack_from("<I", command, 8)[0]
            struct.pack_into("<II", command, 8, MAC_CATALYST, MINOS)
        updated.append(command)
    macho.replace_commands(data, updated)
    path.write_bytes(bytes(data))
    path.chmod(0o755)
    return old_platform


def main():
    app = Path(sys.argv[1])
    frameworks = app / "Contents" / "Frameworks"
    if not frameworks.is_dir():
        raise SystemExit(f"没有 Frameworks: {frameworks}")
    for item in sorted(frameworks.iterdir()):
        binary = binary_of(item)
        if not binary.is_file():
            print(f"跳过 {item.name}（没有可执行文件）")
            continue
        old = patch(binary)
        print(f"{item.name}: platform {old} -> macCatalyst")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
