#!/usr/bin/env bash
# Builds the Linux client for this machine's architecture (x64 or arm64; CI
# builds x64) and packs dist/DropDrawer-Linux-<arch>.tar.gz:
#
#   DropDrawer-Linux-<arch>/
#     DropDrawer/                         Flutter bundle + libdropdrawer_p2p.so
#     com.dropdrawer.DropDrawer.desktop   menu entry
#     com.dropdrawer.DropDrawer.png       icon
#     install.sh                          per-user install / --uninstall
#
# Needs: Flutter, Rust, and the GTK 3 build packages (on Ubuntu/Debian:
# clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev libx11-dev
# libxfixes-dev). The tray icon uses libayatana-appindicator3 at run time
# when the system has it.
# Set DROPDRAWER_RELEASE_TAG=vX.Y.Z for a release build; without it the build
# is a development build that never checks for updates.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

case "$(uname -m)" in
  x86_64 | amd64) ARCH=x64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) echo "error: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
NAME="DropDrawer-Linux-$ARCH"

RELEASE_TAG="${DROPDRAWER_RELEASE_TAG:-}"
if [[ -n "$RELEASE_TAG" ]]; then
  "$ROOT_DIR/scripts/check_release_tag.sh" "$RELEASE_TAG"
else
  echo "Development build: DROPDRAWER_RELEASE_TAG is not set."
fi

echo "[1/3] Building native Rust P2P engine (release)..."
cargo build --locked --release -p p2p-core
P2P_LIB="$ROOT_DIR/target/release/libdropdrawer_p2p.so"
test -f "$P2P_LIB"

echo "[2/3] Building Flutter Linux release bundle..."
(
  cd "$ROOT_DIR/app"
  flutter build linux --release \
    "--dart-define=DROPDRAWER_RELEASE_TAG=$RELEASE_TAG" \
    "--target-platform=linux-$ARCH"
)
BUNDLE="$ROOT_DIR/app/build/linux/$ARCH/release/bundle"
test -x "$BUNDLE/dropdrawer"
# CMake bundles the library at install time; make sure it is there.
test -f "$BUNDLE/lib/libdropdrawer_p2p.so" || cp "$P2P_LIB" "$BUNDLE/lib/"

echo "[3/3] Packing dist/$NAME.tar.gz..."
DIST_DIR="$ROOT_DIR/dist"
STAGE="$DIST_DIR/$NAME"
rm -rf "$STAGE" "$DIST_DIR/$NAME.tar.gz"
mkdir -p "$STAGE"
cp -R "$BUNDLE" "$STAGE/DropDrawer"
PACKAGING="$ROOT_DIR/app/linux/packaging"
install -m 0644 "$PACKAGING/com.dropdrawer.DropDrawer.desktop" "$STAGE/"
install -m 0755 "$PACKAGING/install.sh" "$STAGE/"
install -m 0644 "$ROOT_DIR/app/assets/dropdrawer-icon.png" "$STAGE/com.dropdrawer.DropDrawer.png"
tar -C "$DIST_DIR" -czf "$DIST_DIR/$NAME.tar.gz" "$NAME"
rm -rf "$STAGE"
echo "Done: $DIST_DIR/$NAME.tar.gz"
