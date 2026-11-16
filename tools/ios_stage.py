#!/usr/bin/env python3
"""把 AC Shadows 的 macOS 可执行文件 / dylib 暂存为 iOS app 骨架（P1 第一步）。

只做三件事：
1. 复制 scimitar + 两个 dylib 到 build/app/
2. 把主二进制的 LC_BUILD_VERSION 平台 macOS(1) 改成 iOS(2)，minos 15.0 -> 17.0
3. 写 iOS 用的 Info.plist

不做资源传输、不做 Compat 兼容层、不改签名（签名在 install 阶段做）。
"""
import json
import plistlib
import shutil
import struct
import sys
from pathlib import Path

GAME = Path("/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app")
ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build" / "app"

LC_BUILD_VERSION = 0x32
PLATFORM_IOS = 2


def patch_build_version(data: bytes, minos: str = "17.0", sdk: str = "17.0") -> bytes:
    """把 LC_BUILD_VERSION 的 platform 改成 iOS，并设置 minos/sdk（0xMMmmss 编码）。"""
    buf = bytearray(data)
    off = 32                      # 64 位 mach header 之后
    ncmds = struct.unpack_from("<I", buf, 16)[0]
    sizeofcmds = struct.unpack_from("<I", buf, 20)[0]
    end = off + sizeofcmds
    for _ in range(ncmds):
        if off + 8 > end:
            break
        cmd, cmdsize = struct.unpack_from("<II", buf, off)
        if cmd == LC_BUILD_VERSION:
            platform, _minos, _sdk = struct.unpack_from("<III", buf, off + 8)
            if platform == 1:
                struct.pack_into("<I", buf, off + 8, PLATFORM_IOS)
                struct.pack_into("<I", buf, off + 12, pack_version(minos))
                struct.pack_into("<I", buf, off + 16, pack_version(sdk))
                return bytes(buf)
        if cmdsize == 0 or cmdsize % 4:
            break
        off += cmdsize
    return bytes(buf)


def pack_version(text: str) -> int:
    parts = list(map(int, text.split(".")))[:3]
    while len(parts) < 3:
        parts.append(0)
    major, minor, patch = parts
    return (major << 16) | (minor << 8) | patch


def main() -> int:
    if not GAME.is_dir():
        print(f"找不到游戏: {GAME}", file=sys.stderr)
        return 1
    src = GAME / "Contents/MacOS"
    BUILD.mkdir(parents=True, exist_ok=True)

    exe = src / "scimitar"
    data = exe.read_bytes()
    patched = patch_build_version(data)
    (BUILD / "scimitar").write_bytes(patched)
    (BUILD / "scimitar").chmod(0o755)
    print(f"scimitar: {len(data)} -> {len(patched)} 字节，平台已改为 iOS")

    for name in ("libaegir_f.dylib", "libmemorywrapper_f.dylib"):
        shutil.copy2(src / name, BUILD / name)
        print(f"复制 {name}")

    info = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "scimitar",
        "CFBundleIdentifier": "dev.acshadows.ios",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "AC Shadows",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0.35",
        "CFBundleVersion": "84.86",
        "MinimumOSVersion": "17.0",
        "UIDeviceFamily": [2],
        "UISupportedInterfaceOrientations~ipad": [
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ],
        "UIRequiresFullScreen": True,
        "UIStatusBarHidden": True,
        "GCSupportedGameControllers": [{"ProfileName": "ExtendedGamepad"}],
        "LSSupportsGameMode": True,
        "CADisableMinimumFrameDurationOnPhone": True,
    }
    (BUILD / "Info.plist").write_bytes(plistlib.dumps(info))
    print("写入 Info.plist")

    manifest = json.loads((ROOT / "data/acshadows.json").read_text())
    print("manifest:", manifest["game"], manifest["version"])
    print(f"输出: {BUILD}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
