#!/bin/bash
set -euo pipefail

# Offline packaging verification suite.
# Runs strictly inside a private mktemp -d directory; never touches dist/, main,
# installed apps, network, Keychain, or real signing certificates.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
STAGE_SCRIPT="$SCRIPT_DIR/bundle-stage-runtime.sh"
BUNDLE_SCRIPT="$SCRIPT_DIR/bundle.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/canopy-bundle-test.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0

assert_ok() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "[PASS] $label"
        PASS=$((PASS + 1))
    else
        echo "[FAIL] $label (expected exit 0)"
        FAIL=$((FAIL + 1))
    fi
}

assert_fail() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "[FAIL] $label (expected non-zero exit)"
        FAIL=$((FAIL + 1))
    else
        echo "[PASS] $label"
        PASS=$((PASS + 1))
    fi
}

# 1. Stage brain/ only into private temp directory and verify manifest + checksums.
STAGE_1="$TMP_ROOT/stage-brain/Resources"
assert_ok "stage brain-only succeeds" \
    "$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$STAGE_1" --skip-runtime-copy --bundle-version 0.2 --json
assert_ok "runtime-manifest.json created" test -f "$STAGE_1/runtime-manifest.json"
assert_ok "SHA256SUMS created" test -f "$STAGE_1/SHA256SUMS"
assert_ok "tests/ excluded from staged brain" test ! -d "$STAGE_1/brain/tests"
assert_ok "manifest verification passes on clean stage" \
    "$STAGE_SCRIPT" --dest "$STAGE_1" --verify-manifest --json

# 2. Tamper detection: modifying a staged file must fail --verify-manifest.
STAGE_2="$TMP_ROOT/stage-tamper/Resources"
mkdir -p "$(dirname "$STAGE_2")"
cp -R "$STAGE_1" "$STAGE_2"
printf '# tampered\n' >> "$STAGE_2/brain/src/canopy_brain/__init__.py"
assert_fail "tampered file fails SHA256SUMS verification" \
    "$STAGE_SCRIPT" --dest "$STAGE_2" --verify-manifest --json

# 3. Path traversal rejection in SHA256SUMS.
STAGE_3="$TMP_ROOT/stage-traversal/Resources"
mkdir -p "$(dirname "$STAGE_3")"
cp -R "$STAGE_1" "$STAGE_3"
printf '0000000000000000000000000000000000000000000000000000000000000000  ../escape.txt\n' >> "$STAGE_3/SHA256SUMS"
assert_fail "path traversal entry rejected in SHA256SUMS" \
    "$STAGE_SCRIPT" --dest "$STAGE_3" --verify-manifest --json

# 4. Forbidden secret file rejection.
STAGE_4="$TMP_ROOT/stage-secret/Resources"
mkdir -p "$(dirname "$STAGE_4")"
cp -R "$STAGE_1" "$STAGE_4"
printf 'OPENAI_API_KEY=sk-fake0000000000000000000000000\n' > "$STAGE_4/brain/.env"
assert_fail "secret .env file fails hygiene audit" \
    "$STAGE_SCRIPT" --dest "$STAGE_4" --verify-manifest --json

# 5. Machine-specific absolute path rejection (and explicit --allow-dev-paths opt-in).
STAGE_5="$TMP_ROOT/stage-abspath/Resources"
mkdir -p "$(dirname "$STAGE_5")"
cp -R "$STAGE_1" "$STAGE_5"
mkdir -p "$STAGE_5/python"
printf 'home = /Users/someone/dev/python3.11/bin\n' > "$STAGE_5/python/pyvenv.cfg"
assert_fail "machine-specific absolute path rejected by default" \
    "$STAGE_SCRIPT" --dest "$STAGE_5" --verify-manifest --json
assert_ok "machine-specific absolute path allowed only with --allow-dev-paths" \
    "$STAGE_SCRIPT" --dest "$STAGE_5" --verify-manifest --allow-dev-paths --json

# 6. bundle.sh --dry-run preserves dev bundle contract without creating dist/.
assert_ok "bundle.sh --dry-run --json succeeds" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_ROOT/nonexistent-dist" --dry-run --json
assert_ok "dry-run did not create bundle dir" test ! -d "$TMP_ROOT/nonexistent-dist"

# 7. Synthetic Canopy.app + FieldNotes.app verification with manifest + notary gates.
SYNTH="$TMP_ROOT/synth-dist"
for name in Canopy FieldNotes; do
    app="$SYNTH/$name.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cat > "$app/Contents/MacOS/$name" <<'SH'
#!/bin/sh
exit 0
SH
    chmod +x "$app/Contents/MacOS/$name"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>dev.canopy.$name</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
    if [[ "$name" == "Canopy" ]]; then
        cp "$REPO_ROOT/Resources/hindi.gbnf" "$app/Contents/Resources/"
        touch "$app/Contents/Resources/Canopy.icns"
        printf 'icon' > "$app/Contents/Resources/Canopy.icns"
        plutil -insert CFBundleIconFile -string Canopy.icns "$app/Contents/Info.plist"
        plutil -insert NSMicrophoneUsageDescription -string "Mic test." "$app/Contents/Info.plist"
        plutil -insert NSScreenCaptureUsageDescription -string "Screen test." "$app/Contents/Info.plist"
        plutil -insert NSCameraUsageDescription -string "Camera test." "$app/Contents/Info.plist"
        plutil -insert NSSpeechRecognitionUsageDescription -string "Speech test." "$app/Contents/Info.plist"
        "$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$app/Contents/Resources" --skip-runtime-copy >/dev/null
    fi
    codesign --force --sign - "$app" >/dev/null 2>&1
done

assert_ok "bundle.sh --verify-only --verify-manifest --check-notary passes on synthetic ad-hoc bundle" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$SYNTH" --verify-only --verify-manifest --check-notary --json

# 8. JSON output check for notary warnings (honest ad-hoc status).
NOTARY_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$SYNTH" --verify-only --verify-manifest --check-notary --json)"
assert_ok "ad-hoc bundle reports notary/hardened-runtime warning honestly" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["signing_class"] == "ad-hoc", d["signing_class"]
ids = {c["id"]: c["status"] for c in d["checks"]}
assert ids.get("bundle_manifest_verify") == "pass", ids.get("bundle_manifest_verify")
assert ids.get("notary_hardened_runtime_Canopy") == "warn", ids.get("notary_hardened_runtime_Canopy")
assert ids.get("notary_stapler_Canopy") == "warn", ids.get("notary_stapler_Canopy")
' "$NOTARY_JSON"

# 10. Public certifi/cacert.pem allowed (without PRIVATE KEY); other .pem rejected.
STAGE_PEM="$TMP_ROOT/stage-pem/Resources"
mkdir -p "$(dirname "$STAGE_PEM")"
cp -R "$STAGE_1" "$STAGE_PEM"
mkdir -p "$STAGE_PEM/python/lib/python3.12/site-packages/certifi"
printf 'PUBLIC TEST CERT PLACEHOLDER\n' > "$STAGE_PEM/python/lib/python3.12/site-packages/certifi/cacert.pem"
assert_ok "public certifi/cacert.pem allowed after --refresh-checksums" \
    "$STAGE_SCRIPT" --dest "$STAGE_PEM" --refresh-checksums --json
printf 'NOT A CERTIFI BUNDLE\n' > "$STAGE_PEM/python/lib/python3.12/site-packages/other.pem"
assert_fail "non-certifi .pem rejected by hygiene audit" \
    "$STAGE_SCRIPT" --dest "$STAGE_PEM" --verify-manifest --json

# 11. Mock relocatable Python 3.11+ staging check using a lightweight wrapper (never copies Homebrew).
if command -v python3.11 >/dev/null 2>&1; then
    PY11="$(command -v python3.11)"
    MOCK_PY="$TMP_ROOT/mock-python"
    mkdir -p "$MOCK_PY/bin" "$MOCK_PY/lib"
    cat > "$MOCK_PY/bin/python3" <<PYWRAP
#!/bin/sh
exec "$PY11" "\$@"
PYWRAP
    chmod +x "$MOCK_PY/bin/python3"
    STAGE_PY="$TMP_ROOT/stage-mock-py/Resources"
    # Note: --allow-dev-paths because the mock wrapper references Homebrew's python3.11 path.
    assert_ok "mock Python 3.11 staging validates version and writes manifest" \
        "$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$STAGE_PY" --python-runtime "$MOCK_PY" --allow-dev-paths --json
    assert_ok "manifest records python.bundled=true and version >= 3.11" \
        /usr/bin/python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
assert m["python"]["bundled"] is True
assert m["python"]["path"] == "python/bin/python3"
assert m["python"]["version"].startswith("3.11")
' "$STAGE_PY/runtime-manifest.json"
fi

echo "Offline packaging tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
