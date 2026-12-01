#!/bin/zsh
# Package build/Toolula Core.app as build/ToolulaCore-<version>.dmg (run ./build_app.sh first)
set -e
cd "$(dirname "$0")/.."
APP="build/Toolula Core.app"
[[ -d "$APP" ]] || { echo "Missing $APP, run ./build_app.sh first"; exit 1; }
VER=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
DMG="build/ToolulaCore-$VER.dmg"
STAGE=$(mktemp -d)
trap '/bin/rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Toolula Core.app"
ln -s /Applications "$STAGE/Applications"
[[ -e "$DMG" ]] && /usr/bin/trash "$DMG"
hdiutil create -volname "Toolula Core $VER" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
echo "built: $DMG ($(du -h "$DMG" | cut -f1))"
