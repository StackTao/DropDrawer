import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sync_update_mirror as mirror


class MirrorTest(unittest.TestCase):
    def test_both_mac_installers_reach_the_same_feed(self):
        names = ["DropDrawer-macOS-arm64.dmg", "DropDrawer-macOS-x64.dmg"]
        rows = [dict(name=name, size=1, digest="sha256:" + "a" * 64) for name in names]
        release = dict(tag_name="v1.0.0", assets=rows)
        feed = json.loads(mirror.release_feed(mirror.select_assets([release])))
        self.assertEqual(feed, [dict(release, channel="direct", rollout_percent=100)])

    def test_rollout_line_in_release_notes_reaches_the_feed(self):
        row = dict(name="DropDrawer-macOS-arm64.dmg", size=1, digest="sha256:" + "a" * 64)
        partial = dict(tag_name="v2.0.0", assets=[row], body="Fixes\r\nDropDrawer-Rollout: 25%\r\n")
        full = dict(tag_name="v1.0.0", assets=[row], body="DropDrawer-Rollout: 250")
        feed = json.loads(mirror.release_feed(mirror.select_assets([partial, full])))
        self.assertEqual([(r["tag_name"], r.get("rollout")) for r in feed], [("v2.0.0", 25), ("v1.0.0", None)])

    def test_feed_switches_with_verified_files_and_survives_failed_sync(self):
        name = "DropDrawer-Windows-x64-Setup.exe"
        row = {"name": name, "size": 3, "digest": "sha256:" + hashlib.sha256(b"exe").hexdigest()}
        release = {"tag_name": "v0.1.23", "assets": [row]}
        assets = mirror.select_assets([dict(release, tag_name="v9.0.0", draft=True), release])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            current = root / "current"
            index = current / "releases.json"
            with patch.object(mirror, "download", lambda asset, path: path.write_bytes(b"exe")):
                mirror.synchronize(root, assets)
            self.assertEqual(json.loads(index.read_bytes()), [dict(release, channel="direct", rollout_percent=100)])
            self.assertEqual((current / "v0.1.23" / name).read_bytes(), b"exe")
            previous = current.resolve()
            mirror.synchronize(root, assets)
            self.assertEqual(current.resolve(), previous)
            # Upgrade a pre-index cache without fetching the installers again.
            index.unlink()
            newer = mirror.select_assets([dict(release, tag_name="v0.1.24")])
            with patch.object(mirror, "download", side_effect=OSError("offline")):
                mirror.synchronize(root, assets)
                with self.assertRaises(OSError):
                    mirror.synchronize(root, newer)
            self.assertEqual(json.loads(index.read_bytes()), [dict(release, channel="direct", rollout_percent=100)])
            self.assertEqual((current / "v0.1.23" / name).read_bytes(), b"exe")


if __name__ == "__main__":
    unittest.main()
