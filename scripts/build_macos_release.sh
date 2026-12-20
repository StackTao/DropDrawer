#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
# shellcheck source=macos_signing.sh
source "$ROOT_DIR/scripts/macos_signing.sh"

case "${DROPDRAWER_MACOS_ARCH:-$(uname -m)}" in
  arm64) ARCH=arm64; PACKAGE_ARCH=arm64; RUST_TARGET=aarch64-apple-darwin ;;
  x64|x86_64) ARCH=x86_64; PACKAGE_ARCH=x64; RUST_TARGET=x86_64-apple-darwin ;;
  *) echo "Expected arm64 or x64" >&2; exit 1 ;;
esac
INSTALL_TO_APPS=false
APPLE_DEVELOPMENT=false
NOTARIZE="${DROPDRAWER_NOTARIZE:-false}"
for arg in "$@"; do
  if [[ "$arg" == "--install" ]]; then
    INSTALL_TO_APPS=true
  elif [[ "$arg" == "--notarize" ]]; then
    NOTARIZE=true
  elif [[ "$arg" == "--apple-development" ]]; then
    APPLE_DEVELOPMENT=true
  else
    echo "Unknown option: $arg" >&2
    exit 1
  fi
done

if [[ "$INSTALL_TO_APPS" == true && "$ARCH" != "$(uname -m)" ]]; then
  echo "Refusing to replace the installed app with a cross build" >&2
  exit 1
fi

# Release builds embed their tag for in-app updates; untagged builds are
# development builds and never check for updates.
RELEASE_TAG="${DROPDRAWER_RELEASE_TAG:-}"
if [[ -n "$RELEASE_TAG" ]]; then
  "$ROOT_DIR/scripts/check_release_tag.sh" "$RELEASE_TAG"
  if [[ "$APPLE_DEVELOPMENT" != true ]]; then NOTARIZE=true; fi
  if [[ "$NOTARIZE" == true && -z "${APPLE_NOTARY_PROFILE:-}" && ( -z "${APPLE_ID:-}" || -z "${APPLE_TEAM_ID:-}" || -z "${APPLE_APP_PASSWORD:-}" ) ]]; then
    echo "error: tagged releases require notarization credentials" >&2
    exit 1
  fi
else
  echo "Development build: DROPDRAWER_RELEASE_TAG is not set, so in-app updates are off in this build."
fi

# Pick the signing identity before the long build so a missing certificate
# fails fast. Apple only notarizes Developer ID builds.
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
SIGN_ID="${DROPDRAWER_SIGN_IDENTITY:-$(printf '%s\n' "$IDENTITIES" | pick_signing_identity)}"
if [[ "$APPLE_DEVELOPMENT" == true ]]; then
  if [[ "$NOTARIZE" == true || -z "${DROPDRAWER_SIGN_IDENTITY:-}" ]] ||
     ! awk -v id="$SIGN_ID" '$2 == id && /"Apple Development:/ {found=1} END {exit !found}' <<<"$IDENTITIES"; then
    echo "error: --apple-development requires an explicit Apple Development identity SHA-1 and cannot notarize" >&2
    exit 1
  fi
fi
if [[ "$NOTARIZE" == "true" ]] && ! printf '%s\n' "$IDENTITIES" | identity_is_developer_id "$SIGN_ID"; then
  echo "error: notarization needs a Developer ID Application certificate; ${SIGN_ID:-no identity} is not one" >&2
  exit 1
fi

echo "[1/5] Building native Rust P2P engine (release)..."
# The SIMD proc macro in curve25519-dalek fails to load when cross-compiling
# from Apple silicon. Native Intel builds retain the default optimized backend.
if [[ "$ARCH" == x86_64 && "$(uname -m)" == arm64 ]]; then
  export CARGO_TARGET_X86_64_APPLE_DARWIN_RUSTFLAGS="${CARGO_TARGET_X86_64_APPLE_DARWIN_RUSTFLAGS:+$CARGO_TARGET_X86_64_APPLE_DARWIN_RUSTFLAGS }"'--cfg=curve25519_dalek_backend="serial"'
fi
if [[ "$ARCH" == arm64 && "$(uname -m)" == arm64 ]]; then
  # Preserve the native ARM linker defaults used by existing releases.
  cargo build --release --locked -p p2p-core
  DYLIB="$ROOT_DIR/target/release/libdropdrawer_p2p.dylib"
else
  MACOSX_DEPLOYMENT_TARGET=12.0 cargo build --release --locked -p p2p-core --target "$RUST_TARGET"
  DYLIB="$ROOT_DIR/target/$RUST_TARGET/release/libdropdrawer_p2p.dylib"
fi

echo "[2/5] Building Flutter macOS Release app..."
(cd app && flutter pub get --enforce-lockfile)
SNE_MANIFEST=$(ruby -rjson -ruri -e '
  config = File.expand_path("app/.dart_tool/package_config.json")
  package = JSON.parse(File.read(config))["packages"].find { |p| p["name"] == "super_native_extensions" }
  puts File.join(URI::DEFAULT_PARSER.unescape(URI.join("file://" + config, package.fetch("rootUri")).path), "rust/Cargo.toml")
')
SNE_TARGET_DIR="$ROOT_DIR/app/build/macos/Build/Intermediates.noindex/Pods.build/Release/super_native_extensions.build"
if [[ -f "$SNE_MANIFEST" ]]; then
  echo "  Pre-building super_native_extensions ($ARCH release)..."
  CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_PANIC=unwind \
    cargo build --manifest-path "$SNE_MANIFEST" -p super_native_extensions --release \
    --target "$RUST_TARGET" --target-dir "$SNE_TARGET_DIR"
fi
# Apply the same architecture to Runner, Pods and Flutter native assets.
config=$(mktemp -d)
trap 'rm -f "$config/arch.xcconfig"; rmdir "$config"' EXIT
printf 'ARCHS = %s\nONLY_ACTIVE_ARCH = NO\n' "$ARCH" > "$config/arch.xcconfig"
(cd "$ROOT_DIR/app" && flutter analyze --no-pub && XCODE_XCCONFIG_FILE="$config/arch.xcconfig" CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_PANIC=unwind flutter build macos --no-pub --release \
  "--dart-define=DROPDRAWER_RELEASE_TAG=$RELEASE_TAG")

RAW_APP="$ROOT_DIR/app/build/macos/Build/Products/Release/dropdrawer_app.app"
DIST_DIR="$ROOT_DIR/dist"
STAGING_DIR="$DIST_DIR/dmg_staging-$PACKAGE_ARCH"
APP_BUNDLE="$DIST_DIR/$PACKAGE_ARCH/DropDrawer.app"
DMG_PATH="$DIST_DIR/DropDrawer-macOS-$PACKAGE_ARCH.dmg"

echo "[3/5] Preparing DropDrawer.app and embedding libdropdrawer_p2p.dylib..."
rm -rf "$APP_BUNDLE" "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$DIST_DIR/$PACKAGE_ARCH"
cp -R "$RAW_APP" "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
cp "$DYLIB" "$APP_BUNDLE/Contents/Frameworks/libdropdrawer_p2p.dylib"

# dart compile exe produces a host executable. Cross builds need the
# matching Dart SDK for the target architecture (run via Rosetta on arm64).
helper="$APP_BUNDLE/Contents/Helpers/dropdrawer-push"
if [[ "$NOTARIZE" == "true" ]]; then
  if [[ "$ARCH" != "$(uname -m)" ]]; then
    : "${DROPDRAWER_TARGET_DART:?Set this to the target SDK dart executable}"
  fi
  sdk_dart="${DROPDRAWER_TARGET_DART:-$(sed -n 's/^FLUTTER_ROOT=//p' app/macos/Flutter/ephemeral/Flutter-Generated.xcconfig)/bin/cache/dart-sdk/bin/dart}"
  bash scripts/build_macos_helper.sh "$APP_BUNDLE" "$ARCH" "$sdk_dart"
elif ! lipo "$helper" -verify_arch "$ARCH" 2>/dev/null; then
  : "${DROPDRAWER_TARGET_DART:?Set this to the target SDK dart executable}"
  (cd app && "$DROPDRAWER_TARGET_DART" compile exe tool/dropdrawer_push.dart -o "$helper")
fi

echo "[4/5] Signing DropDrawer.app..."
if [[ -n "$SIGN_ID" ]]; then
  echo "  Using certificate: $SIGN_ID"
  ENTITLEMENTS="$ROOT_DIR/app/macos/Runner/Release.entitlements"
  SIGN_FLAGS=(--force --sign "$SIGN_ID")
  if [[ "$NOTARIZE" == "true" ]]; then
    SIGN_FLAGS+=(--options runtime --timestamp)
    codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/Helpers/dropdrawer-runtime"
    codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/Frameworks/dropdrawer-push.dylib"
  fi
  codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/Helpers/dropdrawer-push"
  codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/Frameworks/libdropdrawer_p2p.dylib"
  codesign "${SIGN_FLAGS[@]}" --deep --entitlements "$ENTITLEMENTS" "$APP_BUNDLE"

  # Re-seal the outer bundle with a requirement that names the team instead
  # of this one certificate (see designated_requirement in macos_signing.sh).
  TEAM_ID="${DROPDRAWER_TEAM_ID:-$(team_id_of_signed "$APP_BUNDLE/Contents/Frameworks/libdropdrawer_p2p.dylib")}"
  if valid_team_id "$TEAM_ID"; then
    BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist")"
    codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS" \
      -r="$(designated_requirement "$BUNDLE_ID" "$TEAM_ID")" "$APP_BUNDLE"
    echo "  Designated requirement pins team $TEAM_ID"
  elif [[ "$NOTARIZE" == "true" ]]; then
    echo "error: could not read the Apple team ID from the certificate (set DROPDRAWER_TEAM_ID)" >&2
    exit 1
  else
    echo "  warning: no team ID found; keeping the certificate-specific requirement"
  fi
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
if [[ "$NOTARIZE" == "true" ]]; then
  "$ROOT_DIR/scripts/check_macos_bundle.sh" "$APP_BUNDLE" "$ARCH" "$SIGN_ID" "$TEAM_ID"
else
  "$ROOT_DIR/scripts/check_macos_bundle.sh" "$APP_BUNDLE" "$ARCH"
fi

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

if [[ "$APPLE_DEVELOPMENT" == true ]]; then
  codesign --force --timestamp=none --sign "$SIGN_ID" "$DMG_PATH"
  codesign --verify --strict "$DMG_PATH"
fi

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
