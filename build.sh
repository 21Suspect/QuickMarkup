#!/bin/bash
# Builds QuickMarkup.app (needs Xcode or the Command Line Tools: xcode-select --install)
#   ./build.sh            build into ./build
#   ./build.sh --install  build, copy to ~/Applications and launch
#   ./build.sh --zip      build and also create build/QuickMarkup.zip (for a release)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/QuickMarkup.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"

# Universal binary (Apple Silicon + Intel)
for ARCH in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$ARCH-apple-macos14.0" QuickMarkup.swift -o "build/QuickMarkup-$ARCH"
done
lipo -create build/QuickMarkup-arm64 build/QuickMarkup-x86_64 -output "$APP/Contents/MacOS/QuickMarkup"
rm build/QuickMarkup-arm64 build/QuickMarkup-x86_64

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>QuickMarkup</string>
<key>CFBundleIdentifier</key><string>com.local.quickmarkup</string>
<key>CFBundleName</key><string>QuickMarkup</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
<key>NSScreenCaptureUsageDescription</key><string>QuickMarkup captures the screen so you can annotate a region.</string>
</dict></plist>
PLIST

# Ad-hoc signature with a stable designated requirement, so the Screen Recording
# permission you grant survives rebuilds.
codesign --force --sign - --requirements '=designated => identifier "com.local.quickmarkup"' "$APP"
echo "Built $APP"

if [ "${1:-}" = "--zip" ]; then
  ditto -c -k --norsrc --noextattr --keepParent "$APP" build/QuickMarkup.zip   # no ._ files: they break the signature
  echo "Created build/QuickMarkup.zip"
fi

if [ "${1:-}" = "--install" ]; then
  pkill -x QuickMarkup 2>/dev/null || true
  sleep 0.5
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/QuickMarkup.app"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/QuickMarkup.app"
  echo "Installed to ~/Applications and launched. Press Cmd+Shift+2."
fi
