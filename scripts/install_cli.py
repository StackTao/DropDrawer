#!/usr/bin/env python3
"""Install the CLI and its companion Skill for the current user from this checkout."""
import argparse
import hashlib
import json
import locale
import os
from pathlib import Path
import shlex
import shutil
import sys
import tempfile


def t(zh, en):
    lang = os.environ.get("LC_ALL") or os.environ.get("LC_MESSAGES") or locale.getlocale()[0] or ""
    return zh if lang.lower().startswith("zh") else en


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


def main(argv=None, *, packaged=False):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--uninstall", action="store_true", help=t("移除工具和 Skill，保留登录会话", "Remove CLI and Skill, keeping the saved session"))
    parser.add_argument("--skill-dir", type=Path, help="Agent's skills directory (default: Codex)")
    args = parser.parse_args(argv)
    repo = Path(__file__).resolve().parents[1]
    windows = os.name == "nt"
    bin_dir = (Path(os.environ["LOCALAPPDATA"]) / "DropDrawerCLI/bin" if windows
               else Path.home() / ".local/bin")
    if sys.platform.startswith("linux"):
        # The Linux desktop launcher already owns ~/.local/bin/dropdrawer.
        bin_dir = Path.home() / ".local/share/dropdrawer-cli/bin"
    skill_dir = args.skill_dir.expanduser().absolute() if args.skill_dir else Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "skills"
    shared = Path.home() / ".agents/skills"
    if (packaged and not args.skill_dir and not (skill_dir / "dropdrawer-push/SKILL.md").exists()
            and (shared / "dropdrawer-push/SKILL.md").is_file()):
        skill_dir = shared
    skill = repo / "skills/dropdrawer-push/SKILL.md"
    cli = skill.parent / "scripts/dropdrawer.py"
    exe_name = ("dropdrawer.exe" if packaged else "dropdrawer.cmd") if windows else "dropdrawer"
    exe = bin_dir / exe_name
    if packaged:
        skill = Path(sys._MEIPASS) / "SKILL.md"
    markdown = skill.read_text(encoding="utf-8").replace(
        "<!-- installed-executable -->",
        "The installed executable's absolute path (JSON string) is " + json.dumps(str(exe), ensure_ascii=False) + ".",
    ).encode()
    skill_target = skill_dir / "dropdrawer-push/SKILL.md"
    files = [(skill_target, markdown, 0o644, b"name: dropdrawer-push\n")]
    cli_marker = b"Upload an explicit local file to a DropDrawer account."
    if packaged:
        data = Path(sys.executable).read_bytes()
        stamp = bin_dir / ".dropdrawer-cli.sha256"
        prefix = b"DropDrawer CLI SHA-256 "
        recorded = stamp.read_bytes() if stamp.is_file() else b""
        files += [(exe, data, 0o755, None),
                  (stamp, prefix + hashlib.sha256(data).hexdigest().encode() + b"\n", 0o644, prefix)]
    else:
        data = cli.read_bytes()
        files += [(bin_dir / "dropdrawer.py" if windows else exe, data, 0o755, cli_marker),
                  (skill_target.parent / "scripts/dropdrawer.py", data, 0o644, cli_marker)]
    if windows and (not packaged or (bin_dir / "dropdrawer.cmd").exists()):
        launcher = ('@rem DropDrawer CLI launcher\r\n@echo off\r\n' +
                    ('"%~dp0dropdrawer.exe"' if packaged else
                     '"' + sys.executable.replace("%", "%%") + '" "%~dp0dropdrawer.py"') + ' %*\r\n')
        files.append((bin_dir / "dropdrawer.cmd", launcher.encode("mbcs"), 0o755, b"@rem DropDrawer CLI launcher"))
    changes = []
    for target, data, mode, marker in files:
        if target.is_symlink() or (target.exists() and not target.is_file()):
            sys.exit(t(f"请先移走冲突的路径 {target}", f"Move the conflicting path first: {target}"))
        old = target.read_bytes() if target.exists() else None
        if marker is None and old is not None:
            # Upgrade only our recorded executable or an earlier DropDrawer script.
            owned = recorded == prefix + hashlib.sha256(old).hexdigest().encode() + b"\n"
            if not (owned or old == data or (old.startswith(b"#!") and cli_marker in old[:512])):
                sys.exit(t(f"请先移走同名文件 {target}", f"Move the unrelated file first: {target}"))
        elif old is not None and marker not in old.replace(b"\r\n", b"\n"):
            sys.exit(t(f"请先移走同名文件 {target}", f"Move the unrelated file first: {target}"))
        if args.uninstall and old is not None and old != data:
            sys.exit(t(f"文件内容与此版本不同，请手动处理 {target}", f"File differs from this checkout; review it manually: {target}"))
        old_mode = target.stat().st_mode & 0o777 if old is not None else None
        if args.uninstall:
            changed = old is not None
        else:
            changed = old != data or (not windows and old_mode != mode)
        if changed:
            changes.append((target, data, mode, old, old_mode))
    applied = []
    try:
        for target, data, mode, old, old_mode in changes:
            if args.uninstall:
                target.unlink()
            else:
                install_file(target, data, mode)
            applied.append((target, old, old_mode))
    except OSError:
        for target, old, old_mode in reversed(applied):
            if old is None:
                target.unlink(missing_ok=True)
            else:
                install_file(target, old, old_mode)
        raise
    if args.uninstall:
        print(t("CLI 和 Skill 已移除。", "CLI and Skill removed."))
        return
    print(f"CLI: {exe}\nSkill: {skill_target}")
    on_path = shutil.which("dropdrawer")
    if on_path and os.path.samefile(on_path, exe):
        command = "dropdrawer"
    elif windows:
        command = "& '" + str(exe).replace("'", "''") + "'"
    else:
        command = shlex.quote(str(exe))
    print(t("在终端登录，然后重启 AI 工具以加载 Skill：", "Sign in, then restart your agent to load the Skill:"))
    print(f"  {command} login\n  {command} status")
    if command != "dropdrawer":
        print(t(f"要直接使用 dropdrawer 命令，请将 {bin_dir} 放在 PATH 前面。",
                f"To use the short command, put {bin_dir} first in PATH."))


if __name__ == "__main__":
    if sys.version_info < (3, 9):
        sys.exit("DropDrawer CLI requires Python 3.9 or later.")
    try:
        main()
    except OSError as exc:
        sys.exit(str(exc))
