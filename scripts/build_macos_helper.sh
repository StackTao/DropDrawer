#!/usr/bin/env bash
# dart compile exe maps its embedded snapshot into unsigned executable pages.
# A separate Mach-O dylib can be signed and loaded with library validation on.
set -euo pipefail
contents="$1/Contents"
arch="$2"
sdk_bin="$(cd "$(dirname "$3")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -f "$tmp/helper.dill"; rmdir "$tmp"' EXIT
"$sdk_bin/dartaotruntime" "$sdk_bin/snapshots/gen_kernel_aot.dart.snapshot" \
  --aot --tfa --platform="$sdk_bin/../lib/_internal/vm_platform_product.dill" \
  --packages=app/.dart_tool/package_config.json -o "$tmp/helper.dill" app/tool/dropdrawer_push.dart
"$sdk_bin/utils/gen_snapshot" --snapshot_kind=app-aot-macho-dylib --strip \
  --macho="$contents/Frameworks/dropdrawer-push.dylib" "$tmp/helper.dill"
cp "$sdk_bin/dartaotruntime" "$contents/Helpers/dropdrawer-runtime"
clang -arch "$arch" -mmacosx-version-min=12.0 scripts/macos_helper.c -o "$contents/Helpers/dropdrawer-push"
