#!/bin/sh
# Install the matching CLI binary and its embedded agent skill.
set -eu
case "$(uname -s)" in Darwin) os=macos;; Linux) os=linux;; *) echo "Unsupported OS" >&2; exit 1;; esac
case "$(uname -m)" in arm64|aarch64) arch=arm64;; x86_64|amd64) arch=x64;; *) echo "Unsupported CPU" >&2; exit 1;; esac
asset="dropdrawer-$os-$arch"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "${1:-}" = --local ]; then
    cp "$2/$asset" "$2/$asset.sha256" "$tmp/"
    shift 2
else
    base=https://github.com/StackTao/DropDrawer/releases/latest/download
    for file in "$asset" "$asset.sha256"; do
        curl --proto '=https' --proto-redir '=https' -fsSL "$base/$file" -o "$tmp/$file"
    done
fi
if command -v sha256sum >/dev/null; then
    actual=$(sha256sum "$tmp/$asset")
else
    actual=$(shasum -a 256 "$tmp/$asset")
fi
[ "${actual%% *}  $asset" = "$(cat "$tmp/$asset.sha256")" ] || { echo "CLI checksum mismatch" >&2; exit 1; }
chmod 700 "$tmp/$asset"
"$tmp/$asset" install "$@"
