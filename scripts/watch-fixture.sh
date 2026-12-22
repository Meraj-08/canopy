#!/bin/bash
# Build the W02/W03/W12 test window into a folder and check it. Never opens it.
# Usage: scripts/watch-fixture.sh [output-dir]   (default: a new temp folder)
set -euo pipefail
source_file="$(cd "$(dirname "$0")/.." && pwd)/Sources/WatchFixture/main.swift"
out="${1:-$(mktemp -d /private/tmp/canopy-watch-fixture.XXXXXX)}"
app="$out/WatchFixture.app"
[[ ! -e "$app" ]] || { echo "Already exists: $app" >&2; exit 1; }
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx14.0" "$source_file" \
    -o "$app/Contents/MacOS/WatchFixture"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WatchFixture</string>
<key>CFBundleIdentifier</key><string>dev.canopy.WatchFixture</string>
<key>CFBundleName</key><string>WatchFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/WatchFixture" --self-test --log "$out/self-test.jsonl"
echo "$app"
