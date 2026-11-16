#!/usr/bin/env python3
"""把 Mac 版游戏的 Mach-O 改写成 iOS 上可加载的形态（只改元数据，不动机器码）。

输入：build/app/ 下由 tools/ios_stage.py 暂存的 scimitar 与两个 dylib。
输出：build/game/ 下的 scimitar.dylib（MH_DYLIB）+ 两个原样 dylib。

改写内容：
1. scimitar：MH_EXECUTE -> MH_DYLIB，清空 __PAGEZERO，去掉原 ad-hoc 签名
2. LC_BUILD_VERSION：platform iOS / minos 17.0 / sdk 27.0
3. 框架路径去掉 /Versions/<x>/（iOS 的框架目录是平铺的）
4. AppKit（iOS 不存在）指向 @rpath/MacCompat.framework/MacCompat
5. 引擎自己库的 @executable_path 引用改成 @rpath
6. 追加 LC_RPATH @loader_path、@executable_path/Frameworks
"""
import json
import os
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import macho

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "build" / "app"
OUT = ROOT / "build" / "game"
COMPAT = "@rpath/MacCompat.framework/MacCompat"
# iOS 上没有、或缺少符号的框架，改指向我们的转发框架（转发 MacCompat + 真正的 iOS 框架）
ROUTED = {
    "AppKit": COMPAT,
    "CoreGraphics": "@rpath/CompatCoreGraphics.framework/CompatCoreGraphics",
    "SystemConfiguration": "@rpath/CompatSystemConfiguration.framework/CompatSystemConfiguration",
}

# Mac Catalyst 本机试运行：系统自带真 AppKit，让游戏直接绑它而不是我们的 shim。
# 打开后 AppKit 依赖指向系统框架，缺少的符号由 dyld 一次性报出来（RTLD_NOW）。
SYSTEM_APPKIT = os.environ.get("AC_SYSTEM_APPKIT") == "1"
if SYSTEM_APPKIT:
    ROUTED["AppKit"] = "/System/Library/Frameworks/AppKit.framework/AppKit"
    # CoreGraphics / SystemConfiguration 在 Catalyst 上也缺那十几个符号，
    # 但仍要一份薄层；ACGap 只补符号、不定义 AppKit 类，避免双份类。
    ROUTED["CoreGraphics"] = "@rpath/ACGap.framework/ACGap"
    # 不能两个框架都指向同一个 dylib：dyld 会报 "duplicate linked dylib"。
    # SystemConfiguration 的符号在 Catalyst 上齐全，直接绑系统实现。
    ROUTED["SystemConfiguration"] = "/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration"
IOS_MINOS = "17.0"
IOS_SDK = "27.0"


def pack_version(text):
    parts = [int(x) for x in text.split(".")][:3]
    while len(parts) < 3:
        parts.append(0)
    return (parts[0] << 16) | (parts[1] << 8) | parts[2]


def normalize_framework(path):
    if "/Versions/" in path:
        root = path.split("/Versions/")[0]
        leaf = path.rsplit("/", 1)[-1]
        return f"{root}/{leaf}"
    return path


def retarget(data: bytes, name: str, convert: bool) -> tuple[bytes, dict]:
    buf = bytearray(data)
    if macho.filetype(buf) == macho.MH_DYLIB and convert:
        raise macho.MachOError(f"{name} 已经是 dylib，无需转换")
    if convert:
        struct.pack_into("<I", buf, 12, macho.MH_DYLIB)   # MH_EXECUTE -> MH_DYLIB

    updated = []
    added_rpaths = []
    changed = []
    entry = None
    had_signature = False
    pagezero_zeroed = False

    for kind, _offset, command in macho.commands(buf):
        if kind == macho.LC_CODE_SIGNATURE:
            had_signature = True
            continue                                    # 改动已使旧签名失效
        if kind == macho.LC_MAIN:
            entry = struct.unpack_from("<Q", command, 8)[0]
        if kind == macho.LC_BUILD_VERSION:
            struct.pack_into("<III", command, 8, 2, pack_version(IOS_MINOS), pack_version(IOS_SDK))
        elif kind == macho.LC_SEGMENT_64:
            segname = bytes(command[8:24]).split(b"\0")[0].decode()
            if segname == "__PAGEZERO" and convert:
                struct.pack_into("<Q", command, 32, 0)   # vmsize = 0，dylib 不应有页零区
                pagezero_zeroed = True
        elif kind in macho.DYLIB_COMMANDS:
            old = macho.install_name(kind, command)
            if old.startswith("@executable_path/"):
                new = "@rpath/" + old.rsplit("/", 1)[-1]
            elif old == "/usr/lib/swift/libswiftCore.dylib":
                # 游戏用了 macOS 专有的带 variant 参数的系统版本检查符号，iOS 运行时没有
                new = "@rpath/libswiftCoreCompat.dylib"
            elif old.startswith("/usr/lib/"):
                new = old
            else:
                new = normalize_framework(old)
                leaf = new.rsplit("/", 1)[-1].removesuffix(".framework")
                framework = leaf.split("/")[0]
                if new.endswith("/AppKit.framework/AppKit"):
                    new = ROUTED["AppKit"]
                elif framework in ROUTED:
                    new = ROUTED[framework]
            if new != old:
                command = macho.rewrite_install_name(kind, command, new)
                changed.append([old, new])
        updated.append(command)

    if convert and not pagezero_zeroed:
        raise macho.MachOError(f"{name} 没有 __PAGEZERO，按 dylib 处理会破坏布局")

    existing = {macho.command_string(k, c) for k, _, c in macho.commands(buf) if k == macho.LC_RPATH}
    needs_rpath = any(new.startswith("@rpath/") for _, new in changed)
    for rpath in ("@loader_path", "@executable_path/Frameworks"):
        if needs_rpath and rpath not in existing:
            updated.append(macho.string_command(macho.LC_RPATH, struct.pack("<I", 12), rpath))
            added_rpaths.append(rpath)

    if convert:
        # EXECUTE 没有 LC_ID_DYLIB，按 dylib 使用时需要它（dyld_info 也要求）
        has_id = any(k == macho.LC_ID_DYLIB for k, _, _ in macho.commands(buf))
        if not has_id:
            updated.append(macho.string_command(macho.LC_ID_DYLIB,
                                                struct.pack("<IIII", 24, 0, 0x10000, 0x10000),
                                                "@rpath/" + name.removesuffix(".dylib") + ".dylib"))

    try:
        macho.replace_commands(buf, updated)
    except macho.MachOError:
        # 预留空间不够时放弃新增 rpath（该库自身的依赖全是绝对路径，不需要它）
        if not added_rpaths:
            raise
        updated = [c for c in updated if not (struct.unpack_from("<I", c, 0)[0] == macho.LC_RPATH
                                             and macho.command_string(macho.LC_RPATH, c) in added_rpaths)]
        added_rpaths = []
        macho.replace_commands(buf, updated)

    info = {
        "name": name,
        "filetype": "dylib" if convert or macho.filetype(data) == macho.MH_DYLIB else "execute",
        "entryoff": entry,
        "removed_signature": had_signature,
        "pagezero_zeroed": pagezero_zeroed,
        "rpath_added": added_rpaths,
        "changed_dependencies": changed,
    }
    return bytes(buf), info


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    reports = []
    targets = [
        ("scimitar", "scimitar.dylib", True),
        ("libaegir_f.dylib", "libaegir_f.dylib", False),
        ("libmemorywrapper_f.dylib", "libmemorywrapper_f.dylib", False),
    ]
    for src_name, dst_name, convert in targets:
        source = SRC / src_name
        if not source.is_file():
            print(f"缺少输入: {source}", file=sys.stderr)
            return 1
        data, info = retarget(source.read_bytes(), src_name, convert)
        target = OUT / dst_name
        target.write_bytes(data)
        target.chmod(0o755)
        reports.append(info)
        print(f"{src_name} -> {dst_name} [{info['filetype']}] 依赖改动 {len(info['changed_dependencies'])} 处")
        for old, new in info["changed_dependencies"]:
            print(f"    {old} -> {new}")
    (OUT / "retarget.json").write_text(json.dumps(reports, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
