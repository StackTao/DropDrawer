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
    cp "$2/DropDrawer-CLI.zip" "$2/SHA256SUMS.txt" "$tmp/"
    shift 2
else
    base=https://github.com/StackTao/DropDrawer/releases/latest/download
    for file in DropDrawer-CLI.zip SHA256SUMS.txt; do
        curl --proto '=https' --proto-redir '=https' -fsSL "$base/$file" -o "$tmp/$file"
    done
fi
if command -v sha256sum >/dev/null; then
    actual=$(sha256sum "$tmp/DropDrawer-CLI.zip")
else
    actual=$(shasum -a 256 "$tmp/DropDrawer-CLI.zip")
fi
grep -Fxq "${actual%% *}  DropDrawer-CLI.zip" "$tmp/SHA256SUMS.txt" || { echo "CLI checksum mismatch" >&2; exit 1; }
if command -v unzip >/dev/null; then
    unzip -p "$tmp/DropDrawer-CLI.zip" "$asset" > "$tmp/$asset"
elif command -v bsdtar >/dev/null; then
    bsdtar -xOf "$tmp/DropDrawer-CLI.zip" "$asset" > "$tmp/$asset"
else
    echo "Install unzip or bsdtar to extract the CLI." >&2
    exit 1
fi
chmod 700 "$tmp/$asset"
"$tmp/$asset" install "$@"
