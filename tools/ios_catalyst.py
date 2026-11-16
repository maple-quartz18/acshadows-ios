#!/usr/bin/env python3
"""本机 Mac Catalyst 试运行：构建宿主 → 塞入游戏库 → 改平台标签 → 临时签名 → 跑。

游戏资源直接指向本机安装好的 Assassin's Creed Shadows.app/Contents，
不需要往设备传 170 GB，用来验证宿主/首页/游戏加载链路。

用法：
  python3 tools/ios_catalyst.py                 # 构建并运行
  python3 tools/ios_catalyst.py --run-only      # 只用现有产物跑
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "build" / "DerivedDataCatalyst" / "Build" / "Products" / "Debug-maccatalyst" / "ACShadows.app"
GAME = Path("/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app/Contents")
LIBRARIES = ["ACGap.framework", "MacCompat.framework", "CompatCoreGraphics.framework",
             "CompatSystemConfiguration.framework",
             "libswiftCoreCompat.dylib", "scimitar.dylib", "libaegir_f.dylib", "libmemorywrapper_f.dylib"]
STAGE_LOG = Path.home() / "Documents" / "guest-load.log"


def build():
    subprocess.run(["xcrun", "xcodebuild", "-project", str(ROOT / "ACShadows.xcodeproj"),
                    "-scheme", "ACShadows", "-configuration", "Debug",
                    "-destination", "platform=macOS,variant=Mac Catalyst",
                    "-derivedDataPath", str(ROOT / "build" / "DerivedDataCatalyst"),
                    "CODE_SIGNING_ALLOWED=NO", "CODE_SIGN_ENTITLEMENTS=",
                    "MACCATALYST_DEPLOYMENT_TARGET=16.0", "build"], check=True,
                   stdout=subprocess.DEVNULL)


def stage_frameworks(skip_compat=False):
    target = APP / "Contents" / "Frameworks"
    target.mkdir(parents=True, exist_ok=True)
    if skip_compat:
        # 系统 AppKit 模式下不能再留旧 shim，否则它的同名类会被 dyld 拉起来
        for stale in ("MacCompat.framework", "CompatCoreGraphics.framework",
                      "CompatSystemConfiguration.framework"):
            subprocess.run(["rm", "-rf", str(target / stale)], check=True)
    for name in LIBRARIES:
        if skip_compat and name.startswith(("MacCompat", "Compat")):
            continue
        source = ROOT / "build" / "game" / name
        if not source.exists():
            raise SystemExit(f"缺少 {source}（先跑 tools/ios_retarget.py）")
        destination = target / name
        if destination.exists():
            subprocess.run(["rm", "-rf", str(destination)], check=True)
        subprocess.run(["ditto", str(source), str(destination)], check=True)
    subprocess.run([sys.executable, str(ROOT / "tools" / "ios_catalyst_platform.py"), str(APP)], check=True)
    for item in target.iterdir():
        subprocess.run(["codesign", "--force", "--sign", "-", str(item)], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(["codesign", "--force", "--sign", "-", str(APP)], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def run():
    if not GAME.is_dir():
        raise SystemExit(f"游戏目录不存在: {GAME}")
    if STAGE_LOG.exists():
        STAGE_LOG.unlink()
    # 本地迭代时清掉"上次启动没返回"标记，不然 preflight 会一直拦着
    marker = Path.home() / "Documents" / "ac-launch-marker"
    if marker.exists():
        marker.unlink()
    environment = dict(os.environ, AC_GAME_ROOT=str(GAME), AC_LAUNCH_IMMEDIATELY="1")
    # 调试用：只有目标进程才该插桩。直接把 DYLD_INSERT_LIBRARIES 放在外层 shell 里
    # 会把 python 自己也插上（审计 dylib 一进 python 就崩，脚本连输出都没有）。
    if os.environ.get("AC_AUDIT_DYLIB"):
        environment["DYLD_INSERT_LIBRARIES"] = os.environ["AC_AUDIT_DYLIB"]
    command = [str(APP / "Contents" / "MacOS" / "ACShadows")]
    print("$", " ".join(command), f"(cwd={GAME})", flush=True)
    return subprocess.Popen(command, cwd=str(GAME), env=environment,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--run-only", action="store_true")
    parser.add_argument("--system-appkit", action="store_true",
                        help="让游戏直接绑系统 AppKit（需先按此模式重新 retarget）")
    args = parser.parse_args()
    if not args.run_only:
        build()
        stage_frameworks(skip_compat=args.system_appkit)
    run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
