#!/bin/zsh
# Builds build/Ablage.app (universal: Apple Silicon + Intel) and optionally a release zip.
#   ./build.sh            -> build the app only
#   ./build.sh --release  -> also build/Ablage-macOS.zip and build/Ablage-macOS.dmg
set -e
cd "$(dirname "$0")"
VERSION="${VERSION:-1.2.2}"
APP=build/Ablage.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target $arch-apple-macos14.0 \
    Sources/*.swift -o build/obj/Ablage-$arch 2>&1 | grep -v "warning:" | grep -E "error" && exit 1 || true
done
lipo -create build/obj/Ablage-arm64 build/obj/Ablage-x86_64 -output "$APP/Contents/MacOS/Ablage"
# App icon: layered Icon Composer file -> Assets.car (macOS 26 Liquid Glass) + AppIcon.icns (older macOS)
# (actool resolves relative paths against the .icon's folder, so pass absolute ones)
xcrun actool "$PWD/assets/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --app-icon AppIcon --output-partial-info-plist "$PWD/build/obj/icon.plist" \
  | grep -q "com.apple.actool.errors" && { echo "actool failed"; exit 1; } || true
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Ablage</string>
  <key>CFBundleDisplayName</key><string>Ablage</string>
  <key>CFBundleIdentifier</key><string>local.ablage.app</string>
  <key>CFBundleExecutable</key><string>Ablage</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "Built: $APP ($(lipo -archs "$APP/Contents/MacOS/Ablage"))"
# Disk image with a styled window: app on the left, Applications on the right.
make_dmg() {
  rm -rf build/dmg build/Ablage-rw.dmg build/Ablage-macOS.dmg
  mkdir -p build/dmg/.background
  cp -R "$APP" build/dmg/
  ln -s /Applications build/dmg/Applications
  cp assets/dmg-background.tiff build/dmg/.background/background.tiff
  hdiutil detach "/Volumes/Ablage" -quiet 2>/dev/null || true
  hdiutil create -volname Ablage -srcfolder build/dmg -fs HFS+ -format UDRW -quiet build/Ablage-rw.dmg
  local mnt
  mnt=$(hdiutil attach build/Ablage-rw.dmg -readwrite -noverify -noautoopen | grep -o '/Volumes/.*$' | tail -1 | sed 's/[[:space:]]*$//')
  osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "Ablage"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 548}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 112
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Ablage.app" of container window to {170, 190}
    set position of item "Applications" of container window to {490, 190}
    update without registering applications
    delay 2
    close
  end tell
end tell
APPLESCRIPT
  # Finder writes the layout (.DS_Store) asynchronously – wait for it before ejecting.
  for i in {1..20}; do [[ -f "$mnt/.DS_Store" ]] && break; sleep 0.5; done
  [[ -f "$mnt/.DS_Store" ]] || echo "warning: Finder did not save the DMG layout (allow Terminal to control Finder?)"
  sleep 1
  sync
  hdiutil detach "$mnt" -quiet
  hdiutil convert build/Ablage-rw.dmg -format UDZO -imagekey zlib-level=9 -quiet -o build/Ablage-macOS.dmg
  rm -rf build/dmg build/Ablage-rw.dmg
  echo "Release: build/Ablage-macOS.dmg"
}

if [[ "$1" == "--release" ]]; then
  rm -f build/Ablage-macOS.zip
  ditto -c -k --sequesterRsrc --keepParent "$APP" build/Ablage-macOS.zip
  echo "Release: build/Ablage-macOS.zip"
  make_dmg
fi
