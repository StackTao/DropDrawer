"""Exercise the shipped installer, native update and real Flutter/P2P restart."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
from queue import Empty, Queue
import shutil
import signal
import subprocess
import sys
import tempfile
from threading import Thread


def check_upgrade(package, driver, root, appimage):
    home = root / "home"
    data = home / ".local/share"
    launch = home / ".local/bin/dropdrawer"
    temp_dir = root / "tmp"
    temp_dir.mkdir(mode=0o700)
    env = dict(os.environ, HOME=str(home), TMPDIR=str(temp_dir), XDG_DATA_HOME=str(data),
               XDG_CACHE_HOME=str(home / ".cache"), XDG_CONFIG_HOME=str(home / ".config"))
    subprocess.run(["tar", "xzf", package, "-C", root], check=True)
    (installer,) = root.glob("DropDrawer-Linux-*/install.sh")
    # Recreate the preview's mixed install on a clean profile, including its
    # launcher. The pinned path_provider prefers this existing legacy data path.
    legacy = data / "dropdrawer"
    shutil.copytree(installer.parent / "DropDrawer", legacy)
    launch.parent.mkdir(parents=True)
    launch.symlink_to(legacy / "dropdrawer")
    files = {legacy / "folder_archives/shared.zip": b"shared archive fixture",
             home / "Downloads/report.txt": b"original shared report"}
    for path, content in files.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    paths = {p.name: str(p) for p in files}

    registrations = Queue()

    class Receiver(BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_error(404)

        def do_POST(self):
            if self.path == "/api/devices":
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                registrations.put((self.headers.get("Authorization"), body))
            # Stop bootstrap after registration; never replace the fixture's
            # shared-file list with a server snapshot.
            self.send_error(503)

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Receiver) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        prefs = legacy / "shared_preferences.json"
        prefs.write_text(json.dumps({
            "flutter.server_url": f"http://127.0.0.1:{server.server_port}",
            "flutter.auth_token": "test-only-session",
            "flutter.username": "test", "flutter.user_id": "user-id",
            "flutter.device_id.user-id": "device-id",
            "flutter.local_file_paths": json.dumps(paths),
        }))

        def run_until_registered(command, updating=False):
            process = subprocess.Popen(command, env=env, start_new_session=True)
            try:
                if updating:
                    assert process.wait(timeout=30) == 0, "native update failed"
                try:
                    auth, body = registrations.get(timeout=45)
                except Empty as error:
                    raise AssertionError(f"No authenticated P2P registration after {command[0]}") from error
                assert auth == "Bearer test-only-session"
                assert body["device_id"] == "device-id" and body["iroh_node_id"]
                return body["iroh_node_id"]
            finally:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                process.wait(timeout=10)

        node = run_until_registered([launch])
        key = legacy / "iroh_node/iroh_secret.key"
        original_key = key.read_bytes()
        assert len(original_key) == 32

        def check_data():
            saved = json.loads(prefs.read_text())
            assert "flutter.auth_token" not in saved
            assert saved["flutter.secure_session_key"].startswith("session-")
            assert json.loads(saved["flutter.local_file_paths"]) == paths
            assert key.read_bytes() == original_key
            for path, content in files.items():
                assert path.read_bytes() == content

        subprocess.run([installer], env=env, check=True)
        bundle = home / ".local/lib/dropdrawer"
        assert launch.resolve() == bundle / "dropdrawer"
        assert (legacy / "dropdrawer").resolve() == launch.resolve()
        subprocess.run([installer], env=env, check=True)
        check_data()

        # Neither restart nor update may sweep similarly named user backups.
        backups = [bundle.parent / "dropdrawer.old-12345",
                   bundle.parent / ".dropdrawer-update-notes"]
        for folder in backups:
            folder.mkdir()
            (folder / "keep").write_text("keep me")
        assert run_until_registered([launch]) == node

        binary = launch.resolve()
        expected = hashlib.sha256(binary.read_bytes()).digest()
        shutil.copy2(driver, binary)
        assert run_until_registered([launch, package], updating=True) == node
        assert hashlib.sha256(binary.read_bytes()).digest() == expected
        check_data()
        # Run the real AppImage without requiring FUSE on the CI runner.
        target = home / "DropDrawer.AppImage"
        shutil.copyfile(appimage, target)
        target.chmod(0o755)
        previous = target.stat().st_ino
        env.update(APPIMAGE=str(target), APPIMAGE_EXTRACT_AND_RUN="1")
        assert run_until_registered([driver, appimage], updating=True) == node
        assert target.stat().st_ino != previous and os.access(target, os.X_OK)
        assert target.read_bytes() == appimage.read_bytes()
        check_data()
        assert all((folder / "keep").read_text() == "keep me" for folder in backups)
        subprocess.run([installer, "--uninstall"], env=env, check=True)
        check_data()
        server.shutdown()
    print("Verified session, device and P2P identity, shared paths and bytes across Linux upgrade")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="dropdrawer-upgrade-") as temp:
        check_upgrade(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(temp),
                      Path(sys.argv[3]).resolve())
