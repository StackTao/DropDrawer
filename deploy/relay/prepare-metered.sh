#!/bin/sh
# Run inside an empty build directory. Never edit a Cargo cache or checkout.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
test ! -e Cargo.toml
archive=iroh-relay-1.5.0.crate
digest=aef6e9c979c78b0dadf6a2aac4ff629c4ffb91ec34586275673524248dc72f55
if [ -n "${IROH_RELAY_ARCHIVE:-}" ]; then
  cp "$IROH_RELAY_ARCHIVE" "$archive"
else
  curl -fsSL "https://static.crates.io/crates/iroh-relay/$archive" -o "$archive"
fi
if command -v sha256sum >/dev/null; then
  printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
else
  printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c -
fi
tar xzf "$archive" --strip-components=1
cp "$here/meter.rs" src/server/meter.rs
awk '
  {print}
  /self\.metrics\.bytes_recv\.inc_by\(packet_len as u64\);/ {
    print "                super::meter::record(self.guard.endpoint_id(), packet_len as u64);"
    count++
  }
  END {if (count != 1) exit 1}
' src/server/client.rs > src/server/client.new
mv src/server/client.new src/server/client.rs
printf '\nmod meter;\n' >> src/server.rs
