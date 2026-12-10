#!/bin/sh
# Build touchmouse.app from source, install it in /Applications and open it.
#   ./install.sh              install (or update) and open
#   ./install.sh --uninstall  quit it and remove the app, its settings and its permissions
#
# Release downloads don't need this: drag touchmouse.app from the disk image to Applications.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/touchmouse.app"
[ -w /Applications ] || APP="$HOME/Applications/touchmouse.app"

osascript -e 'quit app id "com.touchmouse"' 2>/dev/null || true
pkill -x touchmouse 2>/dev/null || true

# Versions before 1.5.0 ran as a LaunchAgent; the app removes it too, but do it here first.
launchctl bootout "gui/$(id -u)/com.touchmouse" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.touchmouse.plist"
rm -rf "$HOME/Library/Application Support/touchmouse"

if [ "$1" = "--uninstall" ]; then
    rm -rf "/Applications/touchmouse.app" "$HOME/Applications/touchmouse.app"
    defaults delete com.touchmouse 2>/dev/null || true
    tccutil reset All com.touchmouse >/dev/null 2>&1 || true
    echo "Removed touchmouse, its settings and its permissions."
    exit 0
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "swiftc not found. Install the command line tools (xcode-select --install)," >&2
    echo "or download the release disk image instead." >&2
    exit 1
fi

"$DIR/build-app.sh"
mkdir -p "$(dirname "$APP")"
rm -rf "$APP"
cp -R "$DIR/dist/touchmouse.app" "$APP"
open "$APP"
echo "Installed $APP. Its window walks through the two permissions it needs."
