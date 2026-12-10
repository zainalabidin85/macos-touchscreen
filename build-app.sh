#!/bin/sh
# Build touchmouse.app into dist/.
#   ./build-app.sh              for this Mac only
#   ./build-app.sh --universal  Apple Silicon + Intel (used for releases)
#
# Signing: with the "touchmouse Code Signing" certificate in the keychain (or the identity
# named by TOUCHMOUSE_SIGN_IDENTITY), every build has the same code identity, so macOS keeps
# the Accessibility and Input Monitoring permissions across updates. Without it the app is
# ad-hoc signed, and each new build needs the permissions granted again.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(sed -n 's/^let touchmouseVersion = "\(.*\)"/\1/p' "$DIR/touchmouse.swift")"
APP="$DIR/dist/touchmouse.app"
IDENTITY="${TOUCHMOUSE_SIGN_IDENTITY:-touchmouse Code Signing}"
TMP="$(mktemp -d)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [ "$1" = "--universal" ]; then
    # macOS 13 is the oldest target whose Swift runtime ships in the OS.
    for arch in arm64 x86_64; do
        swiftc -O -target "$arch-apple-macos13.0" "$DIR/touchmouse.swift" -o "$TMP/touchmouse-$arch"
    done
    lipo -create "$TMP/touchmouse-arm64" "$TMP/touchmouse-x86_64" -output "$APP/Contents/MacOS/touchmouse"
else
    swiftc -O -target "$(uname -m)-apple-macos13.0" "$DIR/touchmouse.swift" -o "$APP/Contents/MacOS/touchmouse"
fi
rm -rf "$TMP"

cp "$DIR/AppIcon.icns" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.touchmouse</string>
    <key>CFBundleName</key><string>touchmouse</string>
    <key>CFBundleDisplayName</key><string>touchmouse</string>
    <key>CFBundleExecutable</key><string>touchmouse</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict>
</plist>
PLIST

if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
    codesign -s "$IDENTITY" -f --identifier com.touchmouse "$APP"
else
    echo "warning: no \"$IDENTITY\" certificate; ad-hoc signing (permissions reset with each build)" >&2
    codesign -s - -f --identifier com.touchmouse "$APP"
fi
echo "Built $APP ($VERSION)"
