#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

make_dock_icon() (
    local source="$1" output="$2" metadata property scratch size
    metadata="$(LC_ALL=C /usr/bin/sips -g format -g pixelWidth -g pixelHeight -g hasAlpha "$source")"
    property() { awk -v key="$1:" '$1 == key { print $2 }' <<< "$metadata"; }
    local width height
    width="$(property pixelWidth)"
    height="$(property pixelHeight)"
    if [[ "$(property format)" != png || "$(property hasAlpha)" != yes ||
          ! "$width" =~ ^[1-9][0-9]*$ || "$width" != "$height" || "$width" -lt 1024 ]]; then
        echo "Canopy Dock icon must be a square PNG with alpha, at least 1024 px: $source" >&2
        return 1
    fi

    scratch="$(mktemp -d "${TMPDIR:-/tmp}/canopy-icon.XXXXXX")"
    trap 'rm -rf "$scratch"' EXIT
    mkdir "$scratch/Canopy.iconset"
    for size in 16 32 128 256 512; do
        /usr/bin/sips -z "$size" "$size" "$source" \
            --out "$scratch/Canopy.iconset/icon_${size}x${size}.png" > /dev/null
        /usr/bin/sips -z "$((2 * size))" "$((2 * size))" "$source" \
            --out "$scratch/Canopy.iconset/icon_${size}x${size}@2x.png" > /dev/null
    done
    /usr/bin/iconutil -c icns "$scratch/Canopy.iconset" -o "$scratch/Canopy.icns"
    mv -f "$scratch/Canopy.icns" "$output"
)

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
        make_dock_icon Resources/CanopyIcon.png "$bundle/Contents/Resources/Canopy.icns"
        plist="$bundle/Contents/Info.plist"
        plutil -insert CFBundleIconFile -string Canopy.icns "$plist"
        plutil -insert NSScreenCaptureUsageDescription -string "Capture a selected poster region or share a checked app window with your configured planner during Live mode." "$plist"
        plutil -insert NSCameraUsageDescription -string "Play rock paper scissors using hand poses on this Mac." "$plist"
        plutil -insert NSMicrophoneUsageDescription -string "Record a voice command or listen for commands while Live mode is on." "$plist"
        plutil -insert NSSpeechRecognitionUsageDescription -string "Transcribe recorded commands using Apple Speech." "$plist"
        if [[ -n "${CANOPY_WHISPER_DIR:-}" ]]; then
            model="$CANOPY_WHISPER_DIR/ggml-base.bin"
            [[ "$(shasum "$model" | cut -d' ' -f1)" == 465707469ff3a37a2b9b8d8f89f2f99de7299dac ]] || exit 1
            mkdir -p "$bundle/Contents/Resources"
            cp "$model" "$bundle/Contents/Resources/"
            cp "$CANOPY_WHISPER_DIR/LICENSE" "$bundle/Contents/Resources/whisper-license.txt"
            cp "$CANOPY_WHISPER_DIR/build/bin/whisper-cli" "$bundle/Contents/MacOS/"
            codesign --force --sign - "$bundle/Contents/MacOS/whisper-cli"
        fi
    fi
    codesign --force --sign - "$bundle"
    codesign --verify --strict "$bundle"
done
