#!/bin/sh
# Compile the exact production patch and exercise both relay and account APIs.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export DROPDRAWER_RELAY_USAGE_DIR="$work/usage"
mkdir "$work/usage"
(
  cd "$work"
  sh "$here/prepare-metered.sh"
  cp "$here/meter-smoke.rs" src/meter-smoke.rs
  cat >> Cargo.toml <<'TOML'

[[bin]]
name = "meter-smoke"
path = "src/meter-smoke.rs"
required-features = ["server"]
TOML
  export CARGO_PROFILE_DEV_DEBUG=0
  export CARGO_TARGET_DIR="$here/../../target/relay-meter"
  cargo build --locked -j1 --features server --bin iroh-relay --bin meter-smoke
  cargo run --locked -j1 --features server --bin meter-smoke
)
cd "$here/../.."
cargo test -j1 --locked -p dropdrawer-server --test billing -- --ignored --exact metered_relay_account_usage
