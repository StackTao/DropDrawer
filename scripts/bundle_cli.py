"""Combine the six native CLI builds into one clearly named release attachment."""
import hashlib
from pathlib import Path
import sys
import zipfile


def bundle(output, binaries):
    output.mkdir(parents=True, exist_ok=True)
    archive = output / "DropDrawer-CLI.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as package:
        for binary in binaries:
            digest = hashlib.sha256(binary.read_bytes()).hexdigest()
            if Path(str(binary) + ".sha256").read_text().strip() != f"{digest}  {binary.name}":
                raise ValueError(f"Checksum mismatch: {binary.name}")
            package.write(binary, binary.name)
    return archive


if __name__ == "__main__":
    # Input is the directory produced by gh run download (one folder per job).
    source, output = map(Path, sys.argv[1:])
    binaries = []
    for system in ("linux", "macos", "windows"):
        for arch in ("arm64", "x64"):
            name = f"dropdrawer-{system}-{arch}" + (".exe" if system == "windows" else "")
            binary, = source.glob(f"*/{name}")
            binaries.append(binary)
    print(bundle(output, binaries))
