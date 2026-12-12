#!/usr/bin/env python3
"""Upload an explicit local file to a DropDrawer account."""
import argparse
import contextlib
from datetime import datetime
import errno
import getpass
import hashlib
import hmac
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
import sys
import tempfile
import time
from urllib import error, parse, request
import uuid
import webbrowser

VERSION = "0.1.26"
DEFAULT_SERVER = "https://drop.stacktao.cn"


def t(zh, en):
    language = os.environ.get("LC_ALL") or os.environ.get("LC_MESSAGES") or locale.getlocale()[0] or ""
    return zh if language.lower().startswith("zh") else en


class Failure(Exception):
    def __init__(self, message, code="failed", *, retryable=False):
        super().__init__(message)
        self.code = code
        self.retryable = retryable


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
    # A packaged interpreter's build-time CA path may not exist on the user's machine.
    if not tls.get_ca_certs() and not os.environ.get("SSL_CERT_FILE") and not os.environ.get("SSL_CERT_DIR"):
        for system_ca in ("/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt"):
            if os.name != "nt" and Path(system_ca).is_file():
                tls.load_verify_locations(system_ca)
                break
    return request.build_opener(NoRedirect(), request.HTTPSHandler(context=tls))


HTTP = http_client()


def api(server, method, path, *, token=None, payload=None, stream=None, headers=None):
    h = {"Accept": "application/json", "Accept-Language": t("zh", "en"), **(headers or {})}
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
        status = exc.code
        exc.close()
        if status == 401:
            if path == "/api/auth/login":
                raise Failure(t("用户名或密码不正确，请重新登录。", "Username or password was rejected. Try signing in again."), "auth_required") from None
            raise Failure(t("登录信息无效，请运行 dropdrawer login。", "Credentials rejected. Run dropdrawer login."), "auth_required") from None
        if status == 403:
            raise Failure(t("账号或存储策略禁止此操作。", "Your account or storage policy forbids this operation."), "forbidden") from None
        if status == 413:
            raise Failure(t("文件超过服务端大小限制。", "File exceeds the server size limit."), "too_large") from None
        if status == 426:
            raise Failure(t("服务器要求更新版本，请更新 CLI 后重试。", "This server requires a newer CLI. Update and retry."), "upgrade_required") from None
        if status == 429:
            raise Failure(t("请求过于频繁，请稍后再试。", "Rate limited. Try again later."), "rate_limited") from None
        raise Failure(f"{method} {path.split('?')[0]}: HTTP {status}", "http_error",
                      retryable=status in (408, 502, 503, 504)) from None
    except (error.URLError, TimeoutError, ConnectionError, http.client.IncompleteRead) as exc:
        cause = getattr(exc, "reason", exc)
        if isinstance(cause, ssl.SSLError):
            raise Failure(t("TLS 连接失败，请检查服务器证书和本机信任设置。",
                            "TLS failed. Check the server certificate and local trust settings."), "tls_error") from None
        raise Failure(t("连接中断，请检查网络和服务器地址。", "Connection failed. Check the network and server address."),
                      "network_error", retryable=True) from None


def session_path():
    if os.name == "nt":
        root = Path(os.environ["LOCALAPPDATA"])
    else:
        root = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return root / "dropdrawer-cli" / "session.json"


def windows_token(value, *, protect):
    import ctypes
    from ctypes import wintypes

    class Blob(ctypes.Structure):
        _fields_ = [("size", wintypes.DWORD), ("data", ctypes.c_void_p)]

    # Keep the hex DPAPI blob and UTF-16LE format used by ConvertFrom-SecureString.
    try:
        data = value.encode("utf-16-le") if protect else bytes.fromhex(value)
        buffer = ctypes.create_string_buffer(data)
        source = Blob(len(data), ctypes.cast(buffer, ctypes.c_void_p))
        result = Blob()
        crypt = ctypes.windll.crypt32
        convert = crypt.CryptProtectData if protect else crypt.CryptUnprotectData
        if not convert(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(result)):
            raise ctypes.WinError()
        try:
            output = ctypes.string_at(result.data, result.size)
            return output.hex() if protect else output.decode("utf-16-le")
        finally:
            ctypes.windll.kernel32.LocalFree(ctypes.c_void_p(result.data))
    except (OSError, ValueError):
        raise Failure(t("Windows 无法访问当前用户的受保护会话。", "Windows could not access the current user's protected session.")) from None


def read_session():
    path = session_path()
    try:
        with path.open(encoding="utf-8") as f:
            if os.name != "nt" and os.fstat(f.fileno()).st_mode & 0o077:
                raise Failure(t(f"会话文件权限过宽，请将 {path} 设为 600。", f"Session permissions are too broad. Run chmod 600 on {path}."))
            try:
                session = json.load(f)
                if not isinstance(session, dict):
                    raise ValueError
                uuid.UUID(session["installation"])
                if "token" in session:
                    if not isinstance(session["token"], str) or not isinstance(session["server"], str):
                        raise ValueError
                    uuid.UUID(session["device"])
                return session
            except (ValueError, AttributeError, KeyError, TypeError):
                raise Failure(t(f"会话文件损坏。请移走 {path} 后重新登录。",
                                f"Invalid session file. Move {path} aside, then run dropdrawer login."), "invalid_session") from None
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
    if not sys.stdin.isatty():
        raise Failure(t("请在自己的交互式终端中运行登录命令。", "Run login in your own interactive terminal."), "auth_required")
    session = read_session()
    server = server_url(args.server or session.get("server") or DEFAULT_SERVER)
    print(t(f"登录服务器：{server}", f"Signing in to {server}"), file=sys.stderr)
    methods = api(server, "GET", "/api/auth/config")
    google = any(p["id"] == "google" and p["enabled"] for p in methods["providers"])
    password = methods["password_login_enabled"]
    use_google = args.google or (not password and not args.username)
    if google and password and not args.google and not args.username:
        while True:
            choice = input(t("登录方式 [1 密码 / 2 Google]（默认 1）：",
                             "Sign-in method [1 password / 2 Google] (default 1): ")).strip() or "1"
            if choice in ("1", "2"):
                break
            print(t("请选择 1 或 2。", "Choose 1 or 2."), file=sys.stderr)
        use_google = choice == "2"
    if (use_google and not google) or (not use_google and not password):
        raise Failure(t("服务器未启用此登录方式。", "The server has not enabled this sign-in method."), "method_unavailable")
    if use_google:
        start = api(server, "POST", "/api/auth/google/start", payload={})
        url = parse.urlsplit(start["authorization_url"])
        if url.scheme != "https" or url.netloc != "accounts.google.com" or not re.fullmatch(r"[0-9]{8}", start["confirmation_code"]):
            raise Failure(t("服务端返回的 Google 登录信息无效。", "Server returned an invalid Google sign-in prompt."))
        print(t(f'请打开 {url.geturl()}\n确认码：{start["confirmation_code"]}',
                f'Open {url.geturl()}\nConfirmation code: {start["confirmation_code"]}'), file=sys.stderr)
        if not args.no_browser:
            try:
                webbrowser.open(url.geturl())
            except (OSError, webbrowser.Error):
                pass  # The terminal also shows the URL for headless sessions.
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


def active_session():
    session = read_session()
    if not session.get("token"):
        raise Failure(t("请先运行 dropdrawer login 登录。", "Sign in first with dropdrawer login."), "auth_required")
    token = windows_token(session["token"], protect=False) if os.name == "nt" else session["token"]
    return server_url(session["server"]), token, session["device"]


def device_config(server, token, device):
    return api(server, "GET", "/api/client/config?" + parse.urlencode({"device_id": device}), token=token)


def desktop_config(args):
    if getattr(args, "standalone", False):
        return None
    try:
        with session_path().with_name("desktop.json").open(encoding="utf-8") as f:
            if os.name != "nt" and os.fstat(f.fileno()).st_mode & 0o077:
                raise Failure(t("桌面连接文件权限异常，请重新启用 AI 文件投递。", "Enable AI file delivery again to reset the desktop connection."), "desktop_unavailable")
            cfg = json.load(f)
            if (not isinstance(cfg, dict) or not isinstance(cfg.get("port"), int)
                    or not 0 < cfg["port"] <= 65535
                    or not all(isinstance(cfg.get(k), str) and re.fullmatch(r"[A-Za-z0-9_-]{43}=", cfg[k])
                               for k in ("key", "proof"))):
                raise ValueError("invalid desktop endpoint")
            return cfg
    except FileNotFoundError:
        return None


def desktop_error(code, *, retryable=False):
    messages = {
        "desktop_login": ("请登录本机 DropDrawer 桌面端。", "Sign in to the DropDrawer desktop app."),
        "account_changed": ("桌面账号已变更，请核对账号后重试。", "The desktop account changed. Check the account before retrying."),
        "forbidden": ("当前账号不允许云端投递。", "Cloud delivery is not allowed for this account."),
        "too_large": ("文件超过限制。", "File exceeds the upload limit."),
        "rate_limited": ("请求过于频繁，请稍后重试。", "Rate limited. Try again later."),
        "upload_failed": ("未能确认云端副本，请检查桌面端及网络。", "Cloud delivery could not be confirmed. Check the desktop app and network."),
        "desktop_unavailable": ("请打开本机 DropDrawer，并在偏好设置中启用 AI 文件投递。", "Open DropDrawer and enable AI file delivery in Preferences."),
    }
    if code not in messages:
        code = "desktop_unavailable"
    return Failure(t(*messages[code]), code, retryable=retryable)


def desktop_request(cfg, *, snapshot=None, payload=None, sha=None, scope=None):
    # Verify the app before sending file bytes, on the very same connection.
    # A stale port can belong to an unrelated process after the app exits.
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", cfg["port"], timeout=5)) as conn:
        try:
            conn.connect()
            conn.auto_open = False
            headers = {"Authorization": "Bearer " + cfg["key"]}
            conn.request("GET", "/status", headers=headers)
            response = conn.getresponse()
            info = json.loads(response.read(65536))
            if response.status != 200:
                raise desktop_error(info.get("error"))
            if not hmac.compare_digest(cfg["proof"], info.pop("proof", "")):
                raise desktop_error("desktop_unavailable")
            if snapshot is None:
                return info
            if info["scope"] != scope:
                raise desktop_error("account_changed")
            if not info["cloud_upload_enabled"]:
                raise desktop_error("forbidden")
            conn.sock.settimeout(180)
            snapshot.seek(0)
            conn.request("POST", "/push?" + parse.urlencode({"name": payload["name"]}), body=snapshot,
                         headers={**headers, "Content-Length": str(payload["size"]), "X-Content-Sha256": sha,
                                  "X-DropDrawer-Scope": scope})
            response = conn.getresponse()
            receipt = json.loads(response.read(65536))
            if response.status != 200:
                raise desktop_error(receipt.get("error"), retryable=response.status in (502, 503, 504))
            if not (receipt.get("cloud_ready") is True and receipt.get("sha256") == sha
                    and receipt.get("size") == payload["size"] and receipt.get("name") == payload["name"]):
                raise desktop_error("upload_failed")
            return receipt
        except (OSError, http.client.HTTPException, ValueError, AttributeError) as exc:
            raise desktop_error("desktop_unavailable" if snapshot is None else "upload_failed", retryable=snapshot is not None) from exc


def status(args):
    cfg = desktop_config(args)
    if cfg is not None:
        info = desktop_request(cfg)
        info.pop("scope")
    else:
        server, token, device = active_session()
        user = api(server, "GET", "/api/auth/me", token=token)
        enabled = device_config(server, token, device)["features"]["cloud_upload_enabled"]
        info = {"server": server, "username": user["username"], "device_id": device, "cloud_upload_enabled": enabled}
    if args.json:
        print(json.dumps(info))
    else:
        print(f'{info["username"]} @ {info["server"]}')
        print(t("云端投递已启用", "Cloud uploads enabled") if info["cloud_upload_enabled"] else t("云端投递已禁用", "Cloud uploads disabled"))


def chunks(file, size, label, interactive):
    done = 0
    next_update = 0
    if interactive:
        print(label, end="", file=sys.stderr, flush=True)
    try:
        while chunk := file.read(1024 * 1024):
            yield chunk
            done += len(chunk)
            now = time.monotonic()
            if interactive and (now >= next_update or done == size):
                print(f"\r{label} {done / max(size, 1):.0%}  {done / 1048576:.1f} / {size / 1048576:.1f} MiB",
                      end="", file=sys.stderr, flush=True)
                next_update = now + 0.3
    finally:
        if interactive:
            print(file=sys.stderr)


def deliver_snapshot(server, token, snapshot, payload, key, sha, interactive):
    size = payload["size"]
    # Reconcile the same item before retransmitting after a lost reply.
    item = api(server, "POST", "/api/drawer/items", token=token,
               headers={"Idempotency-Key": key}, payload=payload)
    item_id = str(uuid.UUID(item["id"]))
    base = "/api/drawer/items/" + item_id
    already_available = item["cloud_ready"]
    if not already_available:
        snapshot.seek(0)
        body = chunks(snapshot, size, t("上传", "Uploading"), interactive)
        try:
            item = api(server, "PUT", base + "/upload", token=token, stream=body,
                       headers={"Content-Type": "application/octet-stream", "Content-Length": str(size)})
        finally:
            body.close()
    if interactive:
        print(t("正在确认云端副本…", "Verifying cloud copy…"), file=sys.stderr)
    plan = api(server, "GET", base + "/download-plan", token=token)
    cloud = plan.get("cloud") or {}
    if not (item["id"] == item_id and item["cloud_ready"] and item["size"] == size
            and plan["item_id"] == item_id and cloud.get("url") and cloud.get("content_sha256") == sha):
        raise Failure(t(f"无法确认条目 {item_id} 的可下载副本及 SHA-256。",
                        f"Could not confirm a downloadable copy with matching SHA-256 for {item_id}."), "unverified")
    return {"item_id": item_id, "name": payload["name"], "size": size, "sha256": sha,
            "cloud_ready": True, "already_available": already_available, "expires_at": item.get("expires_at")}


def push_file(file, *, standalone=False, interactive=False):
    """Upload one regular file; returns (receipt, path, size). Prints only to stderr."""
    cfg = desktop_config(argparse.Namespace(standalone=standalone))
    if cfg is not None:
        info = desktop_request(cfg)
        device = info["device_id"]
        enabled = info["cloud_upload_enabled"]
    else:
        server, token, device = active_session()
        enabled = device_config(server, token, device)["features"]["cloud_upload_enabled"]
    path = Path(file).expanduser()
    if not path.is_file():
        raise Failure(t(f"请选择一个普通文件：{path}", f"Expected one regular file: {path}"), "invalid_file")
    if not enabled:
        raise Failure(t("当前账号未启用云端上传。", "Cloud upload is disabled for this account."), "forbidden")
    # Capture exactly the bytes hashed, even if a build replaces its output during upload.
    with path.open("rb") as src, tempfile.TemporaryFile() as snapshot:
        before = os.fstat(src.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise Failure(t("请选择普通文件。", "Expected a regular file."))
        digest = hashlib.sha256()
        for chunk in chunks(src, before.st_size, t("准备文件", "Preparing file"), interactive):
            digest.update(chunk)
            snapshot.write(chunk)
        size = snapshot.tell()
        if size != before.st_size or before.st_mtime_ns != os.fstat(src.fileno()).st_mtime_ns:
            raise Failure(t("读取期间文件发生变化，请在构建结束后重试。", "File changed during reading. Retry after the build finishes."))
        sha = digest.hexdigest()
        key = hashlib.sha256(path.name.encode() + b"\0" + digest.digest()).hexdigest()
        payload = {"device_id": device, "kind": "file", "name": path.name, "size": size,
                   "transfer_mode": "cloud_cached", "mime_type": mimetypes.guess_type(path.name)[0]}
        for attempt in range(2):
            try:
                if cfg is not None:
                    receipt = desktop_request(cfg, snapshot=snapshot, payload=payload, sha=sha, scope=info["scope"])
                else:
                    receipt = deliver_snapshot(server, token, snapshot, payload, key, sha, interactive)
                break
            except Failure as exc:
                if attempt or not exc.retryable:
                    raise
                if interactive:
                    print(t("连接暂时失败，正在重试同一条目…", "Temporary failure. Retrying the same item…"), file=sys.stderr)
                time.sleep(1)
    return receipt, path, size


def push(args):
    interactive = not args.json and sys.stderr.isatty()
    receipt, path, size = push_file(args.file, standalone=getattr(args, "standalone", False), interactive=interactive)
    if args.json:
        print(json.dumps(receipt))
    else:
        label = (t("抽屉中已有可下载副本", "Already available in your drawer") if receipt["already_available"]
                 else t("已推送到你的抽屉", "Ready in your drawer"))
        print(f"{label}: {path.name} ({size:,} bytes)")
        print(t("同一账号的手机或电脑现在可以下载。", "Download it on any device signed in to this account."))
        if receipt["expires_at"]:
            expires = receipt["expires_at"]
            # Older Python versions accept fewer fractional digits than Chrono emits.
            try:
                iso = re.sub(r"\.\d+(?=Z|[+-]\d\d:\d\d$)", "", expires)
                expires = datetime.fromisoformat(iso.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %H:%M %Z")
            except ValueError:
                pass
            print(t("有效期至", "Expires") + " " + expires)


def main():
    parser = argparse.ArgumentParser(prog="dropdrawer", description=t("推送指定文件到自己的 DropDrawer 抽屉。", __doc__),
                                     formatter_class=argparse.RawDescriptionHelpFormatter,
                                     epilog='dropdrawer login\ndropdrawer status\ndropdrawer push -- "./build/My App.apk"\ndropdrawer mcp --print-config')
    parser.add_argument("--version", action="version", version="%(prog)s " + VERSION)
    commands = parser.add_subparsers(dest="command")
    if getattr(sys, "frozen", False):
        setup = commands.add_parser("install", help=t("安装 CLI 和 Skill", "Install the CLI and skill"))
        setup.add_argument("--skill-dir", type=Path)
        setup.add_argument("--uninstall", action="store_true")
    signin = commands.add_parser("login", help=t("登录并注册此 CLI 设备", "Sign in and register this CLI device"))
    signin.add_argument("--server", help=t("官方或自托管服务地址", "Official or self-hosted server URL"))
    signin.add_argument("--no-browser", action="store_true", help=t("仅显示 Google 登录链接", "Print the Google sign-in URL without opening it"))
    group = signin.add_mutually_exclusive_group()
    group.add_argument("--username", help=t("使用指定账号进行密码登录", "Sign in with this username and a password"))
    group.add_argument("--google", action="store_true", help=t("通过浏览器完成 Google 登录", "Sign in with Google in a browser"))
    info = commands.add_parser("status", help=t("检查当前账号、服务器和投递权限", "Check account, server and upload access"))
    info.add_argument("--json", action="store_true", help=t("输出机器可读的账号状态", "Print machine-readable account status"))
    send = commands.add_parser("push", help=t("推送一个文件到自己的抽屉", "Upload one file to your own drawer"))
    send.add_argument("file", help=t("要投递的本地文件路径", "Path to the local file to deliver"))
    send.add_argument("--json", action="store_true", help=t("输出机器可读的投递回执", "Print a machine-readable receipt"))
    for command in (info, send):
        command.add_argument("--standalone", action="store_true", help=t("使用独立 CLI 账号", "Use the standalone CLI account"))
    server = commands.add_parser("mcp", help=t("作为 MCP 服务运行（stdio），供 AI 工具调用", "Run as an MCP server over stdio for AI tools"))
    server.add_argument("--print-config", action="store_true",
                        help=t("输出 AI 工具的 mcpServers 配置", "Print the mcpServers entry for AI tools"))
    commands.add_parser("logout", help=t("清除本地保存的登录会话", "Forget the saved local session"))
    args = parser.parse_args()
    if not args.command:
        parser.print_help()
        return 0
    try:
        if args.command == "install":
            from install_cli import main as install_cli
            install_cli(sys.argv[2:], packaged=True)
        elif args.command == "login":
            login(args)
        elif args.command == "push":
            push(args)
        elif args.command == "status":
            status(args)
        elif args.command == "mcp":
            # Installed copies have no .py name, so the module sits beside the script.
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            import dropdrawer_mcp
            if args.print_config:
                argv = [sys.executable] if getattr(sys, "frozen", False) else [sys.executable, str(Path(__file__).resolve())]
                print(json.dumps(dropdrawer_mcp.client_config(argv), indent=2))
            else:
                dropdrawer_mcp.serve(dropdrawer_mcp.AccountBackend(sys.modules[__name__]))
        else:
            session = read_session()
            if session:
                save_session({k: session[k] for k in ("installation", "server") if k in session})
            print(t("已清除本地登录会话。", "Signed out locally."))
        return 0
    except Failure as exc:
        failure = exc
    except KeyboardInterrupt:
        failure = Failure(t("操作已取消。", "Cancelled."), "cancelled")
    except EOFError:
        failure = Failure(t("输入已结束，登录已取消。", "Input closed. Sign-in cancelled."), "cancelled")
    except OSError as exc:
        if exc.errno == errno.ENOSPC:
            failure = Failure(t("临时目录空间不足，请释放空间后重试。", "Free space in the temporary directory and retry."), "disk_full")
        else:
            failure = Failure(str(exc), "io_error")
    except (ValueError, KeyError, TypeError, http.client.HTTPException):
        failure = Failure(t("无法读取会话或服务端响应，请检查服务地址和 CLI 版本。",
                            "Invalid session or server response. Check the server URL and CLI version."), "invalid_data")
    if getattr(args, "json", False):
        print(json.dumps({"error": {"code": failure.code, "message": str(failure),
                                    "retryable": failure.retryable}}), file=sys.stderr)
    else:
        print(f"dropdrawer: {failure}", file=sys.stderr)
    return {"auth_required": 4, "desktop_login": 4, "cancelled": 130}.get(failure.code, 1)


if __name__ == "__main__":
    sys.exit(main())
