#!/usr/bin/env python3
"""构建/安装/启动 AC Shadows iOS 宿主编译产物。

用法：
  python3 tools/ios_build.py                # 构建 + 安装
  python3 tools/ios_build.py --launch       # 构建 + 安装 + 拉起并等待日志
  python3 tools/ios_build.py --launch-only  # 只拉起已安装的 app
"""
import argparse
import json
import plistlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOCAL = ROOT / "config.local.json"
DEFAULTS = {
    "team": "YOUR_TEAM_ID",
    "bundle_id": "dev.acshadows.ios",
    "device": "YOUR_DEVICE_UDID",
}
APP = ROOT / "build" / "DerivedData" / "Build" / "Products" / "Debug-iphoneos" / "ACShadows.app"


def settings():
    values = dict(DEFAULTS)
    if LOCAL.is_file():
        values.update(json.loads(LOCAL.read_text()))
    return values


def run(args, **kwargs):
    print("$", " ".join(str(a) for a in args), flush=True)
    result = subprocess.run([str(a) for a in args], **kwargs)
    if result.returncode != 0:
        raise SystemExit(f"命令失败: {args[0]}")
    return result


def write_local_settings(settings):
    local = ROOT / "Config" / "Local.xcconfig"
    local.parent.mkdir(parents=True, exist_ok=True)
    local.write_text(
        "// 由 tools/ios_build.py 生成，不要提交。\n"
        f"DEVELOPMENT_TEAM = {settings['team']}\n"
        f"PRODUCT_BUNDLE_IDENTIFIER = {settings['bundle_id']}\n"
    )


PROFILE_DIRS = [Path.home() / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles",
                Path.home() / "Library" / "MobileDevice" / "Provisioning Profiles"]


def read_profile(path):
    """解出描述文件的 plist；读不出来（损坏/非 CMS）就返回 None。"""
    result = subprocess.run(["security", "cms", "-D", "-i", str(path)], capture_output=True)
    if result.returncode != 0:
        return None
    try:
        return plistlib.loads(result.stdout)
    except Exception:
        return None


def profile_matches(plist, bundle_id):
    app_id = (plist.get("Entitlements") or {}).get("application-identifier", "")
    return app_id.rsplit(".", 1)[-1] == bundle_id.rsplit(".", 1)[-1] and bundle_id in app_id


def refresh_profile(settings):
    """作废本机缓存的旧描述文件，逼 Xcode 重新签发一份。

    免费个人团队的描述文件固定 7 天有效，且到期时间写在 Apple 签发的文件里：
    原地重装/重签都不会重新计时，只有新签发才会。删掉本地缓存后，
    下一轮 `-allowProvisioningUpdates` 构建会让 Xcode 去后台申请新文件。
    """
    bundle_id = settings["bundle_id"]
    removed = []
    for directory in PROFILE_DIRS:
        if not directory.is_dir():
            continue
        for path in sorted(directory.iterdir()):
            if path.suffix != ".mobileprovision":
                continue
            plist = read_profile(path)
            if not plist or not profile_matches(plist, bundle_id):
                continue
            removed.append((path, plist))
            path.unlink()
    for path, plist in removed:
        print(f"作废旧描述文件: {plist.get('Name')} "
              f"(到期 {plist.get('ExpirationDate')}) -> {path.name}", flush=True)
    if not removed:
        print("本机没有该 bundle id 的旧描述文件，直接申请新的", flush=True)


def verify_profile():
    """打印新描述文件的创建/到期时间；若到期没有往后挪，说明 Apple 返回了同一份。"""
    profile = APP / "embedded.mobileprovision"
    if not profile.is_file():
        print("警告: app 里没有 embedded.mobileprovision", flush=True)
        return
    plist = read_profile(profile)
    if not plist:
        print("警告: 描述文件解析失败", flush=True)
        return
    print(f"描述文件: {plist.get('Name')}\n"
          f"  UUID {plist.get('UUID')}\n"
          f"  创建 {plist.get('CreationDate')}\n"
          f"  到期 {plist.get('ExpirationDate')}", flush=True)


def signing_identity():
    result = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"],
                            capture_output=True, text=True).stdout
    for line in result.splitlines():
        if '"Apple Development:' in line:
            return line.split('"')[1]
    raise SystemExit("找不到 Apple Development 签名证书（Xcode > Settings > Accounts 先装一个）")


def effective_entitlements():
    """必须沿用描述文件里的 entitlements（application-identifier 等），
    否则重签后设备会以“缺少 application-identifier”拒装。"""
    profile = APP / "embedded.mobileprovision"
    if not profile.is_file():
        raise SystemExit("app 里没有 embedded.mobileprovision，Xcode 自动签名没有生效")
    decoded = subprocess.run(["security", "cms", "-D", "-i", str(profile)],
                             capture_output=True, check=True).stdout
    entitlements = plistlib.loads(decoded)["Entitlements"]
    entitlements["com.apple.developer.kernel.increased-memory-limit"] = True
    target = ROOT / "build" / "entitlements.plist"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(plistlib.dumps(entitlements))
    return target


def assemble(settings):
    """把游戏库与兼容层放进 app 的 Frameworks，再逐层签名。

    不走 Xcode 的 Copy 阶段：Xcode 会对这些二进制做 strip / bitcode_strip，
    而改写过的游戏二进制过不了这两步。"""
    frameworks = APP / "Frameworks"
    frameworks.mkdir(parents=True, exist_ok=True)
    identity = settings.get("identity") or signing_identity()
    nested = [ROOT / "build" / "game" / "MacCompat.framework",
              ROOT / "build" / "game" / "CompatCoreGraphics.framework",
              ROOT / "build" / "game" / "CompatSystemConfiguration.framework",
              ROOT / "build" / "game" / "libswiftCoreCompat.dylib",
              ROOT / "build" / "game" / "scimitar.dylib",
              ROOT / "build" / "game" / "libaegir_f.dylib",
              ROOT / "build" / "game" / "libmemorywrapper_f.dylib"]
    for item in nested:
        target = frameworks / item.name
        if target.exists():
            subprocess.run(["rm", "-rf", str(target)], check=True)
        if item.is_dir():
            subprocess.run(["ditto", str(item), str(target)], check=True)
            subprocess.run(["codesign", "--force", "--sign", identity, str(target)], check=True)
        else:
            subprocess.run(["cp", str(item), str(target)], check=True)
            subprocess.run(["codesign", "--force", "--sign", identity, str(target)], check=True)
    subprocess.run(["codesign", "--force", "--sign", identity,
                    "--entitlements", str(effective_entitlements()),
                    str(APP)], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(APP)], check=True,
                   capture_output=True)


def build(settings):
    write_local_settings(settings)
    if not settings.get("keep_profile"):
        refresh_profile(settings)
    run(["xcrun", "xcodebuild", "-project", ROOT / "ACShadows.xcodeproj", "-scheme", "ACShadows",
         "-configuration", "Debug", "-destination", "id=" + settings["device"],
         "-derivedDataPath", ROOT / "build" / "DerivedData",
         "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
         "build"])
    if not APP.is_dir():
        raise SystemExit("xcodebuild 没有产出预期的 app: " + str(APP))
    verify_profile()
    assemble(settings)
    print("app:", APP)


def install(settings):
    run(["xcrun", "devicectl", "device", "install", "app",
         "--device", settings["device"], str(APP)])


def launch(settings, environment=None, console=False):
    args = ["xcrun", "devicectl", "device", "process", "launch", "--device", settings["device"],
            "--terminate-existing"]
    if environment:
        args += ["--environment-variables", json.dumps(environment)]
    if console:
        args += ["--console"]
    args.append(settings["bundle_id"])
    run(args)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--launch", action="store_true")
    parser.add_argument("--launch-only", action="store_true")
    parser.add_argument("--no-install", action="store_true")
    parser.add_argument("--keep-profile", action="store_true",
                        help="保留本机缓存的描述文件（默认每次构建都作废旧的重签）")
    parser.add_argument("--env", action="append", default=[], help="KEY=VALUE")
    args = parser.parse_args()
    values = settings()
    if args.keep_profile:
        values["keep_profile"] = True
    environment = dict(item.split("=", 1) for item in args.env)

    if not args.launch_only:
        build(values)
        if not args.no_install:
            install(values)
    if args.launch or args.launch_only:
        launch(values, environment or None, console=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
