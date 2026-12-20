"""Check the signed direct APKs against the previous published release."""
import argparse
from pathlib import Path
import re
import subprocess

from android_device import PACKAGE, REQUIRED_LIBRARIES, apk_libraries


def inspect_apk(tools, apk):
    report = subprocess.check_output(
        [tools / "apksigner", "verify", "--print-certs", apk], text=True)
    signers = re.findall(r"^Signer #\d+ certificate SHA-256 digest: ([0-9a-f]{64})$",
                         report, re.MULTILINE)
    if len(signers) != 1:
        raise ValueError(f"Expected one APK signer for {apk.name}")
    manifest = subprocess.check_output([tools / "aapt", "dump", "badging", apk], text=True)
    package = re.search(r"^package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'",
                        manifest, re.MULTILINE)
    if not package or package[1] != PACKAGE:
        raise ValueError(f"Unexpected application ID or version in {apk.name}")
    return package[3], int(package[2]), signers[0]


def check_abis(apk, expected):
    libs = apk_libraries(apk)
    for abi in expected | libs.keys():
        if not REQUIRED_LIBRARIES <= libs.get(abi, set()):
            raise ValueError(f"{apk.name} lacks Flutter or P2P libraries for {abi}")


def check(tools, previous, candidate, version, build):
    signer = None
    for variant in ("universal", "arm64"):
        name = f"DropDrawer-Android-{variant}.apk"
        _, old_code, old_signer = inspect_apk(tools, previous / name)
        new_version, code, new_signer = inspect_apk(tools, candidate / name)
        if old_signer != new_signer or (signer is not None and signer != new_signer):
            raise ValueError(f"Distribution signer mismatch for {name}")
        signer = new_signer
        if new_version != version or code <= old_code:
            raise ValueError(f"{name} must be version {version} with versionCode above {old_code}")
        if (variant == "universal" and code != build) or (variant == "arm64" and code <= build):
            raise ValueError(f"Unexpected versionCode {code} for {name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tools", type=Path, help="Android SDK build-tools version directory")
    parser.add_argument("previous", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    pubspec = Path(__file__).resolve().parents[1] / "app/pubspec.yaml"
    match = re.search(r"^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*(?:#.*)?$", pubspec.read_text(), re.M)
    if not match:
        parser.error("Expected a version and Android build number in pubspec.yaml")
    check(args.tools, args.previous, args.candidate, match[1], int(match[2]))
    check_abis(args.candidate / "DropDrawer-Android-arm64.apk", {"arm64-v8a"})
    check_abis(args.candidate / "DropDrawer-Android-universal.apk", {"arm64-v8a", "armeabi-v7a"})
    print("Both APKs match the distribution signer and advance the installed version codes.")
