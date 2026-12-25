#!/bin/bash
# Local only. Uses this Mac's Homebrew Python and offline dependency cache.
set -euo pipefail
cd "$(dirname "$0")/.."
base="$(mktemp -d /private/tmp/canopy-plan-build.XXXXXXXX)"
mkdir "$base/source"
git archive HEAD | tar -x -C "$base/source"
cd "$base/source"
# Stage a separate app identity without editing the checkout or installed app.
python3 - <<'PY'
from pathlib import Path
pairs = {
    'dev.canopy.Canopy': 'dev.canopy.planTest.Canopy',
    'com.canopy.brain.apikeys': 'com.canopy.planTest.brain.apikeys',
    'com.canopy.app-notes': 'com.canopy.planTest.app-notes',
    'Application Support/Canopy': 'Application Support/Canopy Plan Test',
    'Library/Logs/Canopy': 'Library/Logs/Canopy Plan Test',
    'path: "Canopy"': 'path: "Canopy Plan Test"',
    '["Canopy",': '["Canopy Plan Test",',
    '"Application Support", "Canopy"': '"Application Support", "Canopy Plan Test"',
    'directory("Canopy",': 'directory("Canopy Plan Test",',
    '"Canopy/Writer"': '"Canopy Plan Test/Writer"',
    'Canopy/Drafts': 'Canopy Plan Test/Drafts',
    'Canopy/Exports': 'Canopy Plan Test/Exports',
    '["CANOPY_DATA_ROOT_NAME"] ?? "Canopy"': '["CANOPY_DATA_ROOT_NAME"] ?? "Canopy Plan Test"',
}
for path in Path('Sources').rglob('*.swift'):
    s = path.read_text()
    for original, separate in pairs.items():
        s = s.replace(original, separate)
    path.write_text(s)
# Plan sign-ins must never land in the installed app's folder.
path = Path("brain/src/canopy_brain/subscription_isolation.py")
original = '"CANOPY_DATA_ROOT_NAME", "Canopy")'
if path.read_text().count(original) != 1:
    raise SystemExit("The plan data folder default changed. Update this script.")
path.write_text(path.read_text().replace(original, '"CANOPY_DATA_ROOT_NAME", "Canopy Plan Test")'))
for name in ("mcp_server", "doctor_readiness", "whisper_model"):
    path = Path("brain/src/canopy_brain") / (name + ".py")
    path.write_text(path.read_text().replace("Application Support/Canopy", "Application Support/Canopy Plan Test")
                    .replace("dev.canopy.Canopy", "dev.canopy.planTest.Canopy")
                    .replace('"Application Support" / "Canopy"', '"Application Support" / "Canopy Plan Test"'))
PY
export CANOPY_BUNDLE_ID_PREFIX=dev.canopy.planTest
/private/tmp/canopy-spec/swift-slot /bin/bash scripts/bundle.sh --bundle-dir "$base/output"
app="$base/output/Canopy Plan Test.app"
mv "$base/output/Canopy.app" "$app"
res="$app/Contents/Resources"
mkdir -p "$res/brain"
cp -R brain/src "$res/brain/"
/opt/homebrew/bin/python3.13 -m venv --without-pip --copies "$res/python"
uv pip install --offline --link-mode copy --python "$res/python/bin/python3" httpx websockets
plutil -replace CFBundleName -string 'Canopy Plan Test' "$app/Contents/Info.plist"
codesign --force --deep --sign - "$app"
chmod -R a-w "$res/python" "$res/brain"
codesign --verify --deep --strict "$app"
PYTHONPATH="$res/brain/src" PYTHONDONTWRITEBYTECODE=1 "$res/python/bin/python3" -c 'import canopy_brain.cli, canopy_brain.codex_device, httpx, websockets'
printf '%s\n' "$app"
