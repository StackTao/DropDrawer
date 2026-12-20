"""Offline safety checks for the Android device smoke test."""
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

import android_device as device


class DeviceTest(unittest.TestCase):
    def test_no_implicit_choice_or_unauthorized_device(self):
        entries = "List of devices attached\nfirst\tdevice\nsecond\tunauthorized\n"
        self.assertEqual(device.select(entries, "first"), "first")
        for serial in (None, "second", "absent"):
            with self.assertRaises(SystemExit):
                device.select(entries, serial)
        with self.assertRaises(SystemExit):
            device.select("List of devices attached\n", None)

    def test_only_first_matching_abi_can_run(self):
        # Android may choose a directory containing only third-party libraries.
        libs = {"arm64-v8a": {"libflutter.so", "libapp.so", "libdropdrawer_p2p.so"},
                "x86_64": {"libdartjni.so"}}
        self.assertEqual(device.compatible_abi(["arm64-v8a"], libs), "arm64-v8a")
        for abis in (["x86_64", "arm64-v8a"], ["armeabi-v7a"]):
            with self.assertRaises(SystemExit):
                device.compatible_abi(abis, libs)

    def test_existing_install_and_failed_inventory_are_untouched(self):
        for inventory in ("package:android\npackage:" + device.PACKAGE, "", "Error"):
            adb = Mock(return_value=inventory)
            with self.assertRaises(SystemExit):
                device.exercise(adb, Path("test.apk"))
            adb.assert_called_once_with("shell", "pm", "list", "packages", "-u")

    def test_shared_device_is_not_modified(self):
        adb = Mock(side_effect=["package:android", "UserInfo{0:owner}\nUserInfo{10:work}"])
        with self.assertRaises(SystemExit):
            device.exercise(adb, Path("test.apk"))
        adb.assert_called_with("shell", "pm", "list", "users")

    def test_install_failure_must_not_trigger_uninstall(self):
        adb = Mock(side_effect=["package:android", "UserInfo{0:owner}", "Failure"])
        with self.assertRaises(SystemExit):
            device.exercise(adb, Path("test.apk"))
        adb.assert_called_with("install", "-R", "test.apk")

    def test_flutter_exception_fails_even_when_activity_stays_open(self):
        adb = Mock(side_effect=["package:android", "UserInfo{0:owner}", "Success", "Status: ok",
                                "123", "topResumedActivity " + device.PACKAGE + "/.MainActivity",
                                "E flutter: Unhandled Exception: Bad state", "Success", "package:android"])
        with patch("android_device.time.sleep"), self.assertRaisesRegex(SystemExit, "Unhandled"):
            device.exercise(adb, Path("test.apk"))
        self.assertEqual(adb.call_args_list[7].args, ("uninstall", device.PACKAGE))

    def test_failed_launch_still_cleans_new_install(self):
        adb = Mock(side_effect=["package:android", "UserInfo{0:owner}", "Success", "Error", "Success", "package:android"])
        with self.assertRaises(SystemExit):
            device.exercise(adb, Path("test.apk"))
        self.assertEqual(adb.call_args_list[4].args, ("uninstall", device.PACKAGE))


if __name__ == "__main__":
    unittest.main()
