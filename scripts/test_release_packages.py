import hashlib
from pathlib import Path
import shutil
import tempfile
import unittest
import xml.etree.ElementTree as ET

import prepare_flathub


ROOT = Path(__file__).resolve().parent.parent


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
