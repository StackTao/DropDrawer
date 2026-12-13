"""Exercise the built distribution with an isolated home and no Python on PATH."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class PackageTest(unittest.TestCase):
    def test_one_command_install_upgrade_and_uninstall(self):
        out = ROOT / "dist/cli"
        with tempfile.TemporaryDirectory(prefix="dropdrawer cli ") as tmp:
            home = Path(tmp)
            windows = os.name == "nt"
            env = dict(os.environ, HOME=tmp, USERPROFILE=tmp, LOCALAPPDATA=tmp, APPDATA=tmp, CODEX_HOME=str(home / "codex"),
                       CLAUDE_CONFIG_DIR="", OPENCODE_CONFIG_DIR="", XDG_CONFIG_HOME=tmp, PATH=str(home / "empty"))
            if windows:
                powershell = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
                bootstrap = [str(powershell), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                             str(ROOT / "scripts/install-cli.ps1"), "-AssetDirectory", str(out)]
            else:
                bootstrap = ["sh", str(ROOT / "scripts/install-cli.sh"), "--local", str(out)]
            roots = [".claude", ".cursor", ".gemini", ".copilot", "opencode"]
            for root in roots:
                (home / root).mkdir()
            system_env = {**env, "PATH": os.environ["PATH"]}
            subprocess.run(bootstrap, env=system_env, check=True)
            exe = home / ("DropDrawerCLI/bin/dropdrawer.exe" if windows else ".local/bin/dropdrawer")
            if sys.platform.startswith("linux"):
                exe = home / ".local/share/dropdrawer-cli/bin/dropdrawer"
            skill = home / "codex/skills/dropdrawer-push/SKILL.md"
            self.assertIn(json.dumps(str(exe), ensure_ascii=False), skill.read_text(encoding="utf-8"))
            copies = [home / root / "skills/dropdrawer-push/SKILL.md" for root in [".agents", *roots]]
            for copy in copies:
                self.assertEqual(copy.read_bytes(), skill.read_bytes())
            self.assertFalse((skill.parent / "scripts/dropdrawer.py").exists())
            subprocess.run(bootstrap, env=system_env, check=True)
            stamp = hashlib.sha256(exe.read_bytes()).hexdigest()
            download = next(s.with_suffix("") for s in out.glob("*.sha256") if s.read_text().split()[0] == stamp)
            for command in (["--version"], ["login", "--help"]):
                subprocess.run([exe, *command], cwd=home, env=env, check=True)
            status = subprocess.run([exe, "status", "--json"], cwd=home, env=env, capture_output=True)
            self.assertEqual((status.returncode, json.loads(status.stderr)["error"]["code"]), (4, "auth_required"))
            signed = home / "dropdrawer-cli/session.json"
            signed.parent.mkdir(exist_ok=True)
            signed.write_bytes(b"existing user session")
            subprocess.run([download, "install", "--uninstall"], env=env, check=True)
            self.assertEqual(signed.read_bytes(), b"existing user session")
            self.assertFalse(exe.exists())
            self.assertFalse(skill.exists())
            self.assertFalse(any(copy.exists() for copy in copies))

            # Upgrade the previous script-based install without losing its session.
            subprocess.run([sys.executable, ROOT / "scripts/install_cli.py"], env=system_env,
                           check=True)
            subprocess.run(bootstrap, env=system_env, check=True)
            subprocess.run([exe, "--version"], env=env, check=True)
            self.assertEqual(signed.read_bytes(), b"existing user session")

            bad = home / "bad download"
            bad.mkdir()
            shutil.copy2(out / "DropDrawer-CLI.zip", bad)
            (bad / "SHA256SUMS.txt").write_text("0" * 64 + "  DropDrawer-CLI.zip")
            failed = subprocess.run([*bootstrap[:-1], str(bad)], env=system_env, capture_output=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertEqual(hashlib.sha256(exe.read_bytes()).hexdigest(), stamp)


if __name__ == "__main__":
    unittest.main()
