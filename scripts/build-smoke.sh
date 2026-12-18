#!/bin/bash
# Rebuild the opt-in Accessibility test bundle separately from the product.
set -euo pipefail
cd "$(dirname "$0")/.."
app="dist/CanopyLiveSmoke.app"
mkdir -p "$app/Contents/MacOS"
swiftc -swift-version 6 -parse-as-library Sources/CanopyBrainClient/*.swift \
  Sources/Canopy/EditReviewPanel.swift scripts/*Smoke.swift -o "$app/Contents/MacOS/CanopyLiveSmoke"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CanopyLiveSmoke</string>
<key>CFBundleIdentifier</key><string>dev.canopy.CanopyLiveSmoke</string>
<key>CFBundleName</key><string>CanopyLiveSmoke</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
