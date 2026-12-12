"""Tests for the DropDrawer MCP server. Run: python3 test_dropdrawer_mcp.py"""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import threading
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import dropdrawer as dd
import dropdrawer_mcp as mcp


class FakeBackend:
    def __init__(self):
        self.calls = []

    def list_items(self, limit, kind):
        self.calls.append(("list_items", limit, kind))
        return [{"id": "a", "kind": "file", "name": "a.txt"}]

    def push_file(self, path):
        self.calls.append(("push_file", path))
        if path == "missing":
            raise dd.Failure("Expected one regular file: missing", "invalid_file")
        return {"item_id": "new", "name": Path(path).name}

    def send_text(self, text):
        self.calls.append(("send_text", text))
        return {"item_id": "t"}

    def pull_item(self, item_id, dest_dir):
        self.calls.append(("pull_item", item_id, dest_dir))
        return {"item_id": item_id, "path": "/tmp/x"}


def exchange(backend, *messages):
    stdin = io.StringIO("".join(json.dumps(m) + "\n" for m in messages))
    stdout = io.StringIO()
    mcp.serve(backend, stdin, stdout)
    return [json.loads(line) for line in stdout.getvalue().splitlines()]


class ProtocolTest(unittest.TestCase):
    def test_initialize_lists_tools_and_answers_only_requests(self):
        replies = exchange(
            FakeBackend(),
            {"jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "t"}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "ping"},
        )
        self.assertEqual([r["id"] for r in replies], [1, 2, 3])
        self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-03-26")
        self.assertIn("tools", replies[0]["result"]["capabilities"])
        names = {t["name"] for t in replies[1]["result"]["tools"]}
        self.assertEqual(names, {"list_items", "push_file", "send_text", "pull_item"})
        for tool in replies[1]["result"]["tools"]:
            self.assertEqual(tool["inputSchema"]["type"], "object")
        self.assertEqual(replies[2]["result"], {})

    def test_unknown_protocol_version_gets_the_latest(self):
        reply, = exchange(FakeBackend(), {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                          "params": {"protocolVersion": "1999-01-01"}})
        self.assertEqual(reply["result"]["protocolVersion"], mcp.PROTOCOL_VERSIONS[0])

    def test_tool_calls_reach_the_backend_and_failures_are_tool_errors(self):
        backend = FakeBackend()
        replies = exchange(
            backend,
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
             "params": {"name": "push_file", "arguments": {"path": "/tmp/report.pdf"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
             "params": {"name": "push_file", "arguments": {"path": "missing"}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
             "params": {"name": "list_items", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
             "params": {"name": "send_text", "arguments": {"text": "hello"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
             "params": {"name": "pull_item", "arguments": {"item_id": "i", "dest_dir": "/tmp"}}},
        )
        ok = json.loads(replies[0]["result"]["content"][0]["text"])
        self.assertEqual(ok, {"item_id": "new", "name": "report.pdf"})
        self.assertFalse(replies[0]["result"]["isError"])
        self.assertTrue(replies[1]["result"]["isError"])
        self.assertIn("invalid_file", replies[1]["result"]["content"][0]["text"])
        self.assertEqual(backend.calls, [
            ("push_file", "/tmp/report.pdf"), ("push_file", "missing"),
            ("list_items", 20, None), ("send_text", "hello"), ("pull_item", "i", "/tmp"),
        ])

    def test_bad_arguments_and_unknown_tools_never_reach_the_backend(self):
        backend = FakeBackend()
        replies = exchange(
            backend,
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
             "params": {"name": "push_file", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
             "params": {"name": "send_text", "arguments": {"text": "   "}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
             "params": {"name": "list_items", "arguments": {"limit": 1000}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
             "params": {"name": "rm_rf", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 5, "method": "no/such/method"},
        )
        for reply in replies[:3]:
            self.assertTrue(reply["result"]["isError"], reply)
        self.assertEqual(replies[3]["error"]["code"], -32602)
        self.assertEqual(replies[4]["error"]["code"], -32601)
        self.assertEqual(backend.calls, [])

    def test_malformed_lines_get_a_parse_error_and_the_server_keeps_going(self):
        stdin = io.StringIO("not json\n" + json.dumps({"jsonrpc": "2.0", "id": 7, "method": "ping"}) + "\n")
        stdout = io.StringIO()
        mcp.serve(FakeBackend(), stdin, stdout)
        first, second = [json.loads(line) for line in stdout.getvalue().splitlines()]
        self.assertEqual(first["error"]["code"], -32700)
        self.assertEqual(second, {"jsonrpc": "2.0", "id": 7, "result": {}})


class SafeNameTest(unittest.TestCase):
    def test_names_from_the_server_stay_inside_the_folder(self):
        for raw, safe in [("../../etc/passwd", "passwd"), ("a\\b\\c.txt", "c.txt"), ("..", "download"),
                          (".hidden", "hidden"), ("con.txt", "_con.txt"), ("a:b?.txt", "a_b_.txt"),
                          ("x\x00y.bin", "x_y.bin"), ("", "download")]:
            self.assertEqual(mcp.safe_name(raw), safe, raw)
        self.assertLessEqual(len(mcp.safe_name("x" * 500 + ".txt").encode()), 200)
        self.assertTrue(mcp.safe_name("x" * 500 + ".txt").endswith(".txt"))


class SaveVerifiedTest(unittest.TestCase):
    def test_saves_without_overwriting_and_checks_the_digest(self):
        data = b"hello drawer" * 1000
        sha = hashlib.sha256(data).hexdigest()
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "notes.txt").write_text("keep me")
            saved = mcp.save_verified(io.BytesIO(data), folder, "notes.txt", len(data), sha)
            self.assertEqual(saved.name, "notes (1).txt")
            self.assertEqual(saved.read_bytes(), data)
            self.assertEqual((folder / "notes.txt").read_text(), "keep me")
            with self.assertRaises(mcp.ToolFailure) as bad:
                mcp.save_verified(io.BytesIO(data), folder, "notes.txt", len(data), "0" * 64)
            self.assertEqual(bad.exception.code, "unverified")
            with self.assertRaises(mcp.ToolFailure):
                mcp.save_verified(io.BytesIO(data[:-1]), folder, "notes.txt", len(data), None)
            # Nothing half-written is left behind.
            self.assertEqual(sorted(p.name for p in folder.iterdir()), ["notes (1).txt", "notes.txt"])


class ConfigTest(unittest.TestCase):
    def test_version_matches_the_cli(self):
        self.assertEqual(mcp.VERSION, dd.VERSION)

    def test_client_config_runs_the_mcp_subcommand(self):
        cfg = mcp.client_config(["/usr/local/bin/dropdrawer"])
        self.assertEqual(cfg, {"mcpServers": {"dropdrawer": {"command": "/usr/local/bin/dropdrawer", "args": ["mcp"]}}})
        cfg = mcp.client_config(["/usr/bin/python3", "/opt/dropdrawer.py"])
        self.assertEqual(cfg["mcpServers"]["dropdrawer"]["args"], ["/opt/dropdrawer.py", "mcp"])


ITEM_ID = "11111111-2222-3333-4444-555555555555"
TEXT_ID = "66666666-7777-8888-9999-000000000000"
PAYLOAD = b"report body " * 5000


class FakeServer(BaseHTTPRequestHandler):
    seen = []

    def log_message(self, *args):
        pass

    def reply(self, status, body, content_type="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        FakeServer.seen.append(("GET", self.path, self.headers.get("Authorization")))
        if self.headers.get("Authorization") != "Bearer tok":
            return self.reply(401, {})
        if self.path == "/api/drawer/items?device_id=dev":
            return self.reply(200, [
                {"id": ITEM_ID, "kind": "file", "name": "../report.pdf", "size": len(PAYLOAD),
                 "created_at": "2026-01-02T00:00:00Z", "cloud_ready": True},
                {"id": TEXT_ID, "kind": "text", "name": "hi", "size": 2, "text_content": "hi there",
                 "created_at": "2026-01-03T00:00:00Z", "cloud_ready": True},
            ])
        if self.path == f"/api/drawer/items/{ITEM_ID}/download-plan":
            return self.reply(200, {"item_id": ITEM_ID, "p2p": None, "cloud": {
                "url": f"/api/drawer/items/{ITEM_ID}/download", "is_direct_url": False,
                "backend_name": "local", "content_sha256": hashlib.sha256(PAYLOAD).hexdigest()}})
        if self.path == f"/api/drawer/items/{ITEM_ID}/download":
            return self.reply(200, PAYLOAD, "application/octet-stream")
        self.reply(404, {})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        FakeServer.seen.append(("POST", self.path, body))
        self.reply(200, {"id": TEXT_ID, "expires_at": None})


class AccountBackendTest(unittest.TestCase):
    def setUp(self):
        FakeServer.seen = []
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), FakeServer)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        server = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self.session = patch.object(dd, "active_session", return_value=(server, "tok", "dev"))
        self.session.start()

    def tearDown(self):
        self.session.stop()
        self.httpd.shutdown()
        self.httpd.server_close()

    def test_lists_newest_first_and_filters_by_kind(self):
        backend = mcp.AccountBackend(dd)
        rows = backend.list_items(20, None)
        self.assertEqual([r["id"] for r in rows], [TEXT_ID, ITEM_ID])
        self.assertEqual(rows[0]["text"], "hi there")
        self.assertEqual([r["id"] for r in backend.list_items(20, "file")], [ITEM_ID])
        self.assertEqual(len(backend.list_items(1, None)), 1)

    def test_pull_saves_a_verified_copy_and_returns_text_inline(self):
        backend = mcp.AccountBackend(dd)
        with tempfile.TemporaryDirectory() as tmp:
            result = backend.pull_item(ITEM_ID, tmp)
            saved = Path(result["path"])
            self.assertEqual(saved.parent, Path(tmp))
            self.assertEqual(saved.name, "report.pdf")
            self.assertEqual(saved.read_bytes(), PAYLOAD)
        self.assertEqual(backend.pull_item(TEXT_ID, None), {"item_id": TEXT_ID, "kind": "text", "text": "hi there"})
        with self.assertRaises(mcp.ToolFailure) as missing:
            backend.pull_item("99999999-2222-3333-4444-555555555555", None)
        self.assertEqual(missing.exception.code, "not_found")
        with self.assertRaises(ValueError):
            backend.pull_item("../../etc", None)

    def test_send_text_creates_a_text_item(self):
        self.assertEqual(mcp.AccountBackend(dd).send_text("x" * 40)["item_id"], TEXT_ID)
        method, path, body = FakeServer.seen[-1]
        self.assertEqual((method, path), ("POST", "/api/drawer/items"))
        self.assertEqual(body["kind"], "text")
        self.assertEqual(body["text_content"], "x" * 40)
        self.assertEqual(body["name"], "x" * 36 + "...")
        self.assertEqual(body["device_id"], "dev")


if __name__ == "__main__":
    unittest.main()
