import base64
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import sign_updates as sign
import sync_update_mirror as mirror


class UpdateSigningTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.folder = root / "release"
        self.folder.mkdir()
        self.private = root / "test.pem"
        self.public = root / "public.txt"
        subprocess.run([sign.OPENSSL, "genpkey", "-algorithm", "Ed25519", "-out", self.private], check=True)
        der = subprocess.check_output([sign.OPENSSL, "pkey", "-in", self.private, "-pubout", "-outform", "DER"])
        self.public.write_bytes(base64.b64encode(der[-32:]))
        for name in sign.PACKAGES:
            (self.folder / name).write_bytes(name.encode())
        self.args = ("v1.2.3", self.folder, self.public)

    def test_signed_release_survives_mirroring_and_rejects_changes(self):
        files = sign.finalize(*self.args, self.private)
        sign.finalize(*self.args)
        rows = [dict(name=n, size=p.stat().st_size, digest="sha256:" + sign.digest(p)) for n, p in files.items()]
        release = dict(tag_name="v1.2.3", assets=rows)
        feed = json.loads(mirror.release_feed(mirror.select_assets([release])))
        self.assertCountEqual(feed[0]["assets"], rows)
        with self.assertRaises(subprocess.CalledProcessError):
            sign.finalize("v1.2.4", self.folder, self.public)
        files[sign.PACKAGES[0]].write_bytes(b"changed")
        with self.assertRaises(subprocess.CalledProcessError):
            sign.finalize(*self.args)

    def test_wrong_key_and_missing_package_stop_signing(self):
        self.public.write_bytes(base64.b64encode(bytes(32)))
        with self.assertRaisesRegex(ValueError, "does not match"):
            sign.finalize(*self.args, self.private)
        self.assertFalse(list(self.folder.glob("*.sig")))
        (self.folder / sign.PACKAGES[0]).unlink()
        with self.assertRaisesRegex(ValueError, "Missing"):
            sign.finalize(*self.args, self.private)

    def test_rotation_file_trusts_every_listed_key(self):
        current = self.public.read_text().strip()
        other = base64.b64encode(bytes(range(32))).decode()
        # The signing key may sit on any line; verification accepts any listed key.
        self.public.write_text(f"{other}\n{current}\n")
        sign.finalize(*self.args, self.private)
        sign.finalize(*self.args)
        self.assertEqual(sign.pinned_keys(self.public), [base64.b64decode(other), base64.b64decode(current)])
        self.public.write_text(f"{current}\nnot-a-key\n")
        with self.assertRaisesRegex(ValueError, "Invalid pinned key"):
            sign.finalize(*self.args)
        self.public.write_text("\n")
        with self.assertRaisesRegex(ValueError, "Invalid pinned key"):
            sign.finalize(*self.args)

    def test_dual_signatures_preserve_old_clients_and_require_two_keys(self):
        old = sign.finalize(*self.args, self.private)[sign.PACKAGES[0] + ".sig"].read_bytes()
        other = self.private.with_name("next.pem")
        subprocess.run([sign.OPENSSL, "genpkey", "-algorithm", "Ed25519", "-out", other], check=True)
        der = subprocess.check_output([sign.OPENSSL, "pkey", "-in", other, "-pubout", "-outform", "DER"])
        self.public.write_bytes(self.public.read_bytes() + b"\n" + base64.b64encode(der[-32:]))
        with self.assertRaisesRegex(ValueError, "distinct keys"):
            sign.finalize(*self.args, self.private, self.private)
        files = sign.finalize(*self.args, self.private, other)
        sign.finalize(*self.args)
        ids = json.loads(files["UPDATE-KEYS.json"].read_bytes())
        self.assertNotEqual(ids[".next.sig"], ids[".sig"])
        self.assertEqual(files[sign.PACKAGES[0] + ".sig"].read_bytes(), old)
        files[sign.PACKAGES[1] + ".next.sig"].write_bytes(bytes(64))
        with self.assertRaises(subprocess.CalledProcessError):
            sign.finalize(*self.args)

    def test_upload_only_to_matching_draft(self):
        files = sign.finalize(*self.args, self.private)
        release = dict(tagName="v1.2.3", isDraft=False, assets=[])
        with patch.object(subprocess, "check_output") as view, patch.object(subprocess, "run") as upload:
            view.return_value = json.dumps(release)
            with self.assertRaises(ValueError):
                sign.upload_draft("v1.2.3", files)
            upload.assert_not_called()
            release["isDraft"] = True
            rows = [dict(name=n, digest="sha256:" + sign.digest(p)) for n, p in files.items()]
            view.side_effect = [json.dumps(release), json.dumps(dict(release, assets=rows))]
            sign.upload_draft("v1.2.3", files)
            self.assertEqual(upload.call_count, 1)


if __name__ == "__main__":
    unittest.main()
