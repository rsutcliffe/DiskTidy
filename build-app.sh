#!/bin/bash
# Builds "Disk Tidy.app" from this Swift package. Needs macOS 14 or later and
# Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

echo "Running the safety tests…"
swift test -j 4

echo "Building…"
swift build -j 4 -c release --product DiskTidy

APP="build/Disk Tidy.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/DiskTidy "$APP/Contents/MacOS/DiskTidy"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Disk Tidy</string>
  <key>CFBundleDisplayName</key><string>Disk Tidy</string>
  <key>CFBundleIdentifier</key><string>local.disktidy</string>
  <key>CFBundleExecutable</key><string>DiskTidy</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>Disk Tidy saves backups to the external drive you choose.</string>
</dict>
</plist>
PLIST
# macOS ties permissions to the signature. Ad-hoc ("-") changes on every build, so it asks again.
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP" >/dev/null
echo
echo "Built: $(pwd)/$APP"
echo "Open it with:  open \"$(pwd)/$APP\""
