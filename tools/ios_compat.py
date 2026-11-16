#!/usr/bin/env python3
"""生成 iOS 侧的 MacCompat.framework：手写 AppKit 子集 + 自动兜底 stub。"""
import json
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
COMPAT_SRC = ROOT / "app" / "Compat"
VENDOR = ROOT / "build" / "game"
MISSING = ROOT / "build" / "reports" / "ios-missing-symbols.json"

# 已经由 app/Compat 手写实现，不再生成
IMPLEMENTED = {
    "_NSApp", "_NSApplicationMain", "_NSBeep", "_NSDeviceSize", "_NSPasteboardTypeString",
    "_NSRectFill", "_NSWindowDidBecomeMainNotification", "_NSWindowDidResignMainNotification",
    "_CGWindowListCopyWindowInfo", "_CGDisplayRegisterReconfigurationCallback",
    "_CGDisplayRemoveReconfigurationCallback", "_CGDisplayCopyAllDisplayModes",
    "_CGDisplayCopyDisplayMode", "_CGDisplayModeGetWidth", "_CGDisplayModeGetHeight",
    "_CGDisplayModeGetRefreshRate", "_CGDisplayScreenSize",
    "_CGEventSourceCreate", "_CGEventGetDoubleValueField",
    "_CGEventSourceSetLocalEventsSuppressionInterval",
    "_CGAssociateMouseAndMouseCursorPosition", "_CGWarpMouseCursorPosition",
    "_kCGWindowName", "_kCGWindowOwnerName", "_kCGDisplayShowDuplicateLowResolutionModes",
}
# 运行期由 dyld 提供，链接器看不到
SKIP = {"_stub_binder"}
# 需要以 CFStringRef 常量提供的
CONSTANTS = {"_kCGWindowName", "_kCGWindowOwnerName", "_kCGDisplayShowDuplicateLowResolutionModes"}

# 报告里只有 C 符号名，没有返回值类型。这里按名称族做保守推断：
# 命中整数族 → uintptr_t，其余 → 指针（返回 0）。不要把 stub 定义成 void：
# 调用方若是按指针/整数取值，void 返回会让它读到寄存器里的残留值（UB）。
INTEGER_HINTS = (
    "GetCount", "GetNumberOf", "GetIntegerValue", "GetIntValue", "GetBool",
    "GetBoolean", "GetVersion", "GetStatus", "GetPID", "GetLastError",
    "IsAvailable", "IsSupported", "IsEnabled",
)


def return_kind(symbol):
    """推断缺失符号的返回值类别。推断不了就按指针处理（见上方注释）。"""
    name = symbol.lstrip("_")
    if any(hint in name for hint in INTEGER_HINTS):
        return "integer"
    return "pointer"



def sdk_path():
    return subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], check=True,
                          capture_output=True, text=True).stdout.strip()


def generate(missing):
    lines = ['#import <Foundation/Foundation.h>',
             '#import <CoreFoundation/CoreFoundation.h>',
             '#import "ACCompat.h"',
             '#include <stdint.h>',
             '// 缺失符号的兜底定义。返回值按符号名保守分类（指针 / 整数），',
             '// 无法判定的一律按指针返回 0 —— 绝不生成 void(void) 让调用方读残留寄存器。', '']
    for symbol in sorted(missing):
        if symbol in IMPLEMENTED or symbol in SKIP or symbol.startswith("_OBJC_"):
            continue
        label = json.dumps(symbol)
        cname = "ac_stub_" + symbol.lstrip("_").replace("$", "_")
        if symbol in CONSTANTS:
            lines += [f'CFStringRef {cname} __asm__({label});']
        elif return_kind(symbol) == "integer":
            lines += [f'/* {symbol}: 按整数返回值生成 */',
                      f'uintptr_t {cname}(void) __asm__({label});',
                      f'uintptr_t {cname}(void) {{ ACLog(@"STUB %s", {label}); return 0; }}']
        else:
            lines += [f'/* {symbol}: 返回值类型无法从符号名判定，按指针返回 0 */',
                      f'void *{cname}(void) __asm__({label});',
                      f'void *{cname}(void) {{ ACLog(@"STUB %s", {label}); return 0; }}']
    lines += ['', '__attribute__((constructor)) static void ACInitConstants(void) {']
    for symbol in sorted(missing):
        if symbol in CONSTANTS and symbol not in IMPLEMENTED:
            cname = "ac_stub_" + symbol.lstrip("_").replace("$", "_")
            lines.append(f'    {cname} = (CFStringRef)CFBridgingRetain(@"{symbol}");')
    lines += ['}', '']
    target = ROOT / "build" / "generated" / "ACStubs.m"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text("\n".join(lines))
    return target


def build_routing(sdk):
    """游戏二进制里那些“iOS 框架存在但缺少数个符号”的依赖，改指向转发框架：
    转发框架同时导出 MacCompat（补缺失符号）和真正的 iOS 框架。"""
    source = ROOT / "build" / "generated" / "RouteEmpty.c"
    source.parent.mkdir(parents=True, exist_ok=True)
    source.write_text("/* 只做转发，不写代码。 */\n")
    for name in ("CoreGraphics", "SystemConfiguration"):
        target = VENDOR / f"Compat{name}.framework"
        if target.exists():
            shutil.rmtree(target)
        target.mkdir(parents=True)
        info = {"CFBundleIdentifier": f"dev.acshadows.compat.{name.lower()}", "CFBundleExecutable": f"Compat{name}",
                "CFBundleName": f"Compat{name}", "CFBundlePackageType": "FMWK", "CFBundleVersion": "1",
                "CFBundleShortVersionString": "0.1", "MinimumOSVersion": "17.0",
                "CFBundleSupportedPlatforms": ["iPhoneOS"]}
        (target / "Info.plist").write_bytes(plistlib.dumps(info))
        args = ["xcrun", "clang", "-target", "arm64-apple-ios17.0", "-isysroot", sdk,
                "-dynamiclib", "-F", str(VENDOR), str(source),
                "-Wl,-reexport_framework,MacCompat",
                "-framework", name, "-Wl,-reexport_framework," + name,
                "-Wl,-install_name,@rpath/Compat{0}.framework/Compat{0}".format(name),
                "-Wl,-undefined,error", "-o", str(target / f"Compat{name}")]
        result = subprocess.run(args, capture_output=True, text=True)
        if result.returncode != 0:
            print(result.stderr[-3000:], file=sys.stderr)
            return False
        print(f"Compat{name}.framework 已生成")
    return True


def build_gap(sdk):
    """Catalyst 专用薄层：只补 CoreGraphics/SystemConfiguration 缺的符号，
    不定义任何 AppKit 类，因此不会和系统 AppKit 形成"双份类"。"""
    target = VENDOR / "ACGap.framework"
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True)
    info = {"CFBundleIdentifier": "dev.acshadows.compat.gap", "CFBundleExecutable": "ACGap",
            "CFBundleName": "ACGap", "CFBundlePackageType": "FMWK", "CFBundleVersion": "1",
            "CFBundleShortVersionString": "0.1", "MinimumOSVersion": "17.0",
            "CFBundleSupportedPlatforms": ["iPhoneOS"]}
    (target / "Info.plist").write_bytes(plistlib.dumps(info))
    args = ["xcrun", "clang", "-target", "arm64-apple-ios17.0", "-isysroot", sdk,
            "-fobjc-arc", "-O2", "-dynamiclib", "-I", str(COMPAT_SRC), "-DAC_GAP_BUILD=1",
            str(COMPAT_SRC / "ACGapCG.m"),
            "-framework", "UIKit", "-framework", "Foundation", "-framework", "CoreGraphics",
            "-Wl,-reexport_framework,CoreGraphics",
            "-Wl,-reexport_framework,SystemConfiguration",
            "-Wl,-install_name,@rpath/ACGap.framework/ACGap",
            "-Wl,-undefined,error", "-o", str(target / "ACGap")]
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode != 0:
        print(result.stderr[-4000:], file=sys.stderr)
        return False
    print("ACGap.framework 已生成（Catalyst 薄层）")
    return True


def build_swift_compat(sdk):
    """macOS 的 Swift 运行时多一个带 variant 参数的版本检查符号，iOS 没有。
    做一个转发库：导出该符号（内部转调 iOS 自己的版本检查），同时转发真的 libswiftCore。"""
    source = ROOT / "build" / "generated" / "SwiftCoreCompat.c"
    source.parent.mkdir(parents=True, exist_ok=True)
    source.write_text(
        "#include <stdbool.h>\n"
        "/* iOS 自带的 \u201c无 variant\u201d 版本检查 */\n"
        "extern bool ac_ios_version_at_least(long, long, long) "
        "__asm__(\"_$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF\");\n"
        "/* macOS 专有的 \u201cOS 版本或 variant 版本\u201d 检查：iOS 无 variant，直接比 OS 版本 */\n"
        "bool ac_version_at_least_or_variant(long major, long minor, long patch, long vm, long vn, long vp) "
        "__asm__(\"_$ss042_stdlib_isOSVersionAtLeastOrVariantVersiondE0yBi1_Bw_BwBwBwBwBwtF\");\n"
        "bool ac_version_at_least_or_variant(long major, long minor, long patch, long vm, long vn, long vp) {\n"
        "    (void)vm; (void)vn; (void)vp;\n"
        "    return ac_ios_version_at_least(major, minor, patch);\n"
        "}\n"
    )
    target = VENDOR / "libswiftCoreCompat.dylib"
    args = ["xcrun", "clang", "-target", "arm64-apple-ios17.0", "-isysroot", sdk,
            "-dynamiclib", "-O2", str(source),
            "-Wl,-reexport_library,{}/usr/lib/swift/libswiftCore.tbd".format(sdk),
            "-Wl,-install_name,@rpath/libswiftCoreCompat.dylib",
            "-Wl,-undefined,error", "-o", str(target)]
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode != 0:
        print(result.stderr[-3000:], file=sys.stderr)
        return False
    print("libswiftCoreCompat.dylib 已生成")
    return True


def framework_info(path):
    info = {"CFBundleIdentifier": "dev.acshadows.compat", "CFBundleExecutable": "MacCompat",
            "CFBundleName": "MacCompat", "CFBundlePackageType": "FMWK", "CFBundleVersion": "1",
            "CFBundleShortVersionString": "0.1", "MinimumOSVersion": "17.0",
            "CFBundleSupportedPlatforms": ["iPhoneOS"]}
    (path / "Info.plist").write_bytes(plistlib.dumps(info))


def build(stubs):
    sdk = sdk_path()
    target = VENDOR / "MacCompat.framework"
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True)
    framework_info(target)
    # 同时收 .mm：分配审计用 C++ 直接调 ::operator new/delete，需要 C++ 编译器自动链 libc++。
    sources = [stubs] + sorted(list(COMPAT_SRC.glob("*.m")) + list(COMPAT_SRC.glob("*.mm")))
    args = ["xcrun", "clang", "-target", "arm64-apple-ios17.0", "-isysroot", sdk,
            "-fobjc-arc", "-O2", "-dynamiclib", "-I", str(COMPAT_SRC)]
    args += [str(s) for s in sources]
    for framework in ("UIKit", "QuartzCore", "Foundation", "CoreGraphics", "GameController", "CoreFoundation"):
        args += ["-framework", framework]
    # ACAllocAudit.mm 直接引用 libc++ 的 operator new/delete 符号（_Znwm/_ZdlPv…），
    # 这里只链 libc++abi，不链完整的 libc++。
    # 原因：dyld 的 __interpose 需要 (a) replacee 地址在 MacCompat 装载时就已解析，
    # (b) 目标镜像在 MacCompat 之后装载。operator new/delete 的定义在 libc++abi.dylib，
    # 而 std::string 的 __grow_by_and_replace 在 libc++.1.dylib。链 libc++abi 让前者
    # 先于 MacCompat 就位（依赖先加载），后者则跟着 scimitar 一起晚加载 —— 两个条件同时满足。
    args += ["-lc++abi",
             "-Wl,-install_name,@rpath/MacCompat.framework/MacCompat",
             "-Wl,-undefined,error", "-o", str(target / "MacCompat")]
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode != 0:
        print(result.stderr[-6000:], file=sys.stderr)
        return False
    print(f"MacCompat.framework 已生成: {target}")
    return True


def main():
    if not MISSING.is_file():
        print("先运行 tools/ios_probe_symbols.py", file=sys.stderr)
        return 1
    missing = json.loads(MISSING.read_text())["missing"]
    stubs = generate(missing)
    print(f"生成兜底 stub: {stubs}")
    return 0 if (build(stubs) and build_routing(sdk_path()) and build_gap(sdk_path())
                 and build_swift_compat(sdk_path())) else 1


if __name__ == "__main__":
    raise SystemExit(main())
