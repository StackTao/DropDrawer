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


def skill_folders(override):
    if override:
        return [(override.expanduser() / "dropdrawer-push").resolve()]

    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config")
    roots = [home / ".agents"]
    for env, default in [
        ("CODEX_HOME", home / ".codex"),
        ("CLAUDE_CONFIG_DIR", home / ".claude"),
        ("OPENCODE_CONFIG_DIR", config / "opencode"),
    ]:
        custom = os.environ.get(env)
        if custom:
            roots.append(Path(custom))
        if default.is_dir():
            roots.append(default)
    for name in (".cursor", ".gemini", ".copilot"):
        if (home / name).is_dir():
            roots.append(home / name)
    # Skill managers often link native directories to the shared installation.
    return list(dict.fromkeys((root / "skills/dropdrawer-push").resolve() for root in roots))


def mcp_changes(exe, packaged, uninstall):
    home = Path.home()
    if sys.platform == "darwin":
        config = home / "Library/Application Support"
    elif os.name == "nt":
        config = Path(os.environ.get("APPDATA") or home / "AppData/Roaming")
    else:
        config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config")
    entry = {"command": str(exe), "args": ["mcp"]}
    if os.name == "nt" and not packaged:
        entry = {"command": sys.executable, "args": [str(exe.with_suffix(".py")), "mcp"]}
    for path in (home / ".cursor/mcp.json", config / "Claude/claude_desktop_config.json"):
        if not path.parent.is_dir() or path.is_symlink() or (path.exists() and not path.is_file()):
            continue
        old = path.read_bytes() if path.exists() else None
        try:
            obj = json.loads(old) if old is not None else {}
        except (ValueError, UnicodeError):
            continue
        if not isinstance(obj, dict):
            continue
        servers = obj.setdefault("mcpServers", {})
        if not isinstance(servers, dict):
            continue
        if uninstall:
            if servers.get("dropdrawer") != entry:
                continue
            del servers["dropdrawer"]
        elif "dropdrawer" in servers:
            continue
        else:
            servers["dropdrawer"] = entry
        mode = path.stat().st_mode & 0o777 if old is not None else 0o600
        data = (json.dumps(obj, indent=2, ensure_ascii=False) + "\n").encode()
        yield path, data, mode, old, mode


def main(argv=None, *, packaged=False):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--uninstall", action="store_true", help=t("移除工具和 Skill，保留登录会话", "Remove CLI and Skill, keeping the saved session"))
    parser.add_argument("--skill-dir", type=Path, help=t("仅安装到指定技能目录（默认自动识别）", "Use only this skills directory instead of auto-detection"))
    args = parser.parse_args(argv)
    repo = Path(__file__).resolve().parents[1]
    windows = os.name == "nt"
    bin_dir = (Path(os.environ["LOCALAPPDATA"]) / "DropDrawerCLI/bin" if windows
               else Path.home() / ".local/bin")
    if sys.platform.startswith("linux"):
        # The Linux desktop launcher already owns ~/.local/bin/dropdrawer.
        bin_dir = Path.home() / ".local/share/dropdrawer-cli/bin"
    folders = skill_folders(args.skill_dir)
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
    files = []
    cli_marker = b"Upload an explicit local file to a DropDrawer account."
    mcp_marker = b"A Model Context Protocol server (stdio) for the user's own DropDrawer."
    desktop_marker = b"Use the desktop helper installed with this app."
    keep_cli = args.uninstall and args.skill_dir and any(
        other not in folders and (other / "SKILL.md").is_file()
        and (other / "SKILL.md").read_bytes().replace(b"\r\n", b"\n") == markdown
        for other in skill_folders(None)
    )
    for folder in folders:
        target = folder / "SKILL.md"
        if args.uninstall and target.is_file() and desktop_marker in target.read_bytes():
            continue
        files.append((target, markdown, 0o644, b"name: dropdrawer-push\n"))
    if packaged:
        data = Path(sys.executable).read_bytes()
        stamp = bin_dir / ".dropdrawer-cli.sha256"
        prefix = b"DropDrawer CLI SHA-256 "
        recorded = stamp.read_bytes() if stamp.is_file() else b""
        files += [(exe, data, 0o755, None),
                  (stamp, prefix + hashlib.sha256(data).hexdigest().encode() + b"\n", 0o644, prefix)]
    else:
        data = cli.read_bytes()
        files.append((bin_dir / "dropdrawer.py" if windows else exe, data, 0o755, cli_marker))
        # The MCP server module is imported from beside the script that runs it.
        mcp = cli.with_name("dropdrawer_mcp.py").read_bytes()
        files.append((bin_dir / "dropdrawer_mcp.py", mcp, 0o644, mcp_marker))
        for folder in folders:
            files.append((folder / "scripts/dropdrawer.py", data, 0o644, cli_marker))
            files.append((folder / "scripts/dropdrawer_mcp.py", mcp, 0o644, mcp_marker))
    if windows and (not packaged or (bin_dir / "dropdrawer.cmd").exists()):
        launcher = ('@rem DropDrawer CLI launcher\r\n@echo off\r\n' +
                    ('"%~dp0dropdrawer.exe"' if packaged else
                     '"' + sys.executable.replace("%", "%%") + '" "%~dp0dropdrawer.py"') + ' %*\r\n')
        files.append((bin_dir / "dropdrawer.cmd", launcher.encode("mbcs"), 0o755, b"@rem DropDrawer CLI launcher"))
    if keep_cli:
        files = [entry for entry in files if entry[0].parent != bin_dir]
    changes = []
    for target, data, mode, marker in files:
        if target.is_symlink() or (target.exists() and not target.is_file()):
            sys.exit(t(f"请先移走冲突的路径 {target}", f"Move the conflicting path first: {target}"))
        old = target.read_bytes() if target.exists() else None
        if target.name == "SKILL.md" and old is not None and not old.replace(b"\r\n", b"\n").startswith((
            b"---\nname: dropdrawer-push\ndescription: Push an explicitly requested local artifact to the user's private DropDrawer",
            b"---\nname: dropdrawer-push\ndescription: Send a local file the user requests to their private DropDrawer",
        )):
            sys.exit(t(f"请先移走同名文件 {target}", f"Move the unrelated file first: {target}"))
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
            changes.append((target, None if args.uninstall else data, mode, old, old_mode))
    if not args.skill_dir:
        changes.extend(mcp_changes(exe, packaged, args.uninstall))
    applied = []
    try:
        for target, data, mode, old, old_mode in changes:
            if data is None:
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
        if keep_cli:
            print(t("已移除指定 Skill，其他 Skill 仍需使用 CLI。", "Removed the selected Skill. Other Skills still use the CLI."))
            return
        print(t("CLI 和 Skill 已移除。", "CLI and Skill removed."))
        return
    print(f"CLI: {exe}")
    for folder in folders:
        print(f"Skill: {folder / 'SKILL.md'}")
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
