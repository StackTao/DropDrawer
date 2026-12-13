"""Prepare a self-contained Flathub manifest from the reviewed x64 release."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess


def prepare(root: Path, tag: str):
    package = root / "dist/DropDrawer-Linux-x64.tar.gz"
    source = root / "deploy/flatpak"
    target = root / "dist/flathub"
    target.mkdir(exist_ok=True)
    manifest = source / "com.dropdrawer.DropDrawer.yml"
    with package.open("rb") as stream:
        checksum = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
        digest = checksum.hexdigest()
    url = f"https://github.com/StackTao/DropDrawer/releases/download/{tag}/{package.name}"
    archive = f"path: ../../dist/{package.name}"
    template = manifest.read_text()
    if template.count(archive) != 1:
        raise ValueError("Expected one Linux archive source")
    (target / manifest.name).write_text(template.replace(archive, f"url: {url}\n        sha256: {digest}"))
    shutil.copy(source / "com.dropdrawer.DropDrawer.metainfo.xml", target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    subprocess.run([root / "scripts/check_release_tag.sh", args.tag], check=True)
    prepare(root, args.tag)
