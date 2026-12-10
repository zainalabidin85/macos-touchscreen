#!/bin/sh
# Build the release disk image into dist/: touchmouse.app (universal) beside an
# Applications shortcut, so installing is a drag.
#   ./package.sh
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
"$DIR/build-app.sh" --universal
VERSION="$(defaults read "$DIR/dist/touchmouse.app/Contents/Info.plist" CFBundleShortVersionString)"
NAME="touchmouse-v$VERSION-macos"
STAGE="$(mktemp -d)/touchmouse"

mkdir -p "$STAGE"
cp -R "$DIR/dist/touchmouse.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DIR/dist/$NAME.dmg"
hdiutil create -quiet -volname "touchmouse $VERSION" -srcfolder "$STAGE" -format UDZO "$DIR/dist/$NAME.dmg"
rm -rf "$(dirname "$STAGE")"
(cd "$DIR/dist" && shasum -a 256 "$NAME.dmg" > "$NAME.dmg.sha256")
echo "Built dist/$NAME.dmg"
lipo -info "$DIR/dist/touchmouse.app/Contents/MacOS/touchmouse"
