"""Run with python3 cli/test_push.py after cargo build --bin dropdrawer-server."""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from urllib import error, request

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "skills/dropdrawer-push/scripts"))
import dropdrawer as cli


class InteractionTest(unittest.TestCase):
    def test_mcp_install_merge_uninstall_and_conflicts(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, HOME=tmp, USERPROFILE=tmp, LOCALAPPDATA=tmp, APPDATA=tmp,
                       CLAUDE_CONFIG_DIR="", OPENCODE_CONFIG_DIR="", XDG_CONFIG_HOME=tmp, CODEX_HOME="")
            installer = [sys.executable, str(ROOT / "scripts/install_cli.py")]
            config = Path(tmp) / ".cursor/mcp.json"
            config.parent.mkdir()
            config.write_text('{"mcpServers":{"existing":{}},"other":true}')
            config.chmod(0o600)
            before = config.stat().st_mode
            subprocess.run(installer, env=env, check=True, capture_output=True)
            value = json.loads(config.read_text())
            self.assertEqual(value["mcpServers"]["dropdrawer"]["args"][-1], "mcp")
            self.assertEqual(config.stat().st_mode, before)
            subprocess.run(installer + ["--uninstall"], env=env, check=True, capture_output=True)
            self.assertEqual(json.loads(config.read_text()), {"mcpServers":{"existing":{}}, "other":True})
            for raw in ['{"mcpServers":{"dropdrawer":{"command":"custom"}}}', 'invalid', '[]']:
                config.write_text(raw)
                subprocess.run(installer, env=env, check=True, capture_output=True)
                self.assertEqual(config.read_text(), raw)

    def test_install_status_and_safe_uninstall(self):
        with tempfile.TemporaryDirectory(prefix="drawer cli ") as tmp:
            root = Path(tmp)
            env = dict(os.environ, HOME=tmp, USERPROFILE=tmp, LOCALAPPDATA=tmp, APPDATA=tmp,
                       CLAUDE_CONFIG_DIR="", OPENCODE_CONFIG_DIR="", XDG_CONFIG_HOME=tmp, CODEX_HOME=str(root / "codex"))
            installer = [sys.executable, str(ROOT / "scripts/install_cli.py")]
            exe = root / ("DropDrawerCLI/bin/dropdrawer.cmd" if os.name == "nt" else ".local/bin/dropdrawer")
            if sys.platform.startswith("linux"):
                exe = root / ".local/share/dropdrawer-cli/bin/dropdrawer"
            subprocess.run(installer, env=env, check=True, capture_output=True)
            selected = root / ".cursor/skills"
            subprocess.run(installer + ["--skill-dir", str(selected)], env=env, check=True, capture_output=True)
            self.assertTrue((selected / "dropdrawer-push/SKILL.md").exists())
            subprocess.run(installer + ["--uninstall", "--skill-dir", str(selected)], env=env, check=True, capture_output=True)
            self.assertFalse((selected / "dropdrawer-push/SKILL.md").exists())
            self.assertTrue(exe.exists())
            bundled = root / "codex/skills/dropdrawer-push/scripts/dropdrawer.py"
            self.assertEqual(subprocess.check_output([sys.executable, str(bundled), "--version"], cwd=tmp),
                             subprocess.check_output([str(exe), "--version"], cwd=tmp))
            help_text = subprocess.check_output([str(exe)], env=env)
            self.assertIn(b"dropdrawer push", help_text)
            result = subprocess.run([str(exe), "status", "--json"], env=env, capture_output=True)
            self.assertEqual((result.returncode, result.stdout), (4, b""))
            self.assertEqual(json.loads(result.stderr)["error"]["code"], "auth_required")
            # AI tools start the installed command as an MCP server.
            hello = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}) + "\n"
            for command in ([str(exe), "mcp"], [sys.executable, str(bundled), "mcp"]):
                served = subprocess.run(command, env=env, input=hello.encode(), capture_output=True, check=True)
                tools = {tool["name"] for tool in json.loads(served.stdout)["result"]["tools"]}
                self.assertIn("push_file", tools)
            skill = root / "codex/skills/dropdrawer-push/SKILL.md"
            skill.write_text("locally edited skill")
            conflict = subprocess.run(installer + ["--uninstall"], env=env, capture_output=True)
            self.assertNotEqual(conflict.returncode, 0)
            self.assertTrue(exe.is_file())
            self.assertEqual(skill.read_text(), "locally edited skill")

    def test_google_prompt_follows_saved_server_and_keeps_browser_optional(self):
        base = "https://example.test"
        args = argparse.Namespace(server=None, username=None, google=False, no_browser=True)
        replies = [
            {"password_login_enabled": True, "providers": [{"id": "google", "enabled": True}]},
            {"authorization_url": "https://accounts.google.com/login", "confirmation_code": "12345678",
             "expires_in": 60, "state": "state", "poll_key": "fixture-poll-key"},
            None, {"token": "fixture-token", "user": {"id": "u", "username": "tester"}},
            {"id": "device"},
        ]
        output = io.StringIO()
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(cli, "read_session", return_value={"server": base}))
            save = stack.enter_context(patch.object(cli, "save_session"))
            call = stack.enter_context(patch.object(cli, "api", side_effect=replies))
            stack.enter_context(patch("sys.stdin.isatty", return_value=True))
            stack.enter_context(patch("builtins.input", side_effect=["invalid", "2"]))
            stack.enter_context(patch("time.sleep"))
            browser = stack.enter_context(patch("webbrowser.open"))
            stack.enter_context(contextlib.redirect_stderr(output))
            stack.enter_context(contextlib.redirect_stdout(output))
            cli.login(args)
        self.assertTrue(all(c.args[0] == base for c in call.call_args_list))
        self.assertIn("12345678", output.getvalue())
        self.assertNotIn("fixture-poll-key", output.getvalue())
        self.assertNotIn("fixture-token", output.getvalue())
        browser.assert_not_called()
        saved = save.call_args.args[0]
        if os.name == "nt":
            self.assertNotEqual(saved["token"], "fixture-token")
            self.assertEqual(cli.windows_token(saved["token"], protect=False), "fixture-token")

    def test_progress_and_quiet_machine_output(self):
        for interactive in (True, False):
            output = io.StringIO()
            with contextlib.redirect_stderr(output):
                data = b"".join(cli.chunks(io.BytesIO(b"abc"), 3, "Uploading", interactive))
            self.assertEqual(data, b"abc")
            if interactive:
                self.assertIn("100%", output.getvalue())
            else:
                self.assertEqual(output.getvalue(), "")

    def test_tls_failure_is_not_retried(self):
        import ssl
        with patch.object(cli.HTTP, "open", side_effect=error.URLError(ssl.SSLError("test"))):
            with self.assertRaises(cli.Failure) as result:
                cli.api("https://example.test", "GET", "/health")
        self.assertEqual(result.exception.code, "tls_error")
        self.assertFalse(result.exception.retryable)


class PushTest(unittest.TestCase):
    def test_installed_cli_delivers_private_download_after_exit(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            env = {k: v for k, v in os.environ.items() if not k.startswith("DROPDRAWER_")}
            env.update(HOME=directory, USERPROFILE=directory, LOCALAPPDATA=directory, APPDATA=directory,
                       CLAUDE_CONFIG_DIR="", OPENCODE_CONFIG_DIR="", XDG_CONFIG_HOME=directory, CODEX_HOME=str(work / "codex"))
            with patch.dict(os.environ, env, clear=True):
                self.exercise(work)

    def exercise(self, work):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        server = f"http://127.0.0.1:{port}"
        exe = ROOT / "target/debug" / ("dropdrawer-server.exe" if os.name == "nt" else "dropdrawer-server")
        process = subprocess.Popen([exe], cwd=work, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   env=dict(os.environ, DROPDRAWER_BIND=f"127.0.0.1:{port}",
                                            DROPDRAWER_DB_PATH=str(work / "test.db"),
                                            DROPDRAWER_LOCAL_STORAGE=str(work / "blobs")))
        try:
            for _ in range(100):
                if process.poll() is not None:
                    self.fail("Test server exited on startup")
                try:
                    cli.api(server, "GET", "/health")
                    break
                except cli.Failure as exc:
                    if not exc.retryable:
                        raise
                    time.sleep(.05)
            else:
                self.fail("Timed out waiting for test server")
            self.check_delivery(work, server)
        finally:
            process.terminate()
            process.wait(10)
        with socket.socket() as probe:
            self.assertNotEqual(probe.connect_ex(("127.0.0.1", port)), 0)

    def check_delivery(self, work, server):
        package = os.environ.get("DROP_TEST_CLI_PACKAGE")
        installer = [package, "install"] if package else [sys.executable, str(ROOT / "scripts/install_cli.py")]
        for _ in range(2):
            subprocess.run(installer, cwd=work, check=True, stdout=subprocess.DEVNULL)
        self.assertTrue((work / "codex/skills/dropdrawer-push/SKILL.md").is_file())
        windows_name = "dropdrawer.exe" if package else "dropdrawer.cmd"
        exe = work / ("DropDrawerCLI/bin/" + windows_name if os.name == "nt" else ".local/bin/dropdrawer")
        if sys.platform.startswith("linux"):
            exe = work / ".local/share/dropdrawer-cli/bin/dropdrawer"
        password = secrets.token_urlsafe(20)
        account = {"username": "cli-test", "password": password}
        cli.api(server, "POST", "/api/auth/register", payload=account)
        if package and os.name != "nt":
            # Drive the packaged binary's real password prompt in a private terminal.
            import pty
            import select
            master, slave = pty.openpty()
            try:
                proc = subprocess.Popen([exe, "login", "--server", server, "--username", account["username"]],
                                        stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                                        env=dict(os.environ, LC_ALL="C", PATH=str(work / "empty")))
                try:
                    seen = b""
                    until = time.monotonic() + 30
                    while b"Password:" not in seen:
                        ready, _, _ = select.select([master], [], [], max(0, until - time.monotonic()))
                        self.assertTrue(ready, "Timed out waiting for packaged login")
                        seen += os.read(master, 4096)
                    os.write(master, password.encode() + b"\n")
                    self.assertEqual(proc.wait(30), 0)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
            finally:
                os.close(master)
                os.close(slave)
        else:
            with patch("sys.stdin.isatty", return_value=True), patch("getpass.getpass", return_value=password):
                cli.login(argparse.Namespace(server=server, username=account["username"], google=False))
        status = json.loads(subprocess.check_output([str(exe), "status", "--json"]))
        self.assertEqual((status["username"], status["server"], status["cloud_upload_enabled"]),
                         (account["username"], server, True))
        phone_token = cli.api(server, "POST", "/api/auth/login", payload=account)["token"]
        phone = cli.api(server, "POST", "/api/devices", token=phone_token, payload={"name": "Test phone", "platform": "ios"})
        path = work / "-测试 build.apk"
        payload = os.urandom(1100000)
        path.write_bytes(payload)
        command = [str(exe), "push", "--json", "--", str(path)]
        # A committed upload whose HTTP reply was lost must be safe to repeat.
        send_request = cli.HTTP.open
        writes = []
        def lose_upload_reply(req, **kwargs):
            response = send_request(req, **kwargs)
            if req.method == "PUT":
                writes.append(req.full_url)
                response.close()
                raise error.URLError(ConnectionResetError("lost upload response"))
            return response
        if package:
            first = json.loads(subprocess.check_output(command, cwd=work, env=dict(os.environ, PATH=str(work / "empty"))))
            self.assertTrue(first["cloud_ready"])
        else:
            stdout = io.StringIO()
            with patch.object(cli.HTTP, "open", side_effect=lose_upload_reply), contextlib.redirect_stdout(stdout):
                cli.push(argparse.Namespace(file=path, json=True))
            self.assertEqual(len(writes), 1)
            first = json.loads(stdout.getvalue())
        again = json.loads(subprocess.check_output(command, cwd=work, env=dict(os.environ, PYTHONIOENCODING="ascii")))
        self.assertEqual(first["item_id"], again["item_id"])
        self.assertTrue(again["already_available"])
        self.assertTrue(first["cloud_ready"])
        self.assertEqual(first["size"], len(payload))
        self.assertEqual(first["name"], path.name)
        items = cli.api(server, "GET", "/api/drawer/items", token=phone_token)
        self.assertEqual([i["id"] for i in items], [first["item_id"]])
        plan = cli.api(server, "GET", f'/api/drawer/items/{first["item_id"]}/download-plan?requester_device_id={phone["id"]}', token=phone_token)
        url = server + plan["cloud"]["url"]
        with request.urlopen(request.Request(url, headers={"Authorization": "Bearer " + phone_token})) as res:
            self.assertEqual(res.read(), payload)
        other = cli.api(server, "POST", "/api/auth/register", payload={"username": "other-test", "password": password})
        self.assertEqual(cli.api(server, "GET", "/api/drawer/items", token=other["token"]), [])
        with self.assertRaises(error.HTTPError):
            request.urlopen(request.Request(url, headers={"Authorization": "Bearer " + other["token"]}))
        # The same session answers an AI tool over MCP: list, pull back with a digest check, send text.
        calls = [("send_text", {"text": "from an agent"}), ("list_items", {"limit": 5}),
                 ("pull_item", {"item_id": first["item_id"], "dest_dir": str(work / "pulled")})]
        lines = "".join(json.dumps({"jsonrpc": "2.0", "id": n, "method": "tools/call",
                                    "params": {"name": name, "arguments": arguments}}) + "\n"
                        for n, (name, arguments) in enumerate(calls))
        served = subprocess.run([str(exe), "mcp"], input=lines.encode(), capture_output=True, check=True, cwd=work)
        results = [json.loads(json.loads(line)["result"]["content"][0]["text"]) for line in served.stdout.splitlines()]
        sent, listed, pulled = results
        self.assertEqual({row["id"] for row in listed}, {first["item_id"], sent["item_id"]})
        self.assertEqual(next(row["text"] for row in listed if row["kind"] == "text"), "from an agent")
        self.assertEqual(Path(pulled["path"]).read_bytes(), payload)
        self.assertEqual(Path(pulled["path"]).parent, work / "pulled")
        path.write_bytes(b"")
        empty = json.loads(subprocess.check_output(command, cwd=work))
        self.assertNotEqual(empty["item_id"], first["item_id"])
        self.assertEqual(empty["size"], 0)
        subprocess.run([str(exe), "logout"], check=True, stdout=subprocess.DEVNULL)
        failed = subprocess.run(command, capture_output=True)
        self.assertEqual(failed.returncode, 4)
        self.assertEqual(json.loads(failed.stderr)["error"]["code"], "auth_required")
        self.assertEqual(failed.stdout, b"")
        self.assertEqual(cli.read_session()["server"], server)
        subprocess.run(installer + ["--uninstall"], check=True)
        self.assertFalse(exe.exists())
        self.assertFalse(exe.with_name("dropdrawer_mcp.py").exists())
        self.assertFalse((work / "codex/skills/dropdrawer-push/SKILL.md").exists())


if __name__ == "__main__":
    unittest.main()
