#!/usr/bin/env python3
"""Local development builds only. Never requests provisioning or uploads a build."""
import argparse
import datetime
import hashlib
from itertools import product
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APPLE = ROOT / "apple"
BUNDLE = "com.dropdrawer.ios"
GROUP = "group.com.dropdrawer.shared"
EXTENSIONS = {"DropDrawerShareExtension": ".ShareExtension", "DropDrawerWidgets": ".Widgets"}


def profiles(app_only, required=()):
    identities = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    candidates = {}
    required = set(required)
    for directory in ("Developer/Xcode/UserData", "MobileDevice"):
        folder = Path.home() / "Library" / directory / "Provisioning Profiles"
        for path in folder.glob("*.mobileprovision"):
            cms = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True)
            if cms.returncode:
                continue
            profile = plistlib.loads(cms.stdout)
            ent = profile["Entitlements"]
            bundle = ent.get("application-identifier", "").partition(".")[2]
            devices = set(profile.get("ProvisionedDevices", ()))
            if profile["ExpirationDate"] <= now or not ent.get("get-task-allow") or not devices:
                continue
            if not required.issubset(devices):
                continue
            if app_only:
                if not re.fullmatch(re.escape(BUNDLE) + r"\.[A-Z0-9]{10}", bundle):
                    continue
            else:
                if bundle not in [BUNDLE] + [BUNDLE + s for s in EXTENSIONS.values()]:
                    continue
                if GROUP not in ent.get("com.apple.security.application-groups", []):
                    continue
                if bundle == BUNDLE and ent.get("aps-environment") != "development":
                    continue
            for cert in profile["DeveloperCertificates"]:
                fingerprint = hashlib.sha1(cert).hexdigest().upper()  # Keychain identity selector
                if fingerprint not in identities:
                    continue
                key = (profile["TeamIdentifier"][0], fingerprint, bundle if app_only else BUNDLE)
                available = candidates.setdefault(key, {})
                available.setdefault(bundle, []).append((path, profile))
    matches = []
    for (_, signer, _), available in candidates.items():
        if len(available) != (1 if app_only else 3):
            continue
        # One IPA embeds one profile per target. The newest profiles may
        # disagree on devices even when an older combination covers them all.
        best = None
        for combination in product(*available.values()):
            devices = set.intersection(*(set(p["ProvisionedDevices"]) for _, p in combination))
            if not devices:
                continue
            score = (len(devices), min(p["ExpirationDate"] for _, p in combination))
            if best is None or score > best[0]:
                best = (score, dict(zip(available, combination)), devices)
        if best:
            matches.append((signer, best[1], best[2]))
    if not matches and required:
        raise SystemExit("No valid signing set covers all requested devices. Check every target in docs/IOS_PRIVATE.md.")
    if len(matches) != 1:
        raise SystemExit("Need one unambiguous set of matching development profiles and a local signing identity. See docs/IOS_PRIVATE.md.")
    return matches[0]


def run(*args):
    subprocess.run(args, cwd=APPLE, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-only", action="store_true", help="Separate personal bundle, no extensions or push")
    parser.add_argument("--check", action="store_true", help="Only check local signing prerequisites")
    parser.add_argument("--device", action="append", default=[], metavar="UDID",
                        help="Require this device in all profiles, repeat for more devices. Does not install.")
    parser.add_argument("--install", metavar="UDID", help="Also install on a connected provisioned device")
    args = parser.parse_args()
    required = args.device + ([args.install] if args.install else [])
    signer, available, devices = profiles(args.app_only, required)
    print(f"Matching development profiles: {len(available)}. Common test devices: {len(devices)}.", flush=True)
    expires = min(p["ExpirationDate"] for _, p in available.values())
    print(f"Earliest profile expiry: {expires:%Y-%m-%d %H:%M:%S} UTC.", flush=True)
    if args.check:
        return
    run("xcodegen", "generate")
    run("xcodebuild", "-project", "DropDrawer.xcodeproj", "-scheme", "DropDrawerIOS",
        "-configuration", "Debug", "-destination", "generic/platform=iOS", "-derivedDataPath", "build-ios",
        "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
        "-jobs", "2", "CODE_SIGNING_ALLOWED=NO", "build")
    out = ROOT / "dist"
    out.mkdir(exist_ok=True)
    name = "DropDrawer-Private-AppOnly" if args.app_only else "DropDrawer-Private"
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        staging = Path(tmp)
        app = staging / "Payload/DropDrawer.app"
        source = APPLE / "build-ios/Build/Products/Debug-iphoneos/DropDrawer.app"
        shutil.copytree(source, app, symlinks=True, ignore=shutil.ignore_patterns("PlugIns") if args.app_only else None)
        if args.app_only:
            info = app / "Info.plist"
            data = plistlib.loads(info.read_bytes())
            data["CFBundleIdentifier"] = next(iter(available))
            data["CFBundleDisplayName"] = "DropDrawer Test"
            info.write_bytes(plistlib.dumps(data))
        for framework in (app / "Frameworks").glob("*"):
            if framework.suffix in (".framework", ".dylib"):
                run("codesign", "--force", "--timestamp=none", "--sign", signer, framework)
        plugins = list((app / "PlugIns").glob("*.appex"))
        if not args.app_only and {p.stem for p in plugins} != set(EXTENSIONS):
            raise SystemExit("Missing or unexpected extension.")
        for target in plugins + [app]:
            bundle = plistlib.loads((target / "Info.plist").read_bytes())["CFBundleIdentifier"]
            path, profile = available[bundle]
            shutil.copyfile(path, target / "embedded.mobileprovision")
            keys = ["application-identifier", "com.apple.developer.team-identifier", "get-task-allow"]
            if not args.app_only:
                keys.append("com.apple.security.application-groups")
                if target == app:
                    keys.append("aps-environment")
            ent = {k: profile["Entitlements"][k] for k in keys}
            if not args.app_only:
                ent["com.apple.security.application-groups"] = [GROUP]
            plist = staging / "entitlements.plist"
            plist.write_bytes(plistlib.dumps(ent))
            run("codesign", "--force", "--sign", signer, "--timestamp=none", "--entitlements", plist,
                "--generate-entitlement-der", target)
        run("codesign", "--verify", "--deep", "--strict", app)
        archive = staging / (name + ".ipa")
        run("ditto", "-c", "-k", "--keepParent", app.parent, archive)
        archive.chmod(0o600)
        archive.replace(out / archive.name)
        print("Verified local build:", out / archive.name)
        if args.install:
            run("xcrun", "devicectl", "device", "install", "app", "--device", args.install, app)


if __name__ == "__main__":
    main()
