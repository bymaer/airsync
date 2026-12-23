#!/bin/bash
# Builds AirSync.app (ad-hoc signed) from Sources/. Requires Xcode Command Line Tools, macOS 14.2+.
set -euo pipefail
cd "$(dirname "$0")"
APP=AirSync.app
ARCHS="${ARCHS:-$(uname -m)}"   # ARCHS="arm64 x86_64" for a universal build
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
BINS=()
for a in $ARCHS; do
  swiftc -O ${SWIFTFLAGS:-} -swift-version 5 -parse-as-library -import-objc-header Sources/Atomics.h -target "$a-apple-macosx14.2" Sources/*.swift -o "build-$a"
  BINS+=("build-$a")
done
lipo -create "${BINS[@]}" -output "$APP/Contents/MacOS/AirSync"; rm -f "${BINS[@]}"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.bymaer.airsync</string>
  <key>CFBundleName</key><string>AirSync</string>
  <key>CFBundleExecutable</key><string>AirSync</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.4.12</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>AirSync captures selected apps to play their audio on your local output and chosen AirPlay speaker. No audio is saved.</string>
  <key>NSMicrophoneUsageDescription</key><string>Only used when you press Sync: AirSync listens for a few seconds to short test chirps from both speakers to line them up. Nothing is saved or sent anywhere.</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $APP"
