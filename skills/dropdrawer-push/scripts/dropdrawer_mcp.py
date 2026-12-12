"""A Model Context Protocol server (stdio) for the user's own DropDrawer.

AI tools start `dropdrawer mcp` and talk JSON-RPC over stdin/stdout, one
message per line. stdout carries only protocol messages; anything for
people goes to stderr. Tools act on the account `dropdrawer login` saved
(`push_file` also uses the desktop app's AI file delivery when it is on).
It does not import the CLI: the CLI passes itself in, because an installed
script has no `.py` name to import.
"""
import hashlib
import json
import locale
import mimetypes
import os
from pathlib import Path
import re
import ssl
import sys
import tempfile
from urllib import error, parse, request
import uuid

VERSION = "0.1.26"
PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")
MAX_LIST = 100
TEXT_PREVIEW = 4000
NAME_BYTES = 200
WINDOWS_RESERVED = {"con", "prn", "aux", "nul", *(f"com{i}" for i in range(1, 10)), *(f"lpt{i}" for i in range(1, 10))}

TOOLS = [
    {
        "name": "list_items",
        "description": "List the newest items in the user's DropDrawer (files and text shared between their devices).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "minimum": 1, "maximum": MAX_LIST, "default": 20},
                "kind": {"type": "string", "enum": ["file", "text", "folder"]},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "push_file",
        "description": "Upload one local file the user asked for to their DropDrawer so their other devices can download it.",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string", "description": "Path of a regular local file"}},
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "send_text",
        "description": "Put a piece of text in the user's DropDrawer for their other devices.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
            "additionalProperties": False,
        },
    },
    {
        "name": "pull_item",
        "description": ("Download a drawer item that has a cloud copy into a local folder "
                        "(default ~/Downloads/DropDrawer), verifying its SHA-256. Text items return their text."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "item_id": {"type": "string"},
                "dest_dir": {"type": "string", "description": "Folder to save into"},
            },
            "required": ["item_id"],
            "additionalProperties": False,
        },
    },
]


class BadArguments(ValueError):
    pass


class ToolFailure(Exception):
    """Same shape as the CLI's Failure: a message, a code and whether a retry may help."""

    def __init__(self, message, code="failed", *, retryable=False):
        super().__init__(message)
        self.code = code
        self.retryable = retryable


def t(zh, en):
    language = os.environ.get("LC_ALL") or os.environ.get("LC_MESSAGES") or locale.getlocale()[0] or ""
    return zh if language.lower().startswith("zh") else en


def safe_name(raw):
    """One file name from a server-provided item name, never a path."""
    name = re.split(r"[\\/]", raw or "")[-1]
    name = re.sub(r'[\x00-\x1f<>:"|?*]', "_", name).strip().lstrip(".").rstrip(". ")
    if not name:
        return "download"
    if name.split(".")[0].lower() in WINDOWS_RESERVED:
        name = "_" + name
    if len(name.encode()) > NAME_BYTES:
        stem, ext = os.path.splitext(name)
        ext = ext if len(ext.encode()) < 20 else ""
        stem = stem.encode()[: NAME_BYTES - len(ext.encode())].decode(errors="ignore")
        name = stem + ext
    return name


def _claim(folder, name, temp):
    """Link the verified temp file to a free name; never overwrite."""
    stem, ext = os.path.splitext(name)
    for n in range(0, 1000):
        target = folder / (name if n == 0 else f"{stem} ({n}){ext}")
        try:
            os.link(temp, target)
            return target
        except FileExistsError:
            continue
        except OSError:
            # Some file systems have no hard links; fall back to a checked rename.
            if not target.exists():
                os.replace(temp, target)
                return target
    raise ToolFailure(t("下载目录里同名文件太多。", "Too many files with that name in the folder."), "io_error")


def save_verified(stream, folder, name, size, sha256):
    """Write `stream` into `folder` under a free version of `name` after checking size and SHA-256."""
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    written = 0
    fd, temp = tempfile.mkstemp(dir=folder, prefix=".dropdrawer-", suffix=".part")
    try:
        with os.fdopen(fd, "wb") as out:
            while chunk := stream.read(1024 * 1024):
                written += len(chunk)
                if written > size:
                    break
                digest.update(chunk)
                out.write(chunk)
        if written != size or (sha256 and digest.hexdigest() != sha256):
            raise ToolFailure(t("下载内容与抽屉条目不一致，已丢弃。",
                                  "The download did not match the drawer item and was discarded."), "unverified")
        return _claim(folder, safe_name(name), temp)
    finally:
        Path(temp).unlink(missing_ok=True)


def client_config(argv):
    """The `mcpServers` entry AI tools need to start this server."""
    if len(argv) >= 2 and argv[1].endswith(".py"):
        command, args = argv[0], [argv[1], "mcp"]
    else:
        command, args = argv[0], ["mcp"]
    return {"mcpServers": {"dropdrawer": {"command": command, "args": args}}}


class AccountBackend:
    """Tools backed by the CLI's saved session. `cli` is the dropdrawer module."""

    def __init__(self, cli):
        self.cli = cli

    def list_items(self, limit, kind):
        server, token, device = self.cli.active_session()
        items = self.cli.api(server, "GET", "/api/drawer/items?" + parse.urlencode({"device_id": device}), token=token)
        rows = []
        for item in sorted(items, key=lambda i: i.get("created_at") or "", reverse=True):
            if kind and item.get("kind") != kind:
                continue
            row = {k: item.get(k) for k in ("id", "kind", "name", "size", "created_at", "expires_at", "cloud_ready")}
            if item.get("kind") == "text":
                row["text"] = (item.get("text_content") or "")[:TEXT_PREVIEW]
            rows.append(row)
            if len(rows) == limit:
                break
        return rows

    def push_file(self, path):
        receipt, _, _ = self.cli.push_file(path)
        return receipt

    def send_text(self, text):
        server, token, device = self.cli.active_session()
        preview = text if len(text) <= 36 else text[:36] + "..."
        item = self.cli.api(server, "POST", "/api/drawer/items", token=token, payload={
            "device_id": device, "kind": "text", "name": preview, "size": len(text.encode()),
            "mime_type": "text/plain", "text_content": text, "transfer_mode": "cloud_cached"})
        return {"item_id": item["id"], "expires_at": item.get("expires_at")}

    def pull_item(self, item_id, dest_dir):
        server, token, device = self.cli.active_session()
        item_id = str(uuid.UUID(item_id))
        items = self.cli.api(server, "GET", "/api/drawer/items?" + parse.urlencode({"device_id": device}), token=token)
        item = next((i for i in items if i.get("id") == item_id), None)
        if item is None:
            raise ToolFailure(t("抽屉里没有这个条目。", "No such item in the drawer."), "not_found")
        if item.get("kind") == "text":
            return {"item_id": item_id, "kind": "text", "text": item.get("text_content") or ""}
        plan = self.cli.api(server, "GET", f"/api/drawer/items/{item_id}/download-plan", token=token)
        cloud = plan.get("cloud")
        if not cloud or not cloud.get("url"):
            raise ToolFailure(t("这个文件还没有云端副本。请在发送它的设备上选择「缓存到云端」后重试。",
                                  "This file has no cloud copy yet. Cache it to the cloud on the device that sent it, then retry."),
                             "no_cloud_copy")
        folder = Path(dest_dir).expanduser() if dest_dir else Path.home() / "Downloads" / "DropDrawer"
        with _open_download(self.cli, server, token, cloud) as stream:
            saved = save_verified(stream, folder, item.get("name"), int(item["size"]), cloud.get("content_sha256"))
        return {"item_id": item_id, "path": str(saved), "size": int(item["size"]),
                "sha256": cloud.get("content_sha256"), "mime_type": mimetypes.guess_type(saved.name)[0]}


def _open_download(cli, server, token, cloud):
    url = cloud["url"]
    try:
        if cloud.get("is_direct_url"):
            # Presigned and CDN links carry their own authorization: never send the session token.
            cli.server_url(parse.urlunsplit(parse.urlsplit(url)._replace(path="", query="", fragment="")))
            tls = ssl.create_default_context()
            opener = request.build_opener(request.HTTPSHandler(context=tls))
            return opener.open(request.Request(url), timeout=180)
        if not url.startswith("/api/"):
            raise ToolFailure(t("服务端返回的下载地址无效。", "The server returned an invalid download URL."), "invalid_data")
        req = request.Request(server + url, headers={"Authorization": "Bearer " + token,
                                                     "Accept-Language": t("zh", "en")})
        return cli.HTTP.open(req, timeout=180)
    except error.HTTPError as exc:
        exc.close()
        raise ToolFailure(f"download: HTTP {exc.code}", "http_error", retryable=exc.code in (408, 502, 503, 504)) from None
    except (error.URLError, TimeoutError, ConnectionError) as exc:
        raise ToolFailure(t("下载连接失败，请检查网络。", "The download connection failed. Check the network."),
                         "network_error", retryable=True) from exc


def _arguments(name, args):
    if not isinstance(args, dict):
        raise BadArguments("arguments must be an object")
    allowed = set(next(t for t in TOOLS if t["name"] == name)["inputSchema"]["properties"])
    extra = set(args) - allowed
    if extra:
        raise BadArguments(f"unknown arguments: {', '.join(sorted(extra))}")
    return args


def _required_text(args, key):
    value = args.get(key)
    if not isinstance(value, str) or not value.strip():
        raise BadArguments(f"{key} must be a non-empty string")
    return value


def call_tool(backend, name, args):
    args = _arguments(name, args)
    if name == "list_items":
        limit = args.get("limit", 20)
        kind = args.get("kind")
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= MAX_LIST:
            raise BadArguments(f"limit must be an integer from 1 to {MAX_LIST}")
        if kind not in (None, "file", "text", "folder"):
            raise BadArguments("kind must be file, text or folder")
        return backend.list_items(limit, kind)
    if name == "push_file":
        return backend.push_file(_required_text(args, "path"))
    if name == "send_text":
        return backend.send_text(_required_text(args, "text").strip())
    dest = args.get("dest_dir")
    if dest is not None and (not isinstance(dest, str) or not dest.strip()):
        raise BadArguments("dest_dir must be a non-empty string")
    return backend.pull_item(_required_text(args, "item_id"), dest)


def _tool_result(payload, is_error=False):
    return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}], "isError": is_error}


def handle(backend, message):
    """The reply to one JSON-RPC message, or None for notifications."""
    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0" or not isinstance(message.get("method"), str):
        return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}}
    if "id" not in message:
        return None
    msg_id, method, params = message["id"], message["method"], message.get("params") or {}

    def ok(result):
        return {"jsonrpc": "2.0", "id": msg_id, "result": result}

    def fail(code, text):
        return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": text}}

    if method == "initialize":
        asked = params.get("protocolVersion") if isinstance(params, dict) else None
        version = asked if asked in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0]
        return ok({"protocolVersion": version, "capabilities": {"tools": {"listChanged": False}},
                   "serverInfo": {"name": "dropdrawer", "version": VERSION},
                   "instructions": "Use these tools only for files and text the user asked to send or fetch."})
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": TOOLS})
    if method == "tools/call":
        name = params.get("name") if isinstance(params, dict) else None
        if name not in {t["name"] for t in TOOLS}:
            return fail(-32602, f"Unknown tool: {name}")
        try:
            return ok(_tool_result(call_tool(backend, name, params.get("arguments") or {})))
        except BadArguments as exc:
            return ok(_tool_result({"error": {"code": "invalid_arguments", "message": str(exc)}}, True))
        except Exception as exc:  # noqa: BLE001 - every tool failure goes back to the AI tool
            if hasattr(exc, "code") and hasattr(exc, "retryable"):
                return ok(_tool_result({"error": {"code": exc.code, "message": str(exc), "retryable": exc.retryable}}, True))
            return ok(_tool_result({"error": {"code": "failed", "message": str(exc) or type(exc).__name__}}, True))
    return fail(-32601, f"Method not found: {method}")


def serve(backend, stdin=None, stdout=None):
    stdin = stdin or sys.stdin
    stdout = stdout or sys.stdout
    for line in stdin:
        if not line.strip():
            continue
        try:
            message = json.loads(line)
        except ValueError:
            reply = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}
        else:
            reply = handle(backend, message)
        if reply is not None:
            stdout.write(json.dumps(reply, ensure_ascii=False) + "\n")
            stdout.flush()
