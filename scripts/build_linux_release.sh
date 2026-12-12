#!/usr/bin/env bash
# Builds the Linux client for this machine's architecture (x64 or arm64; CI
# builds x64) and packs two release assets into dist/:
#
#   DropDrawer-Linux-<arch>.AppImage      single file; updates itself in place
#   DropDrawer-Linux-<arch>.tar.gz
#     DropDrawer-Linux-<arch>/
#       DropDrawer/                         Flutter bundle + libdropdrawer_p2p.so
#       com.dropdrawer.DropDrawer.desktop   menu entry
#       com.dropdrawer.DropDrawer.png       icon
#       install.sh                          per-user install / --uninstall
#
# Needs: Flutter, Rust, and the GTK 3 build packages (on Ubuntu/Debian:
# clang cmake ninja-build pkg-config libgtk-3-dev libsecret-1-dev liblzma-dev libx11-dev
# libxfixes-dev). The tray icon uses libayatana-appindicator3 at run time
# when the system has it.
#
# The AppImage is made with appimagetool and the AppImage type 2 runtime,
# downloaded once into ~/.cache/dropdrawer-appimage from the pinned releases
# below and checked against their SHA-256. Set DROPDRAWER_SKIP_APPIMAGE=1 to
# build only the tarball.
#
# Set DROPDRAWER_RELEASE_TAG=vX.Y.Z for a release build; without it the build
# is a development build that never checks for updates.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

case "$(uname -m)" in
  x86_64 | amd64) ARCH=x64 APPIMAGE_ARCH=x86_64 ;;
  aarch64 | arm64) ARCH=arm64 APPIMAGE_ARCH=aarch64 ;;
  *) echo "error: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
NAME="DropDrawer-Linux-$ARCH"
APP_ID="com.dropdrawer.DropDrawer"

# Pinned AppImage tooling (github.com/AppImage/appimagetool 1.9.1 and
# github.com/AppImage/type2-runtime 20251108).
APPIMAGETOOL_URL="https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-$APPIMAGE_ARCH.AppImage"
RUNTIME_URL="https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-$APPIMAGE_ARCH"
case "$APPIMAGE_ARCH" in
  x86_64)
    APPIMAGETOOL_SHA256=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
    RUNTIME_SHA256=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d
    ;;
  aarch64)
    APPIMAGETOOL_SHA256=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158
    RUNTIME_SHA256=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444
    ;;
esac

# One base64 Ed25519 key per line; more than one while rotating keys.
UPDATE_KEY=""
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line//[[:space:]]/}"
  [[ -z "$line" ]] && continue
  if [[ ! "$line" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
    echo "Invalid update public key" >&2
    exit 1
  fi
  UPDATE_KEY="${UPDATE_KEY:+$UPDATE_KEY,}$line"
done < "$ROOT_DIR/scripts/update_public_key.txt"
if [[ -z "$UPDATE_KEY" ]]; then
  echo "Invalid update public key" >&2
  exit 1
fi
RELEASE_TAG="${DROPDRAWER_RELEASE_TAG:-}"
if [[ -n "$RELEASE_TAG" ]]; then
  "$ROOT_DIR/scripts/check_release_tag.sh" "$RELEASE_TAG"
else
  echo "Development build: DROPDRAWER_RELEASE_TAG is not set."
fi

echo "[1/4] Building native Rust P2P engine (release)..."
cargo build --locked --release -p p2p-core
P2P_LIB="$ROOT_DIR/target/release/libdropdrawer_p2p.so"
test -f "$P2P_LIB"

echo "[2/4] Building Flutter Linux release bundle..."
(
  cd "$ROOT_DIR/app"
  flutter build linux --release \
    "--dart-define=DROPDRAWER_RELEASE_TAG=$RELEASE_TAG" \
    "--dart-define=DROPDRAWER_UPDATE_PUBLIC_KEY=$UPDATE_KEY" \
    "--target-platform=linux-$ARCH"
)
BUNDLE="$ROOT_DIR/app/build/linux/$ARCH/release/bundle"
test -x "$BUNDLE/dropdrawer"
test -x "$BUNDLE/dropdrawer-push"
# CMake bundles the library at install time; make sure it is there.
test -f "$BUNDLE/lib/libdropdrawer_p2p.so" || cp "$P2P_LIB" "$BUNDLE/lib/"

DIST_DIR="$ROOT_DIR/dist"
PACKAGING="$ROOT_DIR/app/linux/packaging"
ICON="$ROOT_DIR/app/assets/dropdrawer-icon.png"
mkdir -p "$DIST_DIR"

echo "[3/4] Packing dist/$NAME.tar.gz..."
STAGE="$DIST_DIR/$NAME"
rm -rf "$STAGE" "$DIST_DIR/$NAME.tar.gz"
mkdir -p "$STAGE"
cp -R "$BUNDLE" "$STAGE/DropDrawer"
install -m 0644 "$PACKAGING/$APP_ID.desktop" "$STAGE/"
install -m 0755 "$PACKAGING/install.sh" "$STAGE/"
install -m 0644 "$ICON" "$STAGE/$APP_ID.png"
tar -C "$DIST_DIR" -czf "$DIST_DIR/$NAME.tar.gz" "$NAME"
rm -rf "$STAGE"

if [[ "${DROPDRAWER_SKIP_APPIMAGE:-}" == "1" ]]; then
  echo "Done: $DIST_DIR/$NAME.tar.gz (AppImage skipped)"
  exit 0
fi

echo "[4/4] Packing dist/$NAME.AppImage..."
TOOLS="${XDG_CACHE_HOME:-$HOME/.cache}/dropdrawer-appimage"
mkdir -p "$TOOLS"
# Downloads $1 to $2 unless a copy with SHA-256 $3 is already there.
fetch_pinned() {
  local url="$1" dest="$2" sha="$3"
  if [[ -f "$dest" ]] && echo "$sha  $dest" | sha256sum -c --status; then
    return
  fi
  curl -sSfL --retry 3 -o "$dest.part" "$url"
  if ! echo "$sha  $dest.part" | sha256sum -c --status; then
    rm -f "$dest.part"
    echo "error: $url does not match its pinned SHA-256" >&2
    exit 1
  fi
  mv "$dest.part" "$dest"
}
APPIMAGETOOL="$TOOLS/appimagetool-$APPIMAGE_ARCH.AppImage"
RUNTIME="$TOOLS/runtime-$APPIMAGE_ARCH"
fetch_pinned "$APPIMAGETOOL_URL" "$APPIMAGETOOL" "$APPIMAGETOOL_SHA256"
fetch_pinned "$RUNTIME_URL" "$RUNTIME" "$RUNTIME_SHA256"
chmod +x "$APPIMAGETOOL"

APPDIR="$DIST_DIR/$NAME.AppDir"
rm -rf "$APPDIR" "$DIST_DIR/$NAME.AppImage"
mkdir -p "$APPDIR/usr/lib"
cp -R "$BUNDLE" "$APPDIR/usr/lib/dropdrawer"
install -m 0755 "$PACKAGING/AppRun" "$APPDIR/AppRun"
install -m 0644 "$PACKAGING/$APP_ID.desktop" "$APPDIR/$APP_ID.desktop"
install -m 0644 "$ICON" "$APPDIR/$APP_ID.png"
ln -s "$APP_ID.png" "$APPDIR/.DirIcon"
# appimagetool is itself an AppImage; extract-and-run needs no FUSE (CI,
# containers).
APPIMAGE_EXTRACT_AND_RUN=1 ARCH="$APPIMAGE_ARCH" "$APPIMAGETOOL" --no-appstream \
  --runtime-file "$RUNTIME" "$APPDIR" "$DIST_DIR/$NAME.AppImage"
rm -rf "$APPDIR"
chmod 0755 "$DIST_DIR/$NAME.AppImage"
echo "Done: $DIST_DIR/$NAME.AppImage and $DIST_DIR/$NAME.tar.gz"
