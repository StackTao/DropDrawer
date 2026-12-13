#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

SKIP_CARGO=0
SIM_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --skip-cargo) SKIP_CARGO=1 ;;
    --sim-only) SIM_ONLY=1 ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--skip-cargo] [--sim-only]" >&2
      exit 1
      ;;
  esac
done

# Cargo can reuse Rust objects built for a higher iOS deployment target.
IOS_MIN_VERSION=16.2
IOS_TARGET_DIR="$ROOT_DIR/target/native-ios-$IOS_MIN_VERSION"
IOS_DEV_LIB="$IOS_TARGET_DIR/aarch64-apple-ios/release/libdropdrawer_p2p.a"
IOS_SIM_ARM_LIB="$IOS_TARGET_DIR/aarch64-apple-ios-sim/release/libdropdrawer_p2p.a"
IOS_SIM_INTEL_LIB="$IOS_TARGET_DIR/x86_64-apple-ios/release/libdropdrawer_p2p.a"
IOS_SIM_LIB="$IOS_TARGET_DIR/universal-simulator/libdropdrawer_p2p.a"
MAC_LIB="$ROOT_DIR/target/aarch64-apple-darwin/release/libdropdrawer_p2p.a"
HOST_MAC_LIB="$ROOT_DIR/target/release/libdropdrawer_p2p.a"

if [[ "$SKIP_CARGO" -eq 0 ]]; then
  echo "[1/4] Ensuring Apple Rust targets are installed..."
  if [[ "$SIM_ONLY" -eq 1 ]]; then
    rustup target add aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin >/dev/null
  else
    rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin >/dev/null
  fi

  if [[ "$SIM_ONLY" -eq 0 ]]; then
    echo "[2/4] Building p2p-core staticlib for iOS device (aarch64-apple-ios)..."
    IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN_VERSION" cargo build --target-dir "$IOS_TARGET_DIR" --locked --release -p p2p-core --target aarch64-apple-ios
  fi

  echo "[3/4] Building p2p-core staticlib for iOS Simulator (arm64 + x86_64) & macOS Apple Silicon..."
  IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN_VERSION" cargo build --target-dir "$IOS_TARGET_DIR" --locked --release -p p2p-core --target aarch64-apple-ios-sim --target x86_64-apple-ios
  MACOSX_DEPLOYMENT_TARGET=15.0 cargo build --locked --release -p p2p-core --target aarch64-apple-darwin
fi

if [[ ! -f "$MAC_LIB" && -f "$HOST_MAC_LIB" ]]; then
  MAC_LIB="$HOST_MAC_LIB"
fi

# XCFrameworks take one library per platform variant. Merge only simulator
# slices, keeping device arm64 separate from simulator arm64.
mkdir -p "$(dirname "$IOS_SIM_LIB")"
xcrun lipo -create "$IOS_SIM_ARM_LIB" "$IOS_SIM_INTEL_LIB" -output "$IOS_SIM_LIB"
SIM_ARCHS="$(xcrun lipo -archs "$IOS_SIM_LIB")"
for arch in arm64 x86_64; do
  if [[ " $SIM_ARCHS " != *" $arch "* ]]; then
    echo "Missing iOS simulator architecture: $arch" >&2
    exit 1
  fi
done

OUT_DIR="$ROOT_DIR/apple/Frameworks"
HEADERS_DIR="$ROOT_DIR/target/apple_p2p_headers"
XCFRAMEWORK="$OUT_DIR/DropDrawerP2P.xcframework"

rm -rf "$HEADERS_DIR" "$XCFRAMEWORK"
mkdir -p "$OUT_DIR" "$HEADERS_DIR"

cat > "$HEADERS_DIR/dropdrawer_p2p.h" <<'EOF'
#ifndef DROPDRAWER_P2P_H
#define DROPDRAWER_P2P_H

#ifdef __cplusplus
extern "C" {
#endif

char *dropdrawer_p2p_start(const char *config_json);
char *dropdrawer_p2p_node_info(void);
char *dropdrawer_p2p_register_file(const char *req_json);
char *dropdrawer_p2p_authorize_token(const char *req_json);
char *dropdrawer_p2p_prepare_browser_share(const char *req_json);
char *dropdrawer_p2p_unregister_file(const char *item_id);
char *dropdrawer_p2p_download_file(const char *req_json);
char *dropdrawer_p2p_cancel_transfer(const char *transfer_id);
char *dropdrawer_p2p_poll_events(void);
char *dropdrawer_p2p_lan_configure(const char *req_json);
char *dropdrawer_p2p_lan_poll(void);
char *dropdrawer_p2p_lan_send(const char *req_json);
char *dropdrawer_p2p_lan_respond(const char *req_json);
char *dropdrawer_p2p_e2ee(const char *req_json);
char *dropdrawer_p2p_shutdown(void);
void dropdrawer_p2p_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif
EOF

cat > "$HEADERS_DIR/module.modulemap" <<'EOF'
module DropDrawerP2P {
    header "dropdrawer_p2p.h"
    export *
}
EOF

echo "[4/4] Packaging DropDrawerP2P.xcframework..."
XCF_ARGS=()
if [[ "$SIM_ONLY" -eq 0 ]]; then
  XCF_ARGS+=(-library "$IOS_DEV_LIB" -headers "$HEADERS_DIR")
fi
XCF_ARGS+=(-library "$IOS_SIM_LIB" -headers "$HEADERS_DIR")
XCF_ARGS+=(-library "$MAC_LIB" -headers "$HEADERS_DIR")

xcodebuild -create-xcframework "${XCF_ARGS[@]}" -output "$XCFRAMEWORK"

rm -rf "$HEADERS_DIR"
echo "Done: $XCFRAMEWORK"
