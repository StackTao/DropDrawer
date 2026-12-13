"""Build a host-specific, self-contained CLI and a transport checksum."""
import hashlib
import platform
from pathlib import Path
import shutil
import subprocess
import sys

from bundle_cli import bundle

ROOT = Path(__file__).resolve().parents[1]
out = ROOT / "dist/cli"
work = ROOT / "target/cli-package"
system = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}[platform.system()]
arch = {"amd64": "x64", "x86_64": "x64", "aarch64": "arm64", "arm64": "arm64"}[platform.machine().lower()]
name = f"dropdrawer-{system}-{arch}"
skill = ROOT / "skills/dropdrawer-push"
work.mkdir(parents=True, exist_ok=True)
subprocess.run([sys.executable, "-m", "PyInstaller", "--noconfirm", "--onefile", "--noupx",
                "--hidden-import", "dropdrawer_mcp", "--hidden-import", "install_cli",
                "--name", name, "--workpath", str(work / "work"), "--specpath", str(work),
                "--distpath", str(out), "--paths", str(ROOT / "scripts"),
                "--add-data", f"{skill / 'SKILL.md'}:.", str(skill / "scripts/dropdrawer.py")], check=True)
exe = out / (name + (".exe" if system == "windows" else ""))
exe.with_name(exe.name + ".sha256").write_text(
    hashlib.sha256(exe.read_bytes()).hexdigest() + "  " + exe.name + "\n", encoding="ascii")
bootstrap = "install-cli.ps1" if system == "windows" else "install-cli.sh"
shutil.copy2(ROOT / "scripts" / bootstrap, out / bootstrap)
# Test the same archive and manifest format used by the combined public release.
archive = bundle(out, [exe])
(out / "SHA256SUMS.txt").write_text(
    hashlib.sha256(archive.read_bytes()).hexdigest() + "  " + archive.name + "\n", encoding="ascii")
print(exe)
