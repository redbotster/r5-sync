#!/bin/bash
# Builds R5 Sync.app into ./build and (optionally) installs it to /Applications.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP="build/R5 Sync.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/R5Sync "$APP/Contents/MacOS/R5Sync"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>R5 Sync</string>
  <key>CFBundleDisplayName</key><string>R5 Sync</string>
  <key>CFBundleIdentifier</key><string>local.r5sync</string>
  <key>CFBundleExecutable</key><string>R5Sync</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key><string>R5 Sync reads photos from your connected camera.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>R5 Sync copies photos from memory cards.</string>
  <key>NSPhotoLibraryUsageDescription</key><string>R5 Sync adds your picks to albums in Photos when you ask it to.</string>
  <key>NSPhotoLibraryAddUsageDescription</key><string>R5 Sync adds your picks to Photos when you ask it to.</string>
</dict></plist>
PLIST
# Ad-hoc sign with an identifier-based requirement so macOS privacy permissions survive rebuilds.
codesign --force --deep -s - -i local.r5sync -r='designated => identifier "local.r5sync"' "$APP"
echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
  rm -rf "/Applications/R5 Sync.app"
  cp -R "$APP" /Applications/
  echo "Installed to /Applications/R5 Sync.app"
  if ln -sf "/Applications/R5 Sync.app/Contents/MacOS/R5Sync" /usr/local/bin/r5sync 2>/dev/null; then
    echo "Linked r5sync → /usr/local/bin/r5sync"
  else
    echo "Tip: sudo ln -sf \"/Applications/R5 Sync.app/Contents/MacOS/R5Sync\" /usr/local/bin/r5sync"
  fi
fi
