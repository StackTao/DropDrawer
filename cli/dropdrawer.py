#!/usr/bin/env python3
"""Upload an explicit local file to a DropDrawer account."""
import argparse
import getpass
import hashlib
import http.client
import json
import locale
import mimetypes
import os
from pathlib import Path
import platform
import re
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import time
from urllib import error, parse, request
import uuid

VERSION = "0.1.21"
DEFAULT_SERVER = "https://drop.stacktao.cn"


def t(zh, en):
    language = os.environ.get("LC_ALL") or os.environ.get("LC_MESSAGES") or locale.getlocale()[0] or ""
    return zh if language.lower().startswith("zh") else en


class Failure(Exception):
    pass


def server_url(value):
    u = parse.urlsplit(value)
    loopback = u.hostname in ("localhost", "127.0.0.1", "::1")
    if (not u.hostname or u.username is not None or u.query or u.fragment
            or (u.scheme != "https" and not (u.scheme == "http" and loopback))):
        raise Failure(t("请输入 HTTPS 服务地址（本机回环地址也支持 HTTP）。", "Use an HTTPS server URL (HTTP is supported on localhost)."))
    return value.rstrip("/")


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None  # Never forward a session token or file to a redirected origin.


def http_client():
    tls = ssl.create_default_context()
    # python.org macOS installs may have no OpenSSL CA bundle of their own.
    if (sys.platform == "darwin" and not tls.get_ca_certs() and Path("/etc/ssl/cert.pem").is_file()
            and not os.environ.get("SSL_CERT_FILE") and not os.environ.get("SSL_CERT_DIR")):
        tls.load_verify_locations("/etc/ssl/cert.pem")
    return request.build_opener(NoRedirect(), request.HTTPSHandler(context=tls))


HTTP = http_client()


def api(server, method, path, *, token=None, payload=None, stream=None, headers=None):
    h = {"Accept": "application/json", "Accept-Language": "en", **(headers or {})}
    body = stream
    if token:
        h["Authorization"] = "Bearer " + token
    if payload is not None:
        body = json.dumps(payload).encode()
        h["Content-Type"] = "application/json"
    req = request.Request(server + path, method=method, data=body, headers=h)
    try:
        with HTTP.open(req, timeout=180) as res:
            return json.load(res)
    except error.HTTPError as exc:
        if exc.code == 401:
            raise Failure(t("会话已失效或凭据未通过验证，请运行 dropdrawer login。", "Session expired or credentials rejected. Run dropdrawer login.")) from None
        # Storage errors may include provider URLs. Keep credentials out of agent logs.
        raise Failure(f"{method} {path.split('?')[0]} returned HTTP {exc.code}: {exc.reason}") from None


def session_path():
    if os.name == "nt":
        root = Path(os.environ["LOCALAPPDATA"])
    else:
        root = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return root / "dropdrawer-cli" / "session.json"


def windows_token(value, *, protect):
    # Windows DPAPI, scoped to the current user. Only ciphertext is written to disk.
    powershell = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
    script = ("ConvertFrom-SecureString (ConvertTo-SecureString ([Console]::In.ReadToEnd()) -AsPlainText -Force)"
              if protect else
              "([Net.NetworkCredential]::new('', (ConvertTo-SecureString ([Console]::In.ReadToEnd())))).Password")
    result = subprocess.run([str(powershell), "-NoProfile", "-NonInteractive", "-Command",
                             "$ErrorActionPreference='Stop'; " + script],
                            input=value, text=True, capture_output=True)
    if result.returncode or not result.stdout.strip():
        raise Failure(t("Windows 无法访问当前用户的受保护会话。", "Windows could not access the current user's protected session."))
    return result.stdout.strip()


def read_session():
    path = session_path()
    try:
        with path.open(encoding="utf-8") as f:
            if os.name != "nt" and os.fstat(f.fileno()).st_mode & 0o077:
                raise Failure(t(f"会话文件权限过宽，请将 {path} 设为 600。", f"Session permissions are too broad. Run chmod 600 on {path}."))
            return json.load(f)
    except FileNotFoundError:
        return {}


def save_session(session):
    path = session_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(session, f)
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def login(args):
    server = server_url(args.server)
    if not sys.stdin.isatty():
        raise Failure(t("请在自己的交互式终端中运行登录命令。", "Run login in your own interactive terminal."))
    if args.google:
        start = api(server, "POST", "/api/auth/google/start", payload={})
        url = parse.urlsplit(start["authorization_url"])
        if url.scheme != "https" or url.netloc != "accounts.google.com" or not re.fullmatch(r"[0-9]{8}", start["confirmation_code"]):
            raise Failure(t("服务端返回的 Google 登录信息无效。", "Server returned an invalid Google sign-in prompt."))
        print(t(f'请打开 {url.geturl()}\n确认码：{start["confirmation_code"]}',
                f'Open {url.geturl()}\nConfirmation code: {start["confirmation_code"]}'), file=sys.stderr)
        until = time.monotonic() + start["expires_in"]
        while time.monotonic() < until:
            time.sleep(2)
            auth = api(server, "POST", "/api/auth/google/poll",
                       payload={"state": start["state"], "poll_key": start["poll_key"]})
            if auth is not None:
                break
        else:
            raise Failure(t("登录已过期。", "Sign-in expired."))
    else:
        username = args.username or input(t("用户名：", "Username: ")).strip()
        auth = api(server, "POST", "/api/auth/login",
                   payload={"username": username, "password": getpass.getpass(t("密码：", "Password: "))})
    session = read_session()
    installation = session.get("installation") or str(uuid.uuid4())
    user = auth["user"]
    device_id = str(uuid.uuid5(uuid.UUID(installation), server + "/" + user["id"]))
    token = auth["token"]
    device = api(server, "POST", "/api/devices", token=token, payload={
        "device_id": device_id, "name": f"{socket.gethostname()} (CLI)",
        "platform": {"Darwin": "macos", "Windows": "windows"}.get(platform.system(), "linux"),
        "app_version": VERSION,
    })
    save_session({"installation": installation, "device": device["id"], "server": server,
                  "token": windows_token(token, protect=True) if os.name == "nt" else token})
    print(t(f'已登录 {server}，账号 {user["username"]}。', f'Signed in as {user["username"]} on {server}.'))


def push(args):
    session = read_session()
    if not session.get("token"):
        raise Failure(t("请先运行 dropdrawer login 登录。", "Sign in first with dropdrawer login."))
    server = server_url(session["server"])
    token = windows_token(session["token"], protect=False) if os.name == "nt" else session["token"]
    device = session["device"]
    path = Path(args.file)
    if not path.is_file():
        raise Failure(t(f"请选择一个普通文件：{path}", f"Expected one regular file: {path}"))
    config = api(server, "GET", "/api/client/config?" + parse.urlencode({"device_id": device}), token=token)
    if not config["features"]["cloud_upload_enabled"]:
        raise Failure(t("当前账号未启用云端上传。", "Cloud upload is disabled for this account."))
    # Capture exactly the bytes hashed, even if a build replaces its output during upload.
    with path.open("rb") as src, tempfile.TemporaryFile() as snapshot:
        before = os.fstat(src.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise Failure(t("请选择普通文件。", "Expected a regular file."))
        digest = hashlib.sha256()
        while chunk := src.read(1024 * 1024):
            digest.update(chunk)
            snapshot.write(chunk)
        size = snapshot.tell()
        if size != before.st_size or before.st_mtime_ns != os.fstat(src.fileno()).st_mtime_ns:
            raise Failure(t("读取期间文件发生变化，请在构建结束后重试。", "File changed during reading. Retry after the build finishes."))
        sha = digest.hexdigest()
        key = hashlib.sha256(path.name.encode() + b"\0" + digest.digest()).hexdigest()
        item = api(server, "POST", "/api/drawer/items", token=token, headers={"Idempotency-Key": key},
                   payload={"device_id": device, "kind": "file", "name": path.name, "size": size,
                            "transfer_mode": "cloud_cached", "mime_type": mimetypes.guess_type(path.name)[0]})
        item_id = str(uuid.UUID(item["id"]))
        base = "/api/drawer/items/" + item_id
        if not item["cloud_ready"]:
            snapshot.seek(0)
            item = api(server, "PUT", base + "/upload", token=token, stream=snapshot,
                       headers={"Content-Type": "application/octet-stream", "Content-Length": str(size)})
    plan = api(server, "GET", base + "/download-plan", token=token)
    cloud = plan.get("cloud") or {}
    if not (item["id"] == item_id and item["cloud_ready"] and item["size"] == size
            and plan["item_id"] == item_id and cloud.get("url") and cloud.get("content_sha256") == sha):
        raise Failure(t(f"无法确认条目 {item_id} 的可下载副本及 SHA-256。",
                        f"Could not confirm a downloadable copy with matching SHA-256 for {item_id}."))
    receipt = {"item_id": item_id, "name": path.name, "size": size, "sha256": sha, "cloud_ready": True}
    print(json.dumps(receipt, ensure_ascii=False) if args.json else t(f"抽屉文件可下载：{path.name}（{size} 字节），{item_id}",
          f"Ready in your drawer: {path.name} ({size} bytes), {item_id}"))


def main():
    parser = argparse.ArgumentParser(prog="dropdrawer", description=t("推送指定文件到自己的 DropDrawer 抽屉。", __doc__))
    parser.add_argument("--version", action="version", version="%(prog)s " + VERSION)
    commands = parser.add_subparsers(dest="command", required=True)
    signin = commands.add_parser("login", help=t("登录并注册此 CLI 设备", "Sign in and register this CLI device"))
    signin.add_argument("--server", default=DEFAULT_SERVER)
    group = signin.add_mutually_exclusive_group()
    group.add_argument("--username")
    group.add_argument("--google", action="store_true")
    send = commands.add_parser("push", help=t("推送一个文件到自己的抽屉", "Upload one file to your own drawer"))
    send.add_argument("file")
    send.add_argument("--json", action="store_true", help=t("输出机器可读的投递回执", "Print a machine-readable receipt"))
    commands.add_parser("logout", help=t("清除本地保存的登录会话", "Forget the saved local session"))
    args = parser.parse_args()
    if args.command == "login":
        login(args)
    elif args.command == "push":
        push(args)
    else:
        session = read_session()
        if session:
            save_session({"installation": session["installation"]})
        print(t("已清除本地登录会话。", "Signed out locally."))


if __name__ == "__main__":
    try:
        main()
    except (Failure, OSError, ValueError, KeyError, http.client.HTTPException) as exc:
        sys.exit(f"dropdrawer: {exc}")
    except KeyboardInterrupt:
        sys.exit(130)
