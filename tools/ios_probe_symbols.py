#!/usr/bin/env python3
"""用 iOS SDK 的链接器当“符号存在性”判定器。

做法：为游戏二进制的每个导入符号生成一个强引用，链接成一个空的 iOS dylib。
链接器报 undefined 的，就是在 iOS 上不存在的符号——这份清单直接喂给 MacCompat 生成 stub。

比逐个解析 .tbd 可靠：libSystem 的重导出库只有共享缓存里的符号，SDK 里没有 tbd。
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPORT = ROOT / "build" / "reports" / "ios-missing-symbols.json"
GAME_DIR = ROOT / "build" / "game"

# iOS 一定自带 Swift 运行时，但 C 链接器不会自动找 libswift*，跳过以免误判
SKIP_PREFIXES = ("$", "__swift", "_swift", "__Z", "___Z", "_$s")


def sdk_path():
    return Path(subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], check=True,
                               capture_output=True, text=True).stdout.strip())


def imports_of(path):
    text = subprocess.run(["xcrun", "dyld_info", "-imports", str(path)], check=True,
                          capture_output=True, text=True).stdout
    found = {}
    pattern = re.compile(r"(_[A-Za-z0-9_$.]+)\s+(?:\[weak-import\]\s+)?\(from ([^)]+)\)")
    for line in text.splitlines():
        match = pattern.search(line)
        if match:
            found.setdefault(match.group(2), set()).add(match.group(1))
    return found


def link_probe(symbols, frameworks, sdk):
    source = ["#include <stdio.h>"]
    for index, symbol in enumerate(symbols):
        source.append(f'extern char ac_sym_{index} __asm__("{symbol}");')
    source.append("void *ac_symbol_table[] = {")
    source.append(", ".join(f"&ac_sym_{i}" for i in range(len(symbols))))
    source.append("};")
    probe = ROOT / "build" / "probe" / "symbols.c"
    probe.parent.mkdir(parents=True, exist_ok=True)
    probe.write_text("\n".join(source) + "\n")
    output = probe.parent / "symbols.dylib"
    args = ["xcrun", "clang", "-target", "arm64-apple-ios17.0", "-isysroot", str(sdk),
            "-dynamiclib", "-Wl,-undefined,error", "-o", str(output), str(probe),
            "-liconv", "-lc++", "-lc++abi"]
    memory = GAME_DIR / "libmemorywrapper_f.dylib"
    if memory.is_file():
        args.append(str(memory))
    for framework in sorted(frameworks):
        args += ["-framework", framework]
    result = subprocess.run(args, capture_output=True, text=True)
    missing = set()
    for line in result.stderr.splitlines():
        match = re.match(r'\s+"(_[^"]+)"', line)
        if match:
            missing.add(match.group(1))
    if result.returncode != 0 and not missing:
        print(result.stderr[-2000:], file=sys.stderr)
        raise SystemExit("链接探针失败，无法判定缺失符号")
    return missing


def main():
    sdk = sdk_path()
    binaries = ["scimitar.dylib", "libaegir_f.dylib", "libmemorywrapper_f.dylib"]
    per_binary = {}
    all_symbols, all_libraries = set(), set()
    for name in binaries:
        path = GAME_DIR / name
        if not path.is_file():
            continue
        found = imports_of(path)
        symbols = {s for lib in found.values() for s in lib}
        filtered = sorted(s for s in symbols if not s.startswith(SKIP_PREFIXES))
        per_binary[name] = {"symbols": filtered, "libraries": sorted(found)}
        all_symbols.update(filtered)
        all_libraries.update(found)

    frameworks = {lib for lib in all_libraries if (sdk / "System/Library/Frameworks" / f"{lib}.framework").is_dir()}
    print(f"探针：{len(all_symbols)} 个符号，框架 {sorted(frameworks)}", file=sys.stderr)
    missing = link_probe(sorted(all_symbols), frameworks, sdk)
    print(f"iOS 上确实缺失 {len(missing)} 个符号")

    report = {"sdk": str(sdk), "frameworks": sorted(frameworks), "missing": sorted(missing),
              "per_binary": per_binary}
    REPORT.parent.mkdir(parents=True, exist_ok=True)
    REPORT.write_text(json.dumps(report, indent=2, ensure_ascii=False))

    stub_globals = sorted(s for s in missing if not s.startswith("_OBJC_"))
    stub_classes = sorted(s.split("$_")[1] for s in missing
                          if s.startswith("_OBJC_CLASS_$_"))
    print(f"  函数/数据 {len(stub_globals)}，ObjC 类 {len(stub_classes)}")
    for name in stub_classes:
        print(f"    类 {name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
