#!/usr/bin/env bash
# Reject mixed-architecture bundles before distributing them.
set -euo pipefail
contents="$1/Contents"
arch="$2"
for required in MacOS/dropdrawer_app Helpers/dropdrawer-push Frameworks/libdropdrawer_p2p.dylib \
  Frameworks/App.framework/App Frameworks/FlutterMacOS.framework/FlutterMacOS; do
  lipo "$contents/$required" -verify_arch "$arch" || { echo "Missing $arch in $required" >&2; exit 1; }
done
while IFS= read -r -d '' binary; do
  [[ $(file -b "$binary") == *Mach-O* ]] || continue
  lipo "$binary" -verify_arch "$arch" || { echo "Missing $arch in $binary" >&2; exit 1; }
  minimum=$(vtool -arch "$arch" -show-build "$binary" | awk '/minos/ { print $2 }')
  echo "${binary#"$contents"/} ($arch, macOS $minimum)"
done < <(find "$contents" -type f -print0)

# A valid signature and CPU slice do not guarantee dyld can load the image.
arch "-$arch" /usr/bin/python3 - "$contents/Frameworks/libdropdrawer_p2p.dylib" <<'PYTHON'
import ctypes, os, sys
lib = ctypes.CDLL(os.path.abspath(sys.argv[1]))
for name in ("start", "register_file", "download_file", "poll_events", "shutdown", "free_string"):
    getattr(lib, "dropdrawer_p2p_" + name)
PYTHON
