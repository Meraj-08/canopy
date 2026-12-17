#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Ad hoc remains the default; reuse a developer identity for upgrade testing.
signing_identity="${CANOPY_CODESIGN_IDENTITY:--}"
swift build -c release
bin=$(swift build -c release --show-bin-path)
for name in Canopy FieldNotes; do
    bundle="dist/$name.app"
    mkdir -p "$bundle/Contents/MacOS"
    cp "$bin/$name" "$bundle/Contents/MacOS/$name"
    cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>dev.canopy.$name</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
    if [[ "$name" == Canopy ]]; then
        mkdir -p "$bundle/Contents/Resources"
        cp Resources/hindi.gbnf "$bundle/Contents/Resources/"
        plist="$bundle/Contents/Info.plist"
        plutil -insert NSScreenCaptureUsageDescription -string "Capture only the region you select for a local poster." "$plist"
        plutil -insert NSCameraUsageDescription -string "Play rock paper scissors using hand poses on this Mac." "$plist"
        plutil -insert NSMicrophoneUsageDescription -string "Record a short voice command for review." "$plist"
        plutil -insert NSSpeechRecognitionUsageDescription -string "Transcribe recorded commands using Apple Speech." "$plist"
        if [[ -n "${CANOPY_WHISPER_DIR:-}" ]]; then
            model="$CANOPY_WHISPER_DIR/ggml-base.bin"
            [[ "$(shasum "$model" | cut -d' ' -f1)" == 465707469ff3a37a2b9b8d8f89f2f99de7299dac ]] || exit 1
            mkdir -p "$bundle/Contents/Resources"
            cp "$model" "$bundle/Contents/Resources/"
            cp "$CANOPY_WHISPER_DIR/LICENSE" "$bundle/Contents/Resources/whisper-license.txt"
            cp "$CANOPY_WHISPER_DIR/build/bin/whisper-cli" "$bundle/Contents/MacOS/"
            codesign --force --sign "$signing_identity" "$bundle/Contents/MacOS/whisper-cli"
        fi
    fi
    codesign --force --sign "$signing_identity" "$bundle"
    codesign --verify --strict "$bundle"
done
