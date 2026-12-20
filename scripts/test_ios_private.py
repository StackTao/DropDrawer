import datetime
import hashlib
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import build_ios_private as ios


class PrivateSigningTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        self.folder = home / "Library/Developer/Xcode/UserData/Provisioning Profiles"
        self.folder.mkdir(parents=True)
        self.cert = b"sample certificate"
        self.now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        home_patch = patch.object(Path, "home", return_value=home)
        home_patch.start()
        self.addCleanup(home_patch.stop)

    def add(self, suffix, devices, days=5, team="test", group=True):
        path = self.folder / f"{len(list(self.folder.iterdir()))}.mobileprovision"
        path.write_bytes(plistlib.dumps({
            "TeamIdentifier": [team],
            "Entitlements": {
                "application-identifier": team + "." + ios.BUNDLE + suffix,
                "com.apple.developer.team-identifier": team,
                "com.apple.security.application-groups": [ios.GROUP] if group else [],
                "get-task-allow": True, "aps-environment": "development",
            },
            "ExpirationDate": self.now + datetime.timedelta(days=days),
            "ProvisionedDevices": devices, "DeveloperCertificates": [self.cert],
        }))
        return path

    def select(self, *args):
        def decode(cmd, **kwargs):
            return subprocess.CompletedProcess(cmd, 0, Path(cmd[-1]).read_bytes())

        with patch.object(subprocess, "check_output", return_value=hashlib.sha1(self.cert).hexdigest().upper()), \
             patch.object(subprocess, "run", side_effect=decode):
            return ios.profiles(*args)

    def test_latest_profiles_can_have_no_common_device(self):
        main = self.add("", ["a", "b"])
        self.add("", ["c"], days=9)
        self.add(".Widgets", ["a", "b", "d"])
        self.add(".ShareExtension", ["a", "b"])
        _, selected, devices = self.select(False)
        self.assertEqual(devices, {"a", "b"})
        self.assertEqual(selected[ios.BUNDLE][0], main)

    def test_coverage_then_expiration(self):
        self.add(".0123456789", ["a", "b"], days=2)
        expected = self.add(".0123456789", ["a", "b"], days=4)
        self.add(".0123456789", ["a"], days=10)
        self.add(".0123456789", ["a", "b", "c"], days=-1)
        _, selected, devices = self.select(True)
        self.assertEqual(devices, {"a", "b"})
        self.assertEqual(next(iter(selected.values()))[0], expected)

    def test_requested_devices_must_share_one_valid_profile_per_target(self):
        self.add("", ["a", "b", "c"])
        self.add(".Widgets", ["a", "b"])
        self.add(".Widgets", ["b", "c"])
        self.add(".ShareExtension", ["a", "b", "c"])
        self.assertEqual(self.select(False, {"b", "c"})[2], {"b", "c"})
        with self.assertRaises(SystemExit):
            self.select(False, {"a", "c"})

    def test_missing_group_and_other_team_are_not_combined(self):
        self.add("", ["a"])
        self.add(".Widgets", ["a"])
        self.add(".ShareExtension", ["a"], group=False)
        self.add(".ShareExtension", ["a"], team="other")
        with self.assertRaises(SystemExit):
            self.select(False)

    def test_ambiguous_personal_apps_are_not_selected_silently(self):
        self.add(".0123456789", ["a"])
        self.add(".9876543210", ["a"])
        with self.assertRaises(SystemExit):
            self.select(True)


if __name__ == "__main__":
    unittest.main()
