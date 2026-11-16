#!/usr/bin/env python3
"""用 iOS SDK 的 .tbd 索引判断游戏二进制里哪些导入符号在 iOS 上不存在。

输出 build/reports/ios-symbols.json：
  missing          按来源库分组的缺失符号
  stubbed_classes  需要自建同名 ObjC 类的类名
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPORT = ROOT / "build" / "reports" / "ios-symbols.json"
CACHE = ROOT / "build" / "cache" / "sdk-symbols.json"

TOKEN = re.compile(r"'([^']*)'")


def sdk_path():
    out = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], check=True,
                         capture_output=True, text=True).stdout.strip()
    return Path(out)


def parse_tbd(text):
    symbols = set()
    for block in re.findall(r"symbols:\s*\[(.*?)\]", text, re.S):
        symbols.update(TOKEN.findall(block))
    classes = set()
    for key in ("objc-classes", "objc-metaclasses"):
        for block in re.findall(key + r":\s*\[(.*?)\]", text, re.S):
            classes.update(TOKEN.findall(block))
    for name in classes:
        symbols.add("_OBJC_CLASS_$_" + name)
        symbols.add("_OBJC_METACLASS_$_" + name)
    return symbols


def build_index(sdk):
    if CACHE.exists():
        cached = json.loads(CACHE.read_text())
        if cached.get("sdk") == str(sdk):
            return set(cached["symbols"])
    symbols = set()
    roots = [sdk / "System/Library/Frameworks", sdk / "System/Library/PrivateFrameworks",
             sdk / "usr/lib", sdk / "System/Library/dyld"]
    files = 0
    for root in roots:
        if not root.is_dir():
            continue
        for path in root.rglob("*.tbd"):
            files += 1
            symbols |= parse_tbd(path.read_text(errors="ignore"))
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    CACHE.write_text(json.dumps({"sdk": str(sdk), "files": files, "symbols": sorted(symbols)}))
    print(f"iOS SDK 符号索引：{files} 个 tbd，{len(symbols)} 个符号", file=sys.stderr)
    return symbols


def imports(path):
    result = subprocess.run(["xcrun", "dyld_info", "-imports", str(path)], check=True,
                            capture_output=True, text=True).stdout
    found = {}
    pattern = re.compile(r"(_[A-Za-z0-9_$.]+)\s+(?:\[weak-import\]\s+)?\(from ([^)]+)\)")
    for line in result.splitlines():
        match = pattern.search(line)
        if match:
            found.setdefault(match.group(2), []).append(match.group(1))
    return found


def main():
    sdk = sdk_path()
    index = build_index(sdk)
    binaries = {
        "scimitar": ROOT / "build" / "game" / "scimitar.dylib",
        "libaegir_f": ROOT / "build" / "game" / "libaegir_f.dylib",
        "libmemorywrapper": ROOT / "build" / "game" / "libmemorywrapper_f.dylib",
    }
    report = {"sdk": str(sdk), "binaries": {}}
    for name, path in binaries.items():
        if not path.is_file():
            continue
        missing = {}
        for library, symbols in imports(path).items():
            absent = [s for s in symbols if s not in index]
            if absent:
                missing[library] = sorted(absent)
        report["binaries"][name] = missing
        total = sum(len(v) for v in missing.values())
        print(f"{name}: iOS 上缺失 {total} 个导入符号")
        for library, symbols in missing.items():
            print(f"  {library} ({len(symbols)}): {', '.join(symbols[:12])}")
    REPORT.parent.mkdir(parents=True, exist_ok=True)
    REPORT.write_text(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
