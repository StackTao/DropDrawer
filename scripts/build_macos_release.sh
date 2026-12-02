#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

INSTALL_TO_APPS=false
NOTARIZE="${DROPDRAWER_NOTARIZE:-false}"
for arg in "$@"; do
  if [[ "$arg" == "--install" ]]; then
    INSTALL_TO_APPS=true
  elif [[ "$arg" == "--notarize" ]]; then
    NOTARIZE=true
  fi
done

# Release builds embed their tag for in-app updates; untagged builds are
# development builds and never check for updates.
RELEASE_TAG="${DROPDRAWER_RELEASE_TAG:-}"
if [[ -n "$RELEASE_TAG" ]]; then
  "$ROOT_DIR/scripts/check_release_tag.sh" "$RELEASE_TAG"
else
  echo "Development build: DROPDRAWER_RELEASE_TAG is not set, so in-app updates are off in this build."
fi

echo "[1/5] Building native Rust P2P engine (release)..."
cargo build --release -p p2p-core --offline
DYLIB="$ROOT_DIR/target/release/libdropdrawer_p2p.dylib"

echo "[2/5] Building Flutter macOS Release app..."
SNE_MANIFEST="$(ls -d "$HOME/.pub-cache/hosted/pub.dev"/super_native_extensions-*/rust/Cargo.toml 2>/dev/null | head -n 1 || true)"
SNE_TARGET_DIR="$ROOT_DIR/app/build/macos/Build/Intermediates.noindex/Pods.build/Release/super_native_extensions.build"
if [[ -n "$SNE_MANIFEST" ]]; then
  echo "  Pre-building super_native_extensions (arm64 release)..."
  CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_PANIC=unwind \
    cargo build --manifest-path "$SNE_MANIFEST" -p super_native_extensions --release \
    --target aarch64-apple-darwin --target-dir "$SNE_TARGET_DIR"
fi
(cd "$ROOT_DIR/app" && flutter analyze && CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_PANIC=unwind flutter build macos --release \
  "--dart-define=DROPDRAWER_RELEASE_TAG=$RELEASE_TAG")

RAW_APP="$ROOT_DIR/app/build/macos/Build/Products/Release/dropdrawer_app.app"
DIST_DIR="$ROOT_DIR/dist"
STAGING_DIR="$DIST_DIR/dmg_staging"
APP_BUNDLE="$DIST_DIR/DropDrawer.app"
DMG_PATH="$DIST_DIR/DropDrawer-macOS.dmg"

echo "[3/5] Preparing DropDrawer.app and embedding libdropdrawer_p2p.dylib..."
rm -rf "$APP_BUNDLE" "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$DIST_DIR"
cp -R "$RAW_APP" "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
cp "$DYLIB" "$APP_BUNDLE/Contents/Frameworks/libdropdrawer_p2p.dylib"

echo "[4/5] Signing DropDrawer.app..."
SIGN_ID="${DROPDRAWER_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development|Developer ID Application/{print $2; exit}')"
fi

if [[ -n "$SIGN_ID" ]]; then
  echo "  Using certificate: $SIGN_ID"
  SIGN_FLAGS=(--force --sign "$SIGN_ID")
  if [[ "$NOTARIZE" == "true" ]]; then
    SIGN_FLAGS+=(--options runtime --timestamp)
  fi
  codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/Helpers/dropdrawer-push"
  codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/Frameworks/libdropdrawer_p2p.dylib"
  codesign "${SIGN_FLAGS[@]}" --deep \
    --entitlements "$ROOT_DIR/app/macos/Runner/Release.entitlements" \
    "$APP_BUNDLE"
else
  if [[ -n "$RELEASE_TAG" ]]; then
    # In-app updates only accept a bundle signed by the same certificate as
    # the running app, and an ad-hoc signature changes with every build.
    echo "error: release builds need a signing certificate (set DROPDRAWER_SIGN_IDENTITY)" >&2
    exit 1
  fi
  echo "  No signing certificate found; using ad-hoc signature"
  codesign --force --deep --sign - \
    --entitlements "$ROOT_DIR/app/macos/Runner/Release.entitlements" \
    "$APP_BUNDLE"
fi
codesign --verify --deep --strict "$APP_BUNDLE"

echo "[5/5] Creating distributable DMG: $DMG_PATH"
mkdir -p "$STAGING_DIR"
cp -R "$APP_BUNDLE" "$STAGING_DIR/DropDrawer.app"
ln -s /Applications "$STAGING_DIR/Applications"
hdiutil create -volname "DropDrawer" \
  -srcfolder "$STAGING_DIR" \
  -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$STAGING_DIR"

echo "Built Release app: $APP_BUNDLE"
echo "Built DMG installer: $DMG_PATH"

if [[ "$NOTARIZE" == "true" ]]; then
  if [[ -n "$SIGN_ID" ]]; then
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG_PATH"
  fi
  echo "[Notarize] Submitting $DMG_PATH to Apple notarization service..."
  if [[ -n "${APPLE_NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]]; then
    xcrun notarytool submit "$DMG_PATH" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_PASSWORD" \
      --wait
  else
    echo "error: notarization requested, set APPLE_NOTARY_PROFILE or APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD" >&2
    exit 1
  fi
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  echo "[Notarize] Stapled and verified: $DMG_PATH"
fi

if [[ "$INSTALL_TO_APPS" == true ]]; then
  echo "Installing to /Applications/DropDrawer.app..."
  pkill -x dropdrawer_app || true
  sleep 0.4
  rm -rf "/Applications/DropDrawer.app"
  cp -R "$APP_BUNDLE" "/Applications/DropDrawer.app"
  echo "Installed! Launching /Applications/DropDrawer.app..."
  open "/Applications/DropDrawer.app"
fi
