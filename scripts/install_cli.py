#!/usr/bin/env python3
"""Install the CLI and its companion Skill for the current user from this checkout."""
import argparse
import os
from pathlib import Path
import shutil
import sys
import tempfile


def install_file(target, data, mode):
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, staging = tempfile.mkstemp(dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(staging, mode)
        os.replace(staging, target)
    finally:
        Path(staging).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skill-dir", type=Path, help="Agent's skills directory (default: Codex)")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    windows = os.name == "nt"
    bin_dir = (Path(os.environ["LOCALAPPDATA"]) / "DropDrawerCLI/bin" if windows
               else Path.home() / ".local/bin")
    skill_dir = args.skill_dir or Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "skills"
    skill = repo / "skills/dropdrawer-push/SKILL.md"
    cli = repo / "cli/dropdrawer.py"
    exe = bin_dir / ("dropdrawer.cmd" if windows else "dropdrawer")
    files = [(bin_dir / "dropdrawer.py" if windows else exe, cli.read_bytes(), 0o755,
              b"Upload an explicit local file to a DropDrawer account."),
             (skill_dir / "dropdrawer-push/SKILL.md", skill.read_bytes(), 0o644, b"name: dropdrawer-push\n")]
    if windows:
        launcher = ('@rem DropDrawer CLI launcher\r\n@echo off\r\n"'
                    + sys.executable.replace("%", "%%") + '" "%~dp0dropdrawer.py" %*\r\n')
        files.append((exe, launcher.encode("mbcs"), 0o755, b"@rem DropDrawer CLI launcher"))
    for target, _, _, marker in files:
        if target.is_symlink() or (target.exists() and marker not in target.read_bytes()):
            sys.exit(f"Another file already uses {target}. Move it before installing.")
    for target, data, mode, _ in files:
        install_file(target, data, mode)
    print(f"CLI: {exe}\nSkill: {files[1][0]}\nRestart your agent to discover the Skill.")
    if shutil.which("dropdrawer") != str(exe):
        print(f"Use the CLI's full path or add {bin_dir} to PATH.")


if __name__ == "__main__":
    if sys.version_info < (3, 9):
        sys.exit("DropDrawer CLI requires Python 3.9 or later.")
    main()
