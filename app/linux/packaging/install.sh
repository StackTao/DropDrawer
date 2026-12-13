#!/usr/bin/env bash
# Installs DropDrawer for the current user, without root:
#   ~/.local/lib/dropdrawer/        the app (this folder's DropDrawer/)
#   ~/.local/bin/dropdrawer           a link to start it from a terminal
#   ~/.local/share/applications/      the menu entry
#   ~/.local/share/icons/hicolor/     the icon
# Run it again to update; run with --uninstall to remove everything above.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ID="com.dropdrawer.DropDrawer"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
APP_DIR="$HOME/.local/lib/dropdrawer"
LEGACY_DIR="$DATA_HOME/dropdrawer"
BIN_LINK="$HOME/.local/bin/dropdrawer"
DESKTOP_FILE="$DATA_HOME/applications/$APP_ID.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/512x512/apps/$APP_ID.png"

refresh_caches() {
  command -v update-desktop-database >/dev/null 2>&1 &&
    update-desktop-database -q "$DATA_HOME/applications" || true
  command -v gtk-update-icon-cache >/dev/null 2>&1 &&
    gtk-update-icon-cache -q -t "$DATA_HOME/icons/hicolor" || true
}

if [[ "$(realpath -m "$LEGACY_DIR")" == "$(realpath -m "$APP_DIR")" ]]; then
  echo "Cannot install or uninstall in the application data directory: $LEGACY_DIR" >&2
  exit 1
fi
if [[ -L "$APP_DIR" ]]; then
  echo "Cannot manage $APP_DIR: the installation directory is a symbolic link." >&2
  exit 1
fi

if [[ "${1:-}" == "--uninstall" ]]; then
  if [[ "$(readlink "$LEGACY_DIR/dropdrawer" || true)" == "$APP_DIR/dropdrawer" ]]; then
    rm -f "$LEGACY_DIR/dropdrawer"
  fi
  # Only remove the shipped entries, even if the user saved files here.
  if [[ -f "$APP_DIR/dropdrawer-push" ]]; then rm -f "$APP_DIR/dropdrawer-push"; fi
  rm -rf "$APP_DIR/dropdrawer" "$APP_DIR/data" "$APP_DIR/lib"
  rmdir "$APP_DIR" 2>/dev/null || true
  rm -f "$BIN_LINK" "$DESKTOP_FILE" "$ICON_FILE"
  rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/$APP_ID.desktop"
  refresh_caches
  echo "DropDrawer removed. Your drawer files in ~/Downloads/DropDrawer are kept."
  exit 0
fi

if [[ ! -x "$HERE/DropDrawer/dropdrawer" ]]; then
  echo "error: run this script from the unpacked DropDrawer-Linux-<arch> folder" >&2
  exit 1
fi

# Stage on the installation filesystem. Leave the old XDG data directory
# in place: preferences contain absolute paths to files shared from there.
mkdir -p "$(dirname "$APP_DIR")"
stage=$(mktemp -d "$(dirname "$APP_DIR")/.dropdrawer-install-XXXXXX")
trap 'if [[ ! -e "$stage/previous" ]]; then rm -rf "$stage"; fi' EXIT
cp -R "$HERE/DropDrawer" "$stage/new"
if [[ -e "$APP_DIR" ]]; then
  # Never discard files placed alongside a portable installation.
  if [[ ! -x "$APP_DIR/dropdrawer" || ! -f "$APP_DIR/data/icudtl.dat" ]] ||
     [[ -n "$(find "$APP_DIR" -mindepth 1 -maxdepth 1 ! -name dropdrawer ! -name data ! -name lib ! \( -type f -name dropdrawer-push \) -print -quit)" ]]; then
    echo "Cannot replace $APP_DIR: it contains files outside the application bundle." >&2
    exit 1
  fi
  mv -T "$APP_DIR" "$stage/previous"
fi
if ! mv -T "$stage/new" "$APP_DIR"; then
  if [[ -d "$stage/previous" ]]; then mv -T "$stage/previous" "$APP_DIR"; fi
  exit 1
fi
rm -rf "$stage/previous"

# Existing menu/autostart entries may still name the old binary directly.
if [[ "$(readlink "$BIN_LINK" || true)" == "$LEGACY_DIR/dropdrawer" &&
      -x "$LEGACY_DIR/dropdrawer" && -f "$LEGACY_DIR/data/icudtl.dat" ]]; then
  ln -sfnT "$APP_DIR/dropdrawer" "$LEGACY_DIR/dropdrawer"
fi

mkdir -p "$(dirname "$BIN_LINK")" "$(dirname "$DESKTOP_FILE")" "$(dirname "$ICON_FILE")"
ln -sfn "$APP_DIR/dropdrawer" "$BIN_LINK"
install -m 0644 "$HERE/$APP_ID.png" "$ICON_FILE"
# Exec must be absolute: ~/.local/bin is not always on the menu's PATH.
sed "s|^Exec=dropdrawer|Exec=\"$APP_DIR/dropdrawer\"|" "$HERE/$APP_ID.desktop" >"$DESKTOP_FILE"
chmod 0644 "$DESKTOP_FILE"
refresh_caches

echo "DropDrawer installed. Start it from your app menu, or run: $BIN_LINK"
