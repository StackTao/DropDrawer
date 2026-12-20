import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET
import zipfile

import check_android_upgrade
import prepare_flathub


ROOT = Path(__file__).resolve().parent.parent


class ReleaseTagTest(unittest.TestCase):
    def test_tag_must_reach_the_update_feed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for folder in ("scripts", "app", "apple"):
                (root / folder).mkdir()
            check = root / "scripts/check_release_tag.sh"
            shutil.copy(ROOT / "scripts/check_release_tag.sh", check)
            (root / "Cargo.toml").write_text('[workspace.package]\nversion = "1.2.3"\n')
            (root / "app/pubspec.yaml").write_text("version: 1.2.3+45\n")
            project = root / "apple/project.yml"
            project.write_text('  MARKETING_VERSION: "1.2.3"\n')

            def accepted(tag):
                return subprocess.run(["bash", check, tag], capture_output=True).returncode == 0

            for tag in ("v1.2.3", "v1.2.3-preview.1", "v1.2.3-" + "a" * 57):
                self.assertTrue(accepted(tag), tag)
            for tag in ("v1.2.4", "v1.2.3-.", "v1.2.3-rc..1", "v1.2.3-rc.", "v1.2.3-" + "a" * 58):
                with self.subTest(tag=tag):
                    self.assertFalse(accepted(tag))
            (root / "app/pubspec.yaml").write_text("version: 1.2.3oops+45\n")
            self.assertFalse(accepted("v1.2.3"))
            (root / "app/pubspec.yaml").write_text("version: 1.2.3+45\n")
            project.write_text('  MARKETING_VERSION: "1.2.3-preview"\n')
            self.assertFalse(accepted("v1.2.3"))


class AndroidUpgradeTest(unittest.TestCase):
    def test_universal_apk_must_not_advertise_an_incomplete_abi(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = Path(tmp) / "universal.apk"
            with zipfile.ZipFile(apk, "w") as archive:
                for lib in ("libflutter.so", "libapp.so", "libdropdrawer_p2p.so"):
                    archive.writestr(f"lib/arm64-v8a/{lib}", b"fixture")
            check_android_upgrade.check_abis(apk, {"arm64-v8a"})
            with self.assertRaisesRegex(ValueError, "armeabi-v7a"):
                check_android_upgrade.check_abis(apk, {"arm64-v8a", "armeabi-v7a"})
            with zipfile.ZipFile(apk, "a") as archive:
                archive.writestr("lib/x86_64/libdartjni.so", b"fixture")
            with self.assertRaisesRegex(ValueError, "x86_64"):
                check_android_upgrade.check_abis(apk, {"arm64-v8a"})

    def test_reject_unidentified_signer_or_wrong_app_before_comparison(self):
        apk = Path("release.apk")
        cert = "Signer #1 certificate SHA-256 digest: " + "a" * 64 + "\n"
        package = "package: name='com.dropdrawer.dropdrawer_app' versionCode='33' versionName='0.2.3'"
        with patch("subprocess.check_output", side_effect=[cert, package]):
            self.assertEqual(check_android_upgrade.inspect_apk(Path("sdk"), apk),
                             ("0.2.3", 33, "a" * 64))
        for output in ([""], [cert + cert], [cert, package.replace("dropdrawer_app", "other")]):
            with patch("subprocess.check_output", side_effect=output), self.assertRaises(ValueError):
                check_android_upgrade.inspect_apk(Path("sdk"), apk)

    def test_both_apks_must_upgrade_the_published_packages(self):
        old = ("0.2.2", 32, "a")
        new = ("0.2.3", 33, "a")
        split = ("0.2.3", 2033, "a")
        for candidate, valid in [(split, True), (new, False), (("0.2.3", 2032, "a"), False),
                                 (("0.2.3", 2033, "b"), False), (("0.2.2", 2033, "a"), False)]:
            with self.subTest(candidate=candidate), patch.object(
                check_android_upgrade, "inspect_apk",
                side_effect=[old, new, ("0.2.2", 2032, "a"), candidate],
            ):
                args = Path("sdk"), Path("old"), Path("new"), "0.2.3", 33
                if valid:
                    check_android_upgrade.check(*args)
                else:
                    with self.assertRaises(ValueError):
                        check_android_upgrade.check(*args)


class StorePackagingTest(unittest.TestCase):
    def test_flathub_pins_the_release_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            shutil.copytree(ROOT / "deploy/flatpak", root / "deploy/flatpak")
            (root / "dist").mkdir()
            (root / "dist/DropDrawer-Linux-x64.tar.gz").write_bytes(b"archive")
            prepare_flathub.prepare(root, "v1.2.3")
            output = root / "dist/flathub"
            manifest = (output / "com.dropdrawer.DropDrawer.yml").read_text()
            self.assertIn("/releases/download/v1.2.3/DropDrawer-Linux-x64.tar.gz", manifest)
            self.assertIn("sha256: " + hashlib.sha256(b"archive").hexdigest(), manifest)
            self.assertNotIn("../../dist", manifest)
            self.assertIn("--socket=x11", manifest)
            metadata = ET.parse(output / "com.dropdrawer.DropDrawer.metainfo.xml")
            self.assertEqual(metadata.findtext("id"), "com.dropdrawer.DropDrawer")

    def test_explorer_verbs_match_com_server(self):
        package = ET.parse(ROOT / "deploy/windows/AppxManifest.xml")
        command = package.find(".//{*}Class")
        clsid = command.get("Id")
        self.assertIn(clsid, (ROOT / "app/windows/explorer_command.cpp").read_text())
        self.assertEqual(command.get("Path"), "dropdrawer_explorer.dll")
        verbs = {item.get("Type"): item.find("{*}Verb").get("Clsid")
                 for item in package.findall(".//{*}ItemType")}
        self.assertEqual(verbs, {"*": clsid, "Directory": clsid})


if __name__ == "__main__":
    unittest.main()
