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
scripts="$(cd "$(dirname "$0")" && pwd)"
library="$contents/Frameworks/libdropdrawer_p2p.dylib"
helper="$contents/Helpers/dropdrawer-push"
if [[ -n "${3:-}" ]]; then
  source "$scripts/macos_signing.sh"
  team="$4"
  valid_team_id "$team"
  for target in "$1" "$library" "$helper" "$contents/Helpers/dropdrawer-runtime" "$contents/Frameworks/dropdrawer-push.dylib"; do
    codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$target"
    details="$(codesign -dvvv "$target" 2>&1)"
    if [[ ! "$details" =~ [(,]runtime[,)] || "$details" != *'Authority=Developer ID Application:'* || "$details" != *'Timestamp='* ]]; then
      echo "Missing hardened runtime, Developer ID or secure timestamp: $target" >&2
      exit 1
    fi
  done
  # Accessibility decisions and in-app upgrades depend on the designated requirement.
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$contents/Info.plist")"
  requirement="$(codesign -d -r- "$1" 2>&1 | sed -n '/^designated => /p')"
  expected="$(csreq -r "=$(designated_requirement "$bundle_id" "$team")" -t)"
  if [[ "$requirement" != "$expected" ]]; then
    echo "Unexpected designated requirement for $bundle_id" >&2
    exit 1
  fi
  tmp="$(mktemp -d)"
  trap 'rm -f "$tmp/probe"; rmdir "$tmp"' EXIT
  clang -arch "$arch" "$scripts/macos_runtime_probe.c" -o "$tmp/probe"
  codesign --options runtime --timestamp=none --sign "$3" "$tmp/probe"
  arch "-$arch" /usr/bin/python3 "$scripts/check_desktop_runtime.py" "$library" "$helper" --probe "$tmp/probe"
else
  arch "-$arch" /usr/bin/python3 "$scripts/check_desktop_runtime.py" "$library" "$helper"
fi
