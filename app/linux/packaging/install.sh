#!/usr/bin/env bash
# Installs DropDrawer for the current user, without root:
#   ~/.local/share/dropdrawer/        the app (this folder's DropDrawer/)
#   ~/.local/bin/dropdrawer           a link to start it from a terminal
#   ~/.local/share/applications/      the menu entry
#   ~/.local/share/icons/hicolor/     the icon
# Run it again to update; run with --uninstall to remove everything above.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ID="com.dropdrawer.DropDrawer"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
APP_DIR="$DATA_HOME/dropdrawer"
BIN_LINK="$HOME/.local/bin/dropdrawer"
DESKTOP_FILE="$DATA_HOME/applications/$APP_ID.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/512x512/apps/$APP_ID.png"

refresh_caches() {
  command -v update-desktop-database >/dev/null 2>&1 &&
    update-desktop-database -q "$DATA_HOME/applications" || true
  command -v gtk-update-icon-cache >/dev/null 2>&1 &&
    gtk-update-icon-cache -q -t "$DATA_HOME/icons/hicolor" || true
}

if [[ "${1:-}" == "--uninstall" ]]; then
  rm -rf "$APP_DIR"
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

# Replace the previous copy only once the new one is in place.
mkdir -p "$DATA_HOME"
rm -rf "$APP_DIR.new"
cp -R "$HERE/DropDrawer" "$APP_DIR.new"
rm -rf "$APP_DIR"
mv "$APP_DIR.new" "$APP_DIR"

mkdir -p "$(dirname "$BIN_LINK")" "$(dirname "$DESKTOP_FILE")" "$(dirname "$ICON_FILE")"
ln -sfn "$APP_DIR/dropdrawer" "$BIN_LINK"
install -m 0644 "$HERE/$APP_ID.png" "$ICON_FILE"
# Exec must be absolute: ~/.local/bin is not always on the menu's PATH.
sed "s|^Exec=.*|Exec=\"$APP_DIR/dropdrawer\"|" "$HERE/$APP_ID.desktop" >"$DESKTOP_FILE"
chmod 0644 "$DESKTOP_FILE"
refresh_caches

echo "DropDrawer installed. Start it from your app menu, or run: $BIN_LINK"
