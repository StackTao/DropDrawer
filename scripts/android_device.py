"""Check a DropDrawer APK against one connected Android device. No install unless --run."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import time
import zipfile

PACKAGE = "com.dropdrawer.dropdrawer_app"
REQUIRED_LIBRARIES = {"libflutter.so", "libapp.so", "libdropdrawer_p2p.so"}


def select(output, serial):
    devices = [line.split()[:2] for line in output.splitlines() if "\t" in line]
    matches = [d for d in devices if not serial or d[0] == serial]
    if len(matches) != 1 or matches[0][1] != "device":
        raise SystemExit("Connect one authorized device or select it with --serial. Check adb devices locally.")
    return matches[0][0]


def compatible_abi(abis, libs):
    for abi in abis:
        if abi in libs:
            if REQUIRED_LIBRARIES <= libs[abi]:
                return abi
            break
    raise SystemExit("No complete Flutter and P2P libraries for the device's preferred APK architecture.")


def apk_libraries(path):
    libs = {}
    with zipfile.ZipFile(path) as apk:
        for entry in apk.namelist():
            if match := re.fullmatch(r"lib/([^/]+)/([^/]+\.so)", entry):
                libs.setdefault(match[1], set()).add(match[2])
    return libs


def installed(adb):
    packages = adb("shell", "pm", "list", "packages", "-u").splitlines()
    if "package:android" not in packages:
        raise SystemExit("Could not verify the package list. Check the selected device.")
    return "package:" + PACKAGE in packages


def exercise(adb, apk):
    if installed(adb):
        raise SystemExit("DropDrawer or retained data already exists. Use a clean test device.")
    # ADB installs and removes packages across users by default.
    if adb("shell", "pm", "list", "users").count("UserInfo{") != 1:
        raise SystemExit("Use a dedicated single-user test device without work profiles.")
    # -R also refuses replacement if another installer wins the race after inventory.
    if "Success" not in adb("install", "-R", str(apk)).splitlines():
        raise SystemExit("Installation failed.")

    def launch(*args):
        output = adb("shell", "am", "start", "-W", *args)
        if "Status: ok" not in output:
            raise SystemExit("Activity launch failed.")
        time.sleep(3)
        pid = adb("shell", "pidof", PACKAGE).strip()
        if not pid.isdigit():
            raise SystemExit("App exited after launch.")
        activities = adb("shell", "dumpsys", "activity", "activities", PACKAGE)
        if not any("ResumedActivity" in line and PACKAGE + "/" in line for line in activities.splitlines()):
            raise SystemExit("DropDrawer is not in the foreground. Check the lock screen or system prompts.")
        warnings = adb("logcat", "-d", "--pid", pid, "-s", "DropDrawer:W", "flutter:E", "AndroidRuntime:E")
        if "Unhandled Exception:" in warnings or "FATAL EXCEPTION:" in warnings:
            raise SystemExit("Unhandled application error during device test.")
        if "Native P2P unavailable" in warnings or "System DNS unavailable for P2P" in warnings:
            raise SystemExit("Native P2P or DNS initialization failed.")

    try:
        main = ("-n", PACKAGE + "/.MainActivity", "-a", "android.intent.action.MAIN",
                "-c", "android.intent.category.LAUNCHER")
        launch(*main)
        adb("shell", "input", "keyevent", "KEYCODE_HOME")
        launch(*main)
        launch("-a", "android.intent.action.SEND", "-t", "text/plain", "-p", PACKAGE,
               "--es", "android.intent.extra.TEXT", "DropDrawer-Smoke")
        print("Cold launch, resume and text share intent passed.")
    finally:
        if "Success" not in adb("uninstall", PACKAGE).splitlines() or installed(adb):
            raise SystemExit("Could not confirm cleanup of the test install. Check the selected device.")
        print("Test install removed.")


def command(*args):
    try:
        return subprocess.check_output(args, text=True, stderr=subprocess.PIPE, timeout=120).strip()
    except (OSError, subprocess.SubprocessError):
        raise SystemExit(f"{Path(args[0]).name} failed. Check SDK tools and device connection.") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("--serial", help="ADB serial, required when several devices are attached")
    parser.add_argument("--run", action="store_true", help="Install on a clean test device, smoke test, then uninstall")
    args = parser.parse_args()
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Library/Android/sdk")
    adb = shutil.which("adb") or sdk / "platform-tools/adb"
    serial = select(command(adb, "devices"), args.serial)

    def target(*args):
        return command(adb, "-s", serial, *args)

    if not args.apk.is_file() or not zipfile.is_zipfile(args.apk):
        raise SystemExit("Expected a local APK file.")
    aapt = shutil.which("aapt") or next(iter(sorted(sdk.glob("build-tools/*/aapt"), reverse=True)), None)
    if not aapt:
        raise SystemExit("Set ANDROID_HOME to an SDK with Android build-tools.")
    info = command(aapt, "dump", "badging", args.apk)
    minimum = re.search(r"^sdkVersion:'(\d+)'", info, re.M)
    if not info.startswith(f"package: name='{PACKAGE}' ") or not minimum:
        raise SystemExit("Expected a DropDrawer APK with a minimum Android API level.")
    api = int(target("shell", "getprop", "ro.build.version.sdk"))
    if api < int(minimum[1]):
        raise SystemExit("Device Android version is too old for this APK.")
    libs = apk_libraries(args.apk)
    abi = compatible_abi(target("shell", "getprop", "ro.product.cpu.abilist").split(","), libs)
    kind = "emulator" if target("shell", "getprop", "ro.kernel.qemu") == "1" else "device"
    print(f"{kind}: Android API {api}, {abi}. APK compatibility checks passed.")
    if args.run:
        exercise(target, args.apk)
    else:
        print("Existing install or retained data." if installed(target) else "No existing install. Check only.")


if __name__ == "__main__":
    main()
