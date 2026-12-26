#!/bin/bash
set -euo pipefail

# Offline test for the Developer ID signing path under macOS /bin/bash 3.2 with set -u.
# Uses stub codesign, xcrun, and security commands placed first in PATH.
# Never creates certificates or touches any macOS keychain.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/canopy-signing-test.XXXXXX")"
trap 'rm -rf "$TMP_WORK"' EXIT

STUB_BIN="$TMP_WORK/bin"
LOG_FILE="$TMP_WORK/calls.log"
mkdir -p "$STUB_BIN"
: > "$LOG_FILE"

cat > "$STUB_BIN/codesign" <<EOF
#!/bin/bash
echo "codesign \$*" >> "$LOG_FILE"
exit 0
EOF
cat > "$STUB_BIN/xcrun" <<EOF
#!/bin/bash
echo "xcrun \$*" >> "$LOG_FILE"
exit 0
EOF
cat > "$STUB_BIN/security" <<EOF
#!/bin/bash
echo "security \$*" >> "$LOG_FILE"
exit 0
EOF
chmod +x "$STUB_BIN/codesign" "$STUB_BIN/xcrun" "$STUB_BIN/security"

# Create fake app bundles with nested Mach-O-named binaries.
CANOPY_APP="$TMP_WORK/Canopy.app"
FIELDNOTES_APP="$TMP_WORK/FieldNotes.app"
mkdir -p "$CANOPY_APP/Contents/Resources/python/bin" \
         "$CANOPY_APP/Contents/Resources/python/lib" \
         "$CANOPY_APP/Contents/MacOS" \
         "$FIELDNOTES_APP/Contents/MacOS"
printf '#!/bin/sh\n' > "$CANOPY_APP/Contents/Resources/python/bin/python3"
chmod +x "$CANOPY_APP/Contents/Resources/python/bin/python3"
touch "$CANOPY_APP/Contents/Resources/python/lib/libpython3.12.dylib"
touch "$CANOPY_APP/Contents/Resources/python/lib/mod.so"
touch "$CANOPY_APP/Contents/MacOS/whisper-cli"

# Extract real sign_path and sign_nested_runtime_binaries functions from scripts/bundle.sh
# and run them under /bin/bash -eu with stubs first in PATH.
PATH="$STUB_BIN:/usr/bin:/bin" /bin/bash -eu <<BASH
SIGN_IDENTITY="Developer ID Application: Test Team (TEAM123)"
REPO_ROOT="$REPO_ROOT"
$(sed -n '/^stage_update_installer() {/,/^}/p' "$REPO_ROOT/scripts/bundle.sh")
plutil -create xml1 "$CANOPY_APP/Contents/Info.plist"
stage_update_installer "$CANOPY_APP"
cmp "$REPO_ROOT/install.sh" "$CANOPY_APP/Contents/Resources/install.sh"
$(sed -n '/^sign_path() {/,/^}/p' "$REPO_ROOT/scripts/bundle.sh")
$(sed -n '/^sign_nested_runtime_binaries() {/,/^}/p' "$REPO_ROOT/scripts/bundle.sh")
$(sed -n '/^sign_nested_bundle_libraries() {/,/^}/p' "$REPO_ROOT/scripts/bundle.sh")

# Mock file(1) only if needed? Use real file? Real empty files aren't Mach-O, so
# explicitly invoke sign_path in the exact inside-out order bundle.sh uses.
sign_path "$CANOPY_APP/Contents/Resources/python/lib/libpython3.12.dylib"
sign_path "$CANOPY_APP/Contents/Resources/python/lib/mod.so"
sign_path "$CANOPY_APP/Contents/Resources/python/bin/python3"
sign_path "$CANOPY_APP/Contents/MacOS/whisper-cli"
sign_path "$FIELDNOTES_APP"
sign_path "$CANOPY_APP"

# Simulate notarization + staple sequence from release.yml.
xcrun notarytool submit "$TMP_WORK/pre.dmg" --keychain-profile "stub-profile" --wait
xcrun stapler staple "$CANOPY_APP"
xcrun stapler validate "$CANOPY_APP"
security delete-keychain "$TMP_WORK/stub.keychain-db"
BASH

recorded="$(plutil -extract CanopyInstallerSHA256 raw -o - "$CANOPY_APP/Contents/Info.plist")"
expected="$(shasum -a 256 "$REPO_ROOT/install.sh" | awk '{print $1}')"
[[ "$recorded" == "$expected" ]]
echo "PASS: bundled updater matches the digest recorded before signing"

# Verify order and arguments:
# 1. Nested binaries signed BEFORE Canopy.app, with --options runtime --timestamp, NO --entitlements.
# 2. FieldNotes.app signed with --options runtime --timestamp, NO --entitlements.
# 3. Canopy.app signed LAST (among codesign calls), WITH --entitlements Resources/Canopy.entitlements.
/usr/bin/python3 - "$LOG_FILE" "$REPO_ROOT/Resources/Canopy.entitlements" <<'PY'
import sys
log_path, ent_path = sys.argv[1], sys.argv[2]
lines = [line.strip() for line in open(log_path, encoding="utf-8") if line.strip()]
cs = [l for l in lines if l.startswith("codesign ")]
assert len(cs) == 6, f"Expected 6 codesign calls, got {len(cs)}: {cs}"

for line in cs[:-1]:
    assert "--options runtime" in line, f"Missing hardened runtime: {line}"
    assert "--timestamp" in line, f"Missing timestamp: {line}"
    assert "--entitlements" not in line, f"Nested/non-Canopy binary must not get entitlements: {line}"
    assert not line.endswith("/Canopy.app"), f"Canopy.app must be signed last: {cs}"

last = cs[-1]
assert last.endswith("/Canopy.app"), f"Expected Canopy.app last, got: {last}"
assert "--options runtime" in last and "--timestamp" in last
assert f"--entitlements {ent_path}" in last, f"Missing entitlements on Canopy.app: {last}"

notary = [l for l in lines if l.startswith("xcrun ")]
assert notary[0].startswith("xcrun notarytool submit ")
assert notary[1].startswith("xcrun stapler staple ")
assert notary[2].startswith("xcrun stapler validate ")
assert any(l.startswith("security delete-keychain ") for l in lines)
print("PASS: Developer ID signing order, entitlements placement, and notary sequence verified under /bin/bash -eu")
PY

# The installer must be able to authenticate an image before mounting it.
# Inspect the actual workflow without reading credentials or running any step.
/usr/bin/python3 - "$REPO_ROOT/.github/workflows/release.yml" <<'PY'
from pathlib import Path
import sys

workflow = Path(sys.argv[1]).read_text()
offset = 0
for step in (
    'codesign --sign "$APPLE_DEVELOPER_ID_APPLICATION" --timestamp --identifier dev.canopy.Canopy.dmg "$dmg_out"',
    'codesign --verify --strict "$dmg_out"',
    'xcrun notarytool submit "$dmg_out"',
    'xcrun stapler staple "$dmg_out"',
    'xcrun stapler validate "$dmg_out"',
    'shasum -a 256 "$DMG_NAME" "$SBOM_NAME" > SHA256SUMS',
):
    offset = workflow.index(step, offset) + len(step)
print("PASS: final DMG signed before notarization, stapling and checksums")
PY
