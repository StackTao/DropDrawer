"""Finalize reviewed release files on the signing Mac. Never publishes a release."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

from sync_update_mirror import ASSET_NAMES, TAG

HERE = Path(__file__).resolve().parent
PUBLIC = HERE / "update_public_key.txt"
PRIVATE = Path.home() / ".config/dropdrawer-release/update-ed25519.pem"
PACKAGES = ("DropDrawer-Windows-x64-Setup.exe", "DropDrawer-Linux-x64.AppImage",
            "DropDrawer-Linux-x64.tar.gz")
SUMS = "SHA256SUMS.txt"
# RFC 8410 SubjectPublicKeyInfo prefix for a raw Ed25519 public key.
ED25519 = bytes.fromhex("302a300506032b6570032100")
OPENSSL = os.environ.get("OPENSSL") or (
    "/opt/homebrew/opt/openssl@3/bin/openssl"
    if Path("/opt/homebrew/opt/openssl@3/bin/openssl").exists() else "openssl")


def digest(path):
    with path.open("rb") as src:
        h = hashlib.sha256()
        for block in iter(lambda: src.read(1024 * 1024), b""):
            h.update(block)
        return h.hexdigest()


def finalize(tag, folder, public, private=None):
    if not TAG.fullmatch(tag):
        raise ValueError("Invalid release tag")
    files = {p.name: p for p in folder.iterdir() if not p.name.startswith(".")}
    for name, path in files.items():
        if name not in ASSET_NAMES or path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Unexpected or empty release file: {name}")
    if not set(PACKAGES) <= files.keys():
        raise ValueError("Missing Windows or Linux package")
    raw = base64.b64decode(public.read_text().strip(), validate=True)
    if len(raw) != 32:
        raise ValueError("Invalid pinned key")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        key = root / "public.der"
        key.write_bytes(ED25519 + raw)
        if private is not None:
            actual = subprocess.check_output([OPENSSL, "pkey", "-in", private, "-pubout", "-outform", "DER"])
            if actual != key.read_bytes():
                raise ValueError("Signing key does not match the pinned public key")
        signatures = {}
        for name in PACKAGES:
            msg = root / "message"
            msg.write_bytes(f"{tag}\n{name}\n{digest(files[name])}\n".encode())
            sig = folder / (name + ".sig")
            if private is not None:
                sig = root / sig.name
                subprocess.run([OPENSSL, "pkeyutl", "-sign", "-rawin", "-inkey", private,
                                "-in", msg, "-out", sig], check=True)
            if sig.stat().st_size != 64:
                raise ValueError(f"Invalid signature length: {name}")
            subprocess.run([OPENSSL, "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER",
                            "-inkey", key, "-in", msg, "-sigfile", sig], check=True)
            signatures[sig.name] = sig.read_bytes()
        if private is not None:
            for name, data in signatures.items():
                files[name] = folder / name
                files[name].write_bytes(data)
    sums = "".join(f"{digest(files[n])}  {n}\n" for n in sorted(files) if n != SUMS).encode()
    files[SUMS] = folder / SUMS
    if private is not None:
        files[SUMS].write_bytes(sums)
    elif files[SUMS].read_bytes() != sums:
        raise ValueError("Release checksums do not match")
    return files


def upload_draft(tag, files):
    expected = {name: "sha256:" + digest(path) for name, path in files.items()}

    def uploaded():
        release = json.loads(subprocess.check_output(
            ["gh", "release", "view", tag, "--json", "tagName,isDraft,assets"]))
        if not release["isDraft"] or release["tagName"] != tag:
            raise ValueError("Expected a matching unpublished draft")
        assets = {a["name"]: a["digest"] for a in release["assets"]}
        if not assets.items() <= expected.items():
            raise ValueError("Draft contains unexpected or different assets")
        return assets

    missing = expected.keys() - uploaded().keys()
    if missing:
        subprocess.run(["gh", "release", "upload", tag, *[files[n] for n in sorted(missing)]], check=True)
    if uploaded() != expected:
        raise ValueError("Incomplete draft")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("folder", type=Path)
    parser.add_argument("--verify", action="store_true", help="Check existing signatures without the private key")
    parser.add_argument("--upload-draft", action="store_true", help="Upload missing files and verify draft digests")
    args = parser.parse_args()
    subprocess.run([HERE / "check_release_tag.sh", args.tag], check=True)
    files = finalize(args.tag, args.folder, PUBLIC, None if args.verify else PRIVATE)
    if args.upload_draft:
        upload_draft(args.tag, files)
    print(f"Verified {len(files)} files for {args.tag}")
