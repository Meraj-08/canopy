#!/bin/bash
set -euo pipefail

# Offline integration test suite for install.sh against a local fake HTTP release server.
# Never touches /Applications, user settings, Keychain, network, or any running Canopy app.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_SH="$REPO_ROOT/install.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/canopy-install-test.XXXXXX")"
SERVER_PID=""

cleanup() {
    if [[ -n "$SERVER_PID" ]]; then
        kill "$SERVER_PID" >/dev/null 2>&1 || true
        wait "$SERVER_PID" >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
    echo "[PASS] $1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
    echo "[FAIL] $1" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

# Build a minimal fake DMG payload using real hdiutil.
ARCH="$(uname -m)"
FAKE_SRC="$TMP_ROOT/dmg-src"
mkdir -p "$FAKE_SRC/Canopy.app/Contents/MacOS" "$FAKE_SRC/Canopy.app/Contents/Resources"
cat > "$FAKE_SRC/Canopy.app/Contents/MacOS/Canopy" <<'BIN'
#!/bin/sh
echo "fake canopy v1.0.0"
BIN
chmod +x "$FAKE_SRC/Canopy.app/Contents/MacOS/Canopy"
cat > "$FAKE_SRC/Canopy.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.canopy.Canopy</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
</dict></plist>
PLIST
echo "v1.0.0" > "$FAKE_SRC/Canopy.app/Contents/Resources/version.txt"
/usr/bin/codesign --force --sign - "$FAKE_SRC/Canopy.app" >/dev/null 2>&1

SERVER_DIR="$TMP_ROOT/server"
mkdir -p "$SERVER_DIR/releases" "$SERVER_DIR/download/v1.0.0" "$SERVER_DIR/download/v1.0.0-bad" \
    "$SERVER_DIR/download/v1.0.0-trunc" "$SERVER_DIR/download/v1.0.6" \
    "$SERVER_DIR/download/v1.0.7" "$SERVER_DIR/download/v1.0.8" "$SERVER_DIR/download/v1.0.9"
DMG_NAME="Canopy-1.0.0-${ARCH}-adhoc.dmg"
DMG_PATH="$SERVER_DIR/download/v1.0.0/${DMG_NAME}"
/usr/bin/hdiutil create -volname "Canopy" -srcfolder "$FAKE_SRC" -ov -format UDZO "$DMG_PATH" >/dev/null
GOOD_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"

echo "${GOOD_SHA}  ${DMG_NAME}" > "$SERVER_DIR/download/v1.0.0/SHA256SUMS"

# Wrong checksum release.
cp "$DMG_PATH" "$SERVER_DIR/download/v1.0.0-bad/${DMG_NAME}"
echo "0000000000000000000000000000000000000000000000000000000000000000  ${DMG_NAME}" > "$SERVER_DIR/download/v1.0.0-bad/SHA256SUMS"

# Interrupted / truncated download release (SHA256SUMS matches full DMG, file is truncated).
head -c 512 "$DMG_PATH" > "$SERVER_DIR/download/v1.0.0-trunc/${DMG_NAME}"
echo "${GOOD_SHA}  ${DMG_NAME}" > "$SERVER_DIR/download/v1.0.0-trunc/SHA256SUMS"

# Identity failures: wrong bundle ID, post-signing tamper, release-named ad-hoc app,
# and a Developer ID team/designated-requirement mismatch (using a codesign-only fixture).
BAD_ID_SRC="$TMP_ROOT/bad-id-src"
cp -R "$FAKE_SRC" "$BAD_ID_SRC"
/usr/bin/plutil -replace CFBundleIdentifier -string "dev.canopy.Impostor" "$BAD_ID_SRC/Canopy.app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$BAD_ID_SRC/Canopy.app" >/dev/null 2>&1
BAD_ID_DMG_NAME="Canopy-1.0.6-${ARCH}-adhoc.dmg"
BAD_ID_DMG="$SERVER_DIR/download/v1.0.6/$BAD_ID_DMG_NAME"
/usr/bin/hdiutil create -volname "Canopy" -srcfolder "$BAD_ID_SRC" -ov -format UDZO "$BAD_ID_DMG" >/dev/null
echo "$(shasum -a 256 "$BAD_ID_DMG" | awk '{print $1}')  $BAD_ID_DMG_NAME" > "$SERVER_DIR/download/v1.0.6/SHA256SUMS"

TAMPERED_SRC="$TMP_ROOT/tampered-src"
cp -R "$FAKE_SRC" "$TAMPERED_SRC"
echo "changed after signing" >> "$TAMPERED_SRC/Canopy.app/Contents/Resources/version.txt"
TAMPERED_DMG_NAME="Canopy-1.0.7-${ARCH}-adhoc.dmg"
TAMPERED_DMG="$SERVER_DIR/download/v1.0.7/$TAMPERED_DMG_NAME"
/usr/bin/hdiutil create -volname "Canopy" -srcfolder "$TAMPERED_SRC" -ov -format UDZO "$TAMPERED_DMG" >/dev/null
echo "$(shasum -a 256 "$TAMPERED_DMG" | awk '{print $1}')  $TAMPERED_DMG_NAME" > "$SERVER_DIR/download/v1.0.7/SHA256SUMS"

FALSE_RELEASE_DMG_NAME="Canopy-1.0.8-localization.1-${ARCH}.dmg"
cp "$DMG_PATH" "$SERVER_DIR/download/v1.0.8/$FALSE_RELEASE_DMG_NAME"
echo "$GOOD_SHA  $FALSE_RELEASE_DMG_NAME" > "$SERVER_DIR/download/v1.0.8/SHA256SUMS"

TEAM_B_SRC="$TMP_ROOT/team-b-src"
cp -R "$FAKE_SRC" "$TEAM_B_SRC"
echo "TEAMBBBBBB" > "$TEAM_B_SRC/Canopy.app/Contents/Resources/test-team-id"
TEAM_B_DMG_NAME="Canopy-1.0.9-${ARCH}.dmg"
TEAM_B_DMG="$SERVER_DIR/download/v1.0.9/$TEAM_B_DMG_NAME"
/usr/bin/hdiutil create -volname "Canopy" -srcfolder "$TEAM_B_SRC" -ov -format UDZO "$TEAM_B_DMG" >/dev/null
echo "$(shasum -a 256 "$TEAM_B_DMG" | awk '{print $1}')  $TEAM_B_DMG_NAME" > "$SERVER_DIR/download/v1.0.9/SHA256SUMS"

# Fake pgrep executables (never running vs. always running).
PGREP_IDLE="$TMP_ROOT/pgrep-idle"
cat > "$PGREP_IDLE" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$PGREP_IDLE"

PGREP_RUNNING="$TMP_ROOT/pgrep-running"
cat > "$PGREP_RUNNING" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$PGREP_RUNNING"

# Apple-silicon-only release, plus fake uname/sysctl for Rosetta and Intel shells.
ARM_DMG_NAME="Canopy-1.0.5-arm64-adhoc.dmg"
mkdir -p "$SERVER_DIR/download/v1.0.5"
cp "$DMG_PATH" "$SERVER_DIR/download/v1.0.5/${ARM_DMG_NAME}"
echo "${GOOD_SHA}  ${ARM_DMG_NAME}" > "$SERVER_DIR/download/v1.0.5/SHA256SUMS"

X86_BIN="$TMP_ROOT/x86-bin"
mkdir -p "$X86_BIN"
cat > "$X86_BIN/uname" <<'EOF'
#!/bin/sh
[ "$1" = "-m" ] && { echo x86_64; exit 0; }
exec /usr/bin/uname "$@"
EOF
SYSCTL_ROSETTA="$TMP_ROOT/sysctl-rosetta"
printf '#!/bin/sh\necho 1\n' > "$SYSCTL_ROSETTA"
# Real Intel Macs have no sysctl.proc_translated, so sysctl fails.
SYSCTL_INTEL="$TMP_ROOT/sysctl-intel"
printf '#!/bin/sh\nexit 1\n' > "$SYSCTL_INTEL"
chmod +x "$X86_BIN/uname" "$SYSCTL_ROSETTA" "$SYSCTL_INTEL"

# Pick a free loopback port and start Python HTTP server.
PORT="$(/usr/bin/python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
BASE_URL="http://127.0.0.1:${PORT}"

# Write release JSON endpoints.
cat > "$SERVER_DIR/releases/latest" <<JSON
{
  "tag_name": "v1.0.0",
  "draft": false,
  "assets": [
    {"name": "${DMG_NAME}", "browser_download_url": "${BASE_URL}/download/v1.0.0/${DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.0/SHA256SUMS"}
  ]
}
JSON

mkdir -p "$SERVER_DIR/releases/tags"
cat > "$SERVER_DIR/releases/tags/v1.0.0" <<JSON
{
  "tag_name": "v1.0.0",
  "draft": false,
  "assets": [
    {"name": "${DMG_NAME}", "browser_download_url": "${BASE_URL}/download/v1.0.0/${DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.0/SHA256SUMS"}
  ]
}
JSON

cat > "$SERVER_DIR/releases/tags/v1.0.1" <<JSON
{
  "tag_name": "v1.0.1",
  "draft": false,
  "assets": [
    {"name": "${DMG_NAME}", "browser_download_url": "${BASE_URL}/download/v1.0.0-bad/${DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.0-bad/SHA256SUMS"}
  ]
}
JSON

cat > "$SERVER_DIR/releases/tags/v1.0.2" <<JSON
{
  "tag_name": "v1.0.2",
  "draft": false,
  "assets": [
    {"name": "${DMG_NAME}", "browser_download_url": "${BASE_URL}/download/v1.0.0-trunc/${DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.0-trunc/SHA256SUMS"}
  ]
}
JSON

cat > "$SERVER_DIR/releases/tags/v1.0.3" <<JSON
{
  "tag_name": "v1.0.3",
  "draft": false,
  "assets": [
    {"name": "${DMG_NAME}", "browser_download_url": "https://evil.example.com/${DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.0/SHA256SUMS"}
  ]
}
JSON

cat > "$SERVER_DIR/releases/tags/v1.0.4" <<JSON
{
  "tag_name": "v1.0.4",
  "draft": false,
  "assets": [
    {"name": "Canopy-1.0.4-${ARCH}.dmg", "browser_download_url": "${BASE_URL}/download/v1.0.0/${DMG_NAME}"},
    {"name": "Canopy-1.0.4-${ARCH}-adhoc.dmg", "browser_download_url": "${BASE_URL}/download/v1.0.0/${DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.0/SHA256SUMS"}
  ]
}
JSON

cat > "$SERVER_DIR/releases/tags/v1.0.5" <<JSON
{
  "tag_name": "v1.0.5",
  "draft": false,
  "assets": [
    {"name": "${ARM_DMG_NAME}", "browser_download_url": "${BASE_URL}/download/v1.0.5/${ARM_DMG_NAME}"},
    {"name": "SHA256SUMS", "browser_download_url": "${BASE_URL}/download/v1.0.5/SHA256SUMS"}
  ]
}
JSON

cat > "$SERVER_DIR/releases/tags/v1.0.6" <<JSON
{"tag_name":"v1.0.6","draft":false,"assets":[
{"name":"${BAD_ID_DMG_NAME}","browser_download_url":"${BASE_URL}/download/v1.0.6/${BAD_ID_DMG_NAME}"},
{"name":"SHA256SUMS","browser_download_url":"${BASE_URL}/download/v1.0.6/SHA256SUMS"}]}
JSON
cat > "$SERVER_DIR/releases/tags/v1.0.7" <<JSON
{"tag_name":"v1.0.7","draft":false,"assets":[
{"name":"${TAMPERED_DMG_NAME}","browser_download_url":"${BASE_URL}/download/v1.0.7/${TAMPERED_DMG_NAME}"},
{"name":"SHA256SUMS","browser_download_url":"${BASE_URL}/download/v1.0.7/SHA256SUMS"}]}
JSON
cat > "$SERVER_DIR/releases/tags/v1.0.8" <<JSON
{"tag_name":"v1.0.8","draft":false,"assets":[
{"name":"${FALSE_RELEASE_DMG_NAME}","browser_download_url":"${BASE_URL}/download/v1.0.8/${FALSE_RELEASE_DMG_NAME}"},
{"name":"SHA256SUMS","browser_download_url":"${BASE_URL}/download/v1.0.8/SHA256SUMS"}]}
JSON
cat > "$SERVER_DIR/releases/tags/v1.0.9" <<JSON
{"tag_name":"v1.0.9","draft":false,"assets":[
{"name":"${TEAM_B_DMG_NAME}","browser_download_url":"${BASE_URL}/download/v1.0.9/${TEAM_B_DMG_NAME}"},
{"name":"SHA256SUMS","browser_download_url":"${BASE_URL}/download/v1.0.9/SHA256SUMS"}]}
JSON

/usr/bin/python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$SERVER_DIR" >/dev/null 2>&1 &
SERVER_PID=$!

# Wait briefly for server readiness.
for _ in $(seq 1 20); do
    if /usr/bin/curl -sf "${BASE_URL}/releases/latest" >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done

# Test 1: Fresh install succeeds, verifies checksum, keeps fake HOME settings, prints ad-hoc first-open steps.
HOME1="$TMP_ROOT/home1"
INSTALL1="$HOME1/Applications"
SETTINGS1="$HOME1/Library/Application Support/Canopy/Conversations/history.json"
mkdir -p "$(dirname "$SETTINGS1")"
echo '{"messages":["keep-me"]}' > "$SETTINGS1"

OUT1="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --install-dir "$INSTALL1" 2>&1)" && RC1=0 || RC1=$?
if [[ "$RC1" -eq 0 && -f "$INSTALL1/Canopy.app/Contents/Resources/version.txt" \
    && "$(cat "$SETTINGS1")" == '{"messages":["keep-me"]}' \
    && "$OUT1" == *"Checksum verified"* \
    && "$OUT1" == *"ad-hoc signed"* \
    && "$OUT1" == *"Open Anyway"* ]]; then
    pass "fresh install succeeds, verifies SHA256SUMS, preserves settings, explains ad-hoc first-open"
else
    fail "fresh install failed (rc=$RC1): $OUT1"
fi

# Test 2: Upgrade replaces Canopy.app while preserving existing settings.
mkdir -p "$INSTALL1/Canopy.app/Contents/Resources"
echo "v0.9.0" > "$INSTALL1/Canopy.app/Contents/Resources/version.txt"
/usr/bin/codesign --force --sign - "$INSTALL1/Canopy.app" >/dev/null 2>&1
OUT2="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --install-dir "$INSTALL1" 2>&1)" && RC2=0 || RC2=$?
if [[ "$RC2" -eq 0 && "$(cat "$INSTALL1/Canopy.app/Contents/Resources/version.txt")" == "v1.0.0" \
    && "$(cat "$SETTINGS1")" == '{"messages":["keep-me"]}' ]]; then
    pass "upgrade replaces app and preserves existing settings"
else
    fail "upgrade failed (rc=$RC2): $OUT2"
fi

# Test 3: Wrong checksum is rejected before installing and preserves existing app.
echo "v0.9.0" > "$INSTALL1/Canopy.app/Contents/Resources/version.txt"
/usr/bin/codesign --force --sign - "$INSTALL1/Canopy.app" >/dev/null 2>&1
OUT3="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v1.0.1 --install-dir "$INSTALL1" 2>&1)" && RC3=0 || RC3=$?
if [[ "$RC3" -ne 0 && "$OUT3" == *"Checksum mismatch"* \
    && "$(cat "$INSTALL1/Canopy.app/Contents/Resources/version.txt")" == "v0.9.0" ]]; then
    pass "wrong checksum rejected and existing app preserved"
else
    fail "wrong checksum test failed (rc=$RC3): $OUT3"
fi

# Test 4: Interrupted / truncated download fails cleanly and preserves existing app.
OUT4="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v1.0.2 --install-dir "$INSTALL1" 2>&1)" && RC4=0 || RC4=$?
if [[ "$RC4" -ne 0 && "$OUT4" == *"Checksum mismatch"* \
    && "$(cat "$INSTALL1/Canopy.app/Contents/Resources/version.txt")" == "v0.9.0" ]]; then
    pass "truncated/interrupted download rejected and existing app preserved"
else
    fail "truncated download test failed (rc=$RC4): $OUT4"
fi

# Test 5: Running Canopy app is never replaced silently.
OUT5="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_RUNNING" \
    bash "$INSTALL_SH" --install-dir "$INSTALL1" 2>&1)" && RC5=0 || RC5=$?
if [[ "$RC5" -ne 0 && "$OUT5" == *"currently running"* \
    && "$(cat "$INSTALL1/Canopy.app/Contents/Resources/version.txt")" == "v0.9.0" ]]; then
    pass "running app refused without silent replacement"
else
    fail "running app test failed (rc=$RC5): $OUT5"
fi

# Test 6: Missing release (404) fails clearly.
OUT6="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v9.9.9 --install-dir "$INSTALL1" 2>&1)" && RC6=0 || RC6=$?
if [[ "$RC6" -ne 0 && "$OUT6" == *"not found"* && "$OUT6" == *"docs/setup.md"* ]]; then
    pass "missing release fails clearly with source-build pointer"
else
    fail "missing release test failed (rc=$RC6): $OUT6"
fi

# Test 7: Non-repo asset URL inside release JSON is rejected.
OUT7="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v1.0.3 --install-dir "$INSTALL1" 2>&1)" && RC7=0 || RC7=$?
if [[ "$RC7" -ne 0 && "$OUT7" == *"outside Canopy releases"* ]]; then
    pass "asset URL outside Canopy releases rejected"
else
    fail "foreign asset URL test failed (rc=$RC7): $OUT7"
fi

# Test 8: Non-loopback test base URL override is rejected.
OUT8="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="https://evil.example.com" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --install-dir "$INSTALL1" 2>&1)" && RC8=0 || RC8=$?
if [[ "$RC8" -ne 0 && "$OUT8" == *"Refusing non-loopback"* ]]; then
    pass "non-loopback base URL override rejected"
else
    fail "non-loopback base URL test failed (rc=$RC8): $OUT8"
fi

# Test 9: Installer does not depend on python3 (simulates clean Mac stub failure).
STUB_BIN="$TMP_ROOT/stub-bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/python3" <<'EOF'
#!/bin/sh
echo "xcode-select: note: No developer tools were found" >&2
exit 1
EOF
chmod +x "$STUB_BIN/python3"
HOME9="$TMP_ROOT/home9"
INSTALL9="$HOME9/Applications"
mkdir -p "$HOME9"
OUT9="$(PATH="$STUB_BIN:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$HOME9" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --install-dir "$INSTALL9" 2>&1)" && RC9=0 || RC9=$?
if [[ "$RC9" -eq 0 && -f "$INSTALL9/Canopy.app/Contents/Resources/version.txt" ]]; then
    pass "installs cleanly without python3 (uses built-in macOS tools only)"
else
    fail "no-python3 test failed (rc=$RC9): $OUT9"
fi

# Test 10: Intel (x86_64) Mac against an arm64-only release gets a clear Apple-silicon-only message.
OUT10="$(HOME="$HOME9" CANOPY_INSTALL_TEST_ARCH="x86_64" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --install-dir "$INSTALL9" 2>&1)" && RC10=0 || RC10=$?
if [[ "$RC10" -ne 0 && "$OUT10" == *"Apple silicon (arm64) only"* && "$OUT10" == *"docs/setup.md"* ]]; then
    pass "Intel (x86_64) reports Apple-silicon-only prebuilt downloads clearly"
else
    fail "Intel error message test failed (rc=$RC10): $OUT10"
fi

# Test 11: Ambiguous multiple matching DMGs are refused instead of picking the first.
OUT11="$(HOME="$HOME9" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v1.0.4 --install-dir "$INSTALL9" 2>&1)" && RC11=0 || RC11=$?
if [[ "$RC11" -ne 0 && "$OUT11" == *"Multiple Canopy DMGs matched"* ]]; then
    pass "ambiguous matching DMGs refused"
else
    fail "ambiguous DMG test failed (rc=$RC11): $OUT11"
fi

# Test 12: A Rosetta shell on Apple silicon (uname says x86_64) still installs the arm64 DMG.
HOME12="$TMP_ROOT/home12"
INSTALL12="$HOME12/Applications"
mkdir -p "$HOME12"
OUT12="$(PATH="$X86_BIN:$PATH" HOME="$HOME12" CANOPY_INSTALL_TEST_SYSCTL="$SYSCTL_ROSETTA" \
    CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v1.0.5 --install-dir "$INSTALL12" 2>&1)" && RC12=0 || RC12=$?
if [[ "$RC12" -eq 0 && "$OUT12" == *"$ARM_DMG_NAME"* && -f "$INSTALL12/Canopy.app/Contents/Resources/version.txt" ]]; then
    pass "Rosetta shell on Apple silicon installs the arm64 DMG"
else
    fail "Rosetta test failed (rc=$RC12): $OUT12"
fi

# Test 13: A real Intel Mac is still refused the arm64-only release.
OUT13="$(PATH="$X86_BIN:$PATH" HOME="$HOME12" CANOPY_INSTALL_TEST_SYSCTL="$SYSCTL_INTEL" \
    CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    bash "$INSTALL_SH" --version v1.0.5 --dry-run 2>&1)" && RC13=0 || RC13=$?
if [[ "$RC13" -ne 0 && "$OUT13" == *"Apple silicon (arm64) only"* ]]; then
    pass "real Intel Mac still refused the arm64-only release"
else
    fail "real Intel test failed (rc=$RC13): $OUT13"
fi

# Tests 14-16: downloaded identity failures leave the existing signed app untouched.
for case_spec in \
    "v1.0.6|bundle identifier" \
    "v1.0.7|valid strict code signature" \
    "v1.0.8|not signed with a Developer ID Application identity"; do
    version="${case_spec%%|*}"
    expected="${case_spec#*|}"
    before="$(shasum -a 256 "$INSTALL1/Canopy.app/Contents/Resources/version.txt" | awk '{print $1}')"
    output="$(HOME="$HOME1" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
        bash "$INSTALL_SH" --version "$version" --install-dir "$INSTALL1" 2>&1)" && rc=0 || rc=$?
    after="$(shasum -a 256 "$INSTALL1/Canopy.app/Contents/Resources/version.txt" | awk '{print $1}')"
    if [[ "$rc" -ne 0 && "$output" == *"$expected"* && "$before" == "$after" ]]; then
        pass "$version identity failure rejected before replacement"
    else
        fail "$version identity failure test failed (rc=$rc): $output"
    fi
done

# Tests 17-18: Developer ID continuity accepts the same identity and refuses a changed one.
FAKE_CODESIGN="$TMP_ROOT/codesign-fixture"
cat > "$FAKE_CODESIGN" <<'SH'
#!/bin/bash
set -eu
app="${@: -1}"
team="TEAMAAAAAA"
[[ -f "$app/Contents/Resources/test-team-id" ]] && team="$(cat "$app/Contents/Resources/test-team-id")"
case "$1" in
    --verify) exit 0 ;;
    -dv)
        echo "Identifier=dev.canopy.Canopy" >&2
        if [[ ! -f "$app/Contents/Resources/test-team-id" ]]; then
            echo "Signature=adhoc" >&2
            exit 0
        fi
        echo "Authority=Developer ID Application: Canopy Fixture ($team)" >&2
        echo "TeamIdentifier=$team" >&2
        ;;
    -dr)
        echo "designated => identifier \"dev.canopy.Canopy\" and anchor apple generic and certificate leaf[subject.OU] = $team" >&2
        ;;
    *) exit 2 ;;
esac
SH
chmod +x "$FAKE_CODESIGN"
TEAM_HOME="$TMP_ROOT/team-home"
TEAM_INSTALL="$TEAM_HOME/Applications"
mkdir -p "$TEAM_INSTALL"
cp -R "$FAKE_SRC/Canopy.app" "$TEAM_INSTALL/Canopy.app"
echo "TEAMAAAAAA" > "$TEAM_INSTALL/Canopy.app/Contents/Resources/test-team-id"
OUT17="$(HOME="$TEAM_HOME" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    CANOPY_INSTALL_TEST_CODESIGN="$FAKE_CODESIGN" bash "$INSTALL_SH" --version v1.0.9 --install-dir "$TEAM_INSTALL" 2>&1)" && RC17=0 || RC17=$?
if [[ "$RC17" -ne 0 && "$OUT17" == *"different Developer ID designated requirement"* \
    && "$(cat "$TEAM_INSTALL/Canopy.app/Contents/Resources/test-team-id")" == "TEAMAAAAAA" ]]; then
    pass "Developer ID team/designated-requirement change rejected before replacement"
else
    fail "Developer ID continuity test failed (rc=$RC17): $OUT17"
fi

TEAM_MATCH_HOME="$TMP_ROOT/team-match-home"
TEAM_MATCH_INSTALL="$TEAM_MATCH_HOME/Applications"
mkdir -p "$TEAM_MATCH_INSTALL"
cp -R "$FAKE_SRC/Canopy.app" "$TEAM_MATCH_INSTALL/Canopy.app"
echo "TEAMBBBBBB" > "$TEAM_MATCH_INSTALL/Canopy.app/Contents/Resources/test-team-id"
OUT18="$(HOME="$TEAM_MATCH_HOME" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    CANOPY_INSTALL_TEST_CODESIGN="$FAKE_CODESIGN" bash "$INSTALL_SH" --version v1.0.9 --install-dir "$TEAM_MATCH_INSTALL" 2>&1)" && RC18=0 || RC18=$?
if [[ "$RC18" -eq 0 && "$OUT18" == *"Upgrade identity verified (Developer ID team TEAMBBBBBB)"* \
    && "$(cat "$TEAM_MATCH_INSTALL/Canopy.app/Contents/Resources/test-team-id")" == "TEAMBBBBBB" ]]; then
    pass "matching Developer ID team/designated requirement permits upgrade"
else
    fail "matching Developer ID continuity test failed (rc=$RC18): $OUT18"
fi

OUT19="$(HOME="$TEAM_HOME" CANOPY_INSTALL_TEST_BASE_URL="$BASE_URL" CANOPY_INSTALL_TEST_PGREP="$PGREP_IDLE" \
    CANOPY_INSTALL_TEST_CODESIGN="$FAKE_CODESIGN" bash "$INSTALL_SH" --install-dir "$TEAM_INSTALL" 2>&1)" && RC19=0 || RC19=$?
if [[ "$RC19" -ne 0 && "$OUT19" == *"Refusing to replace a developer-id installation"* \
    && "$(cat "$TEAM_INSTALL/Canopy.app/Contents/Resources/test-team-id")" == "TEAMAAAAAA" ]]; then
    pass "latest ad-hoc build cannot replace a Developer ID installation"
else
    fail "Developer ID downgrade test failed (rc=$RC19): $OUT19"
fi

echo "Summary: ${PASS_COUNT} pass, ${FAIL_COUNT} fail"
[[ "$FAIL_COUNT" -eq 0 ]]
