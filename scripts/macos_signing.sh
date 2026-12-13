#!/usr/bin/env bash
# Signing helpers shared by build_macos_release.sh and the macOS CI workflow.
# Source this file; every function reads its input from arguments or stdin.

# Prints the SHA-1 of the identity to sign with, from `security find-identity`
# output on stdin. A Developer ID Application identity wins over Apple
# Development, because only Developer ID builds can be notarized.
pick_signing_identity() {
  awk '
    /"Developer ID Application/ && !devid { devid = $2 }
    /"Apple Development/ && !dev { dev = $2 }
    END { if (devid) print devid; else if (dev) print dev }
  '
}

# Succeeds when the identity $1 (its SHA-1 or the start of its name) is a
# Developer ID Application identity, judged from `security find-identity`
# output on stdin.
identity_is_developer_id() {
  local id="$1"
  [[ -n "$id" ]] || return 1
  awk -v id="$id" '
    ($2 == id || index($0, "\"" id) > 0) && /"Developer ID Application/ { found = 1 }
    END { exit !found }
  '
}

# Prints the organisational unit (the Apple team ID) from
# `openssl x509 -noout -subject -nameopt multiline` output on stdin.
team_id_from_subject() {
  awk -F'= *' '/organizationalUnitName/ { gsub(/[[:space:]]+$/, "", $2); print $2; exit }'
}

# Apple team IDs are ten upper-case letters or digits.
valid_team_id() {
  [[ "$1" =~ ^[A-Z0-9]{10}$ ]]
}

# The designated requirement every release is signed with. It pins the
# bundle identifier and the Apple team rather than one certificate, so the
# in-app updater (which checks the running app's requirement against the new
# bundle) keeps working when the certificate is renewed or replaced by a
# Developer ID certificate of the same team.
designated_requirement() {
  local bundle_id="$1" team="$2"
  printf 'designated => identifier "%s" and anchor apple generic and certificate leaf[subject.OU] = "%s"' \
    "$bundle_id" "$team"
}

# Prints the team ID of the certificate that signed $1 (an already signed
# file), or nothing when it cannot be read.
team_id_of_signed() {
  local signed="$1" dir
  dir="$(mktemp -d)"
  if codesign -d --extract-certificates="$dir/cert" "$signed" >/dev/null 2>&1 && [[ -f "$dir/cert0" ]]; then
    openssl x509 -inform DER -in "$dir/cert0" -noout -subject -nameopt multiline 2>/dev/null | team_id_from_subject
  fi
  rm -rf "$dir"
}
