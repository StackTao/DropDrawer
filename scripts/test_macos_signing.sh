#!/usr/bin/env bash
# Tests for scripts/macos_signing.sh. Run: scripts/test_macos_signing.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=macos_signing.sh
source "$ROOT_DIR/scripts/macos_signing.sh"

failures=0
check() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name: expected [$expected], got [$actual]"
    failures=$((failures + 1))
  fi
}

both='  1) AAAA1111 "Apple Development: someone@example.com (MEMBER1)"
  2) BBBB2222 "Developer ID Application: Example Ltd (TEAM123456)"
     2 valid identities found'
dev_only='  1) AAAA1111 "Apple Development: someone@example.com (MEMBER1)"
     1 valid identities found'
none='     0 valid identities found'

check "prefers Developer ID over Apple Development" "BBBB2222" \
  "$(printf '%s\n' "$both" | pick_signing_identity)"
check "falls back to Apple Development" "AAAA1111" \
  "$(printf '%s\n' "$dev_only" | pick_signing_identity)"
check "no identity gives empty output" "" \
  "$(printf '%s\n' "$none" | pick_signing_identity)"

check "empty identity is not Developer ID" "no" \
  "$(printf '%s\n' "$both" | identity_is_developer_id '' && echo yes || echo no)"
check "Developer ID identity is recognised" "yes" \
  "$(printf '%s\n' "$both" | identity_is_developer_id BBBB2222 && echo yes || echo no)"
check "Developer ID identity is recognised by name" "yes" \
  "$(printf '%s\n' "$both" | identity_is_developer_id 'Developer ID Application: Example' && echo yes || echo no)"
check "Apple Development identity is not Developer ID" "no" \
  "$(printf '%s\n' "$both" | identity_is_developer_id AAAA1111 && echo yes || echo no)"

check "designated requirement pins bundle and team" \
  'designated => identifier "com.example.app" and anchor apple generic and certificate leaf[subject.OU] = "TEAM123456"' \
  "$(designated_requirement com.example.app TEAM123456)"

subject='subject=
    commonName                = Apple Development: someone@example.com (MEMBER1)
    organizationalUnitName    = TEAM123456
    organizationName          = Example
    countryName               = US'
check "team ID is read from the certificate subject" "TEAM123456" \
  "$(printf '%s\n' "$subject" | team_id_from_subject)"
check "missing OU gives empty team" "" \
  "$(printf 'subject=\n    commonName = x\n' | team_id_from_subject)"

check "rejects a team ID with unexpected characters" "no" \
  "$(valid_team_id 'TEAM"; rm -rf /' && echo yes || echo no)"
check "accepts a ten character team ID" "yes" \
  "$(valid_team_id TEAM123456 && echo yes || echo no)"

if [[ "$failures" -ne 0 ]]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all macOS signing tests passed"
