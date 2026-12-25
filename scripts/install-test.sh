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

SERVER_DIR="$TMP_ROOT/server"
mkdir -p "$SERVER_DIR/releases" "$SERVER_DIR/download/v1.0.0" "$SERVER_DIR/download/v1.0.0-bad" "$SERVER_DIR/download/v1.0.0-trunc"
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

echo "Summary: ${PASS_COUNT} pass, ${FAIL_COUNT} fail"
[[ "$FAIL_COUNT" -eq 0 ]]
