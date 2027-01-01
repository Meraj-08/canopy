#!/bin/bash
set -euo pipefail

# Offline regression suite for scripts/dmg.sh.
# Runs strictly inside a private mktemp -d directory; never installs, touches
# Keychain/trust settings, hits the network, or signs with real identities.
# Only CANOPY_TEST_SKY=1 opts into the real Finder automation test.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DMG_SCRIPT="$SCRIPT_DIR/dmg.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/canopy-dmg-test.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0

assert_ok() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "[PASS] $label"
        PASS=$((PASS + 1))
    else
        echo "[FAIL] $label (expected exit 0)"
        FAIL=$((FAIL + 1))
    fi
}

assert_fail() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "[FAIL] $label (expected non-zero exit)"
        FAIL=$((FAIL + 1))
    else
        echo "[PASS] $label"
        PASS=$((PASS + 1))
    fi
}

make_stub_bundle_dir() {
    local dir="$1" include_py="${2:-1}" include_manifest="${3:-1}" whisper_mode="${4:-none}"
    local app="$dir/Canopy.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.canopy.Canopy</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
</dict></plist>
PLIST
    printf '#!/bin/sh\nexit 0\n' > "$app/Contents/MacOS/Canopy"
    chmod +x "$app/Contents/MacOS/Canopy"
    if [[ "$include_py" -eq 1 ]]; then
        mkdir -p "$app/Contents/Resources/python/bin"
        printf '#!/bin/sh\nexit 0\n' > "$app/Contents/Resources/python/bin/python3"
        chmod +x "$app/Contents/Resources/python/bin/python3"
    fi
    if [[ "$include_manifest" -eq 1 ]]; then
        printf '{"schema_version":1}\n' > "$app/Contents/Resources/runtime-manifest.json"
        printf 'deadbeef  runtime-manifest.json\n' > "$app/Contents/Resources/SHA256SUMS"
    fi
    case "$whisper_mode" in
        helper-only-valid)
            printf '#!/bin/sh\nexit 0\n' > "$app/Contents/MacOS/whisper-cli"
            chmod +x "$app/Contents/MacOS/whisper-cli"
            printf '{"mode":"helper-only"}\n' > "$app/Contents/Resources/whisper-helper-manifest.json"
            printf 'MIT\n' > "$app/Contents/Resources/whisper-license.txt"
            printf 'RIFF' > "$app/Contents/Resources/whisper-self-test.wav"
            ;;
        helper-missing-artifacts)
            printf '#!/bin/sh\nexit 0\n' > "$app/Contents/MacOS/whisper-cli"
            chmod +x "$app/Contents/MacOS/whisper-cli"
            ;;
        invalid)
            printf 'weights' > "$app/Contents/Resources/ggml-base.bin"
            ;;
    esac
}

# Configurable stub bundle.sh controlled via STUB_SIGN_CLASS / STUB_NOTARY_PASS / STUB_WHISPER_MODE / STUB_FAIL
STUB_BUNDLE="$TMP_ROOT/stub-bundle.sh"
cat > "$STUB_BUNDLE" <<'STUB'
#!/bin/bash
set -euo pipefail
SIGN_CLASS="${STUB_SIGN_CLASS:-ad-hoc}"
extra=""
if [[ -n "${STUB_FIELD_CLASS:-}" ]]; then
    extra=', "FieldNotes": "'"$STUB_FIELD_CLASS"'"'
fi
if [[ " $* " == *" --metadata-only "* ]]; then
    [[ -z "${METADATA_MARKER:-}" ]] || touch "$METADATA_MARKER"
fi
NOTARY_PASS="${STUB_NOTARY_PASS:-0}"
WHISPER_MODE="${STUB_WHISPER_MODE:-none}"
FORCE_FAIL="${STUB_FAIL:-0}"
n_status="warn"
[[ "$NOTARY_PASS" == "1" ]] && n_status="pass"
ticket_status="${STUB_TICKET_STATUS:-$n_status}"
fail_count=0
overall="pass"
[[ "$FORCE_FAIL" == "1" ]] && { fail_count=1; overall="fail"; }
cat <<EOF
{
  "mode": "verify-only",
  "status": "$overall",
  "repo_root": "/tmp",
  "bundle_dir": "/tmp",
  "signing_class": "${STUB_FIELD_CLASS:-$SIGN_CLASS}",
  "signing_classes": {"Canopy": "$SIGN_CLASS"$extra},
  "signing_identity": "stub",
  "whisper_mode": "$WHISPER_MODE",
  "counts": {"pass": 5, "warn": 0, "fail": $fail_count},
  "checks": [
    {"id": "notary_hardened_runtime_Canopy", "status": "$n_status", "message": "stub"},
    {"id": "notary_timestamp_Canopy", "status": "$n_status", "message": "stub"},
    {"id": "notary_stapler_Canopy", "status": "$ticket_status", "message": "stub"},
    {"id": "gatekeeper_spctl_Canopy", "status": "$ticket_status", "message": "stub"}
  ]
}
EOF
[[ "$fail_count" -eq 0 ]]
STUB
chmod +x "$STUB_BUNDLE"

# 1. Dry-run succeeds on valid ad-hoc stub without creating DMG
B_OK="$TMP_ROOT/bundle-ok"
make_stub_bundle_dir "$B_OK" 1 1 helper-only-valid
DMG_DRY="$TMP_ROOT/Canopy-0.2.0-adhoc.dmg"
assert_ok "dry-run succeeds on valid ad-hoc bundle" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_DRY" --mode ad-hoc --dry-run --json
assert_ok "dry-run did not create DMG file" test ! -e "$DMG_DRY"

B_NO_WHISPER="$TMP_ROOT/bundle-no-whisper"
make_stub_bundle_dir "$B_NO_WHISPER"
assert_fail "required Whisper helper missing from bundle fails closed" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" \
    "$DMG_SCRIPT" --bundle-dir "$B_NO_WHISPER" --output "$DMG_DRY" --mode ad-hoc --require-whisper --dry-run

assert_fail "Developer ID cannot be labeled ad-hoc" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_DRY" --mode ad-hoc --dry-run
assert_fail "FieldNotes cannot mask ad-hoc Canopy in release mode" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=ad-hoc STUB_FIELD_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/mixed.dmg" --mode release --dry-run
assert_fail "Developer ID FieldNotes fails ad-hoc mode" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=ad-hoc STUB_FIELD_CLASS=developer-id \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_DRY" --mode ad-hoc --dry-run

# Exercise real bundle verification with intentionally incomplete metadata.
PASSIVE="$TMP_ROOT/passive"
make_stub_bundle_dir "$PASSIVE"
printf '#!/bin/sh\ntouch "%s"\n' "$TMP_ROOT/executed" > "$PASSIVE/Canopy.app/Contents/Resources/python/bin/python3"
passive_report() {
    "$SCRIPT_DIR/bundle.sh" --verify-only --metadata-only --optional-fieldnotes --bundle-dir "$PASSIVE" --json > "$TMP_ROOT/report.json" || true
}
passive_report
assert_ok "passive verifier reached the runtime check" grep -q 'Version probe skipped' "$TMP_ROOT/report.json"
assert_ok "passive verifier never executes Python payload" test ! -e "$TMP_ROOT/executed"
assert_fail "absent optional FieldNotes skipped" grep -q 'FieldNotes' "$TMP_ROOT/report.json"
mkdir "$PASSIVE/FieldNotes.app"
passive_report
assert_ok "included FieldNotes checked" grep -q 'FieldNotes' "$TMP_ROOT/report.json"

LINKED="$TMP_ROOT/linked"
mkdir "$LINKED"
ln -s "$B_OK/Canopy.app" "$LINKED/Canopy.app"
assert_fail "reject linked Canopy root" env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" \
    "$DMG_SCRIPT" --bundle-dir "$LINKED" --output "$DMG_DRY" --mode ad-hoc --dry-run
ln -s "$B_OK/Canopy.app" "$B_OK/FieldNotes.app"
assert_fail "reject linked FieldNotes root" env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_DRY" --mode ad-hoc --dry-run
unlink "$B_OK/FieldNotes.app"

# 2. Missing Canopy.app refused
B_EMPTY="$TMP_ROOT/bundle-empty"
mkdir -p "$B_EMPTY"
assert_fail "missing Canopy.app fails closed" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    "$DMG_SCRIPT" --bundle-dir "$B_EMPTY" --output "$TMP_ROOT/missing-adhoc.dmg" --mode ad-hoc --dry-run

# 3. Missing bundled Python runtime refused
B_NOPY="$TMP_ROOT/bundle-nopy"
make_stub_bundle_dir "$B_NOPY" 0 1 none
assert_fail "missing bundled Python runtime fails closed" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    "$DMG_SCRIPT" --bundle-dir "$B_NOPY" --output "$TMP_ROOT/nopy-adhoc.dmg" --mode ad-hoc --dry-run

# 4. Missing runtime-manifest.json / SHA256SUMS refused
B_NOMAN="$TMP_ROOT/bundle-noman"
make_stub_bundle_dir "$B_NOMAN" 1 0 none
assert_fail "missing runtime manifest fails closed" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    "$DMG_SCRIPT" --bundle-dir "$B_NOMAN" --output "$TMP_ROOT/noman-adhoc.dmg" --mode ad-hoc --dry-run

# 5. Whisper helper missing manifest/license/fixture refused
B_W_BAD="$TMP_ROOT/bundle-wbad"
make_stub_bundle_dir "$B_W_BAD" 1 1 helper-missing-artifacts
assert_fail "whisper-cli missing manifest/license/fixture fails closed" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --bundle-dir "$B_W_BAD" --output "$TMP_ROOT/wbad-adhoc.dmg" --mode ad-hoc --dry-run

# 6. Ad-hoc bundle refused in default release mode
assert_fail "ad-hoc bundle refused in release mode" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_NOTARY_PASS=0 \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-0.2.0.dmg" --mode release --dry-run

# 7. Deceptive filenames refused in ad-hoc mode
for bad_name in Canopy-release.dmg Canopy-signed.dmg Canopy-notarized.dmg Canopy.dmg; do
    assert_fail "ad-hoc mode refuses deceptive filename $bad_name" \
        env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
        "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/$bad_name" --mode ad-hoc --dry-run
done

# 8. Real hdiutil round-trip: build + verify ad-hoc DMG with /Applications symlink and INSTALL-ADHOC.txt
DMG_ADHOC="$TMP_ROOT/Canopy-0.2.0-adhoc.dmg"
assert_ok "real hdiutil builds and verifies ad-hoc DMG" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_ADHOC" --mode ad-hoc --json
assert_ok "ad-hoc DMG and .sha256 sidecar created" test -s "$DMG_ADHOC" -a -s "${DMG_ADHOC}.sha256"
assert_ok "verify-only passes on valid ad-hoc DMG" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_ADHOC" --mode ad-hoc --require-whisper --json

DMG_USER="$TMP_ROOT/Canopy-user-adhoc.dmg"
assert_ok "user Applications image verifies without a system shortcut" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_USER" --mode ad-hoc --user-applications --require-whisper
assert_fail "user Applications mode rejects a system Applications image" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_ADHOC" --mode ad-hoc --user-applications
assert_fail "release mode rejects the ad-hoc user Applications layout" \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-release.dmg" --mode release --user-applications --dry-run

assert_ok "help discloses Sky Finder automation and read-only verification" \
    python3 -c '
import sys
help_text = sys.argv[1]
assert "Sky builds use Swift and automate Finder" in help_text
assert "read-only mount" in help_text
assert "Never installs, launches Finder" not in help_text
' "$("$DMG_SCRIPT" --help)"
assert_fail "Sky rejects release mode" \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-release.dmg" --mode release --sky --dry-run
assert_fail "sky layout requires the system shortcut" \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_USER" --mode ad-hoc --sky --user-applications --dry-run
# Exercise Sky failure reporting without invoking Finder or mounting a disk.
sky_tools="$TMP_ROOT/sky-tools"
mkdir "$sky_tools"
cat > "$sky_tools/stub" <<'STUB'
#!/bin/bash
case "${0##*/}" in
    swift) [[ "$SKY_FAIL" != render ]] ;;
    osascript) exit 0 ;;
    hdiutil) [[ "$1" != "$SKY_FAIL" ]] ;;
esac
STUB
chmod +x "$sky_tools/stub"
for tool in swift osascript hdiutil; do
    ln -s stub "$sky_tools/$tool"
done
sky_failure_report() {
    local step="$1"
    shift
    if env PATH="$sky_tools:$PATH" SKY_FAIL="$step" CANOPY_DMG_HDIUTIL="$sky_tools/hdiutil" \
        CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
        "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/failed-adhoc.dmg" \
        --mode ad-hoc --sky --json "$@" > "$TMP_ROOT/sky.json"; then
        return 1
    fi
    python3 - "$step" "$TMP_ROOT/sky.json" <<'PY'
import json, sys
report = json.load(open(sys.argv[2]))
assert report["status"] == "fail"
assert any(c["id"] == "sky_" + sys.argv[1] and c["status"] == "fail"
           for c in report["checks"])
PY
}
mkdir "$B_OK/FieldNotes.app"
assert_ok "Sky rejects FieldNotes during dry-run" sky_failure_report source --dry-run
rmdir "$B_OK/FieldNotes.app"
for step in render create attach detach; do
    assert_ok "Sky reports $step failure in JSON" sky_failure_report "$step"
done

if python3 -c 'import ds_store, mac_alias' 2>/dev/null; then
    layout="$TMP_ROOT/layout"
    mkdir -p "$layout/.background" "$layout/Canopy.app" "$layout/Applications"
    touch "$layout/.background/sky.png"
    for fixture in default icnv Nlsv wrong-name wrong-date wrong-parent wrong-path; do
        python3 - "$layout" "$fixture" <<'PY'
import os
import sys
from ds_store import DSStore
from mac_alias import Alias

path, fixture = sys.argv[1:]
with DSStore.open(path + "/.DS_Store", "w+") as store:
    root = store["."]
    root["bwsp"] = dict(WindowBounds="{{140, 100}, {720, 468}}",
                        ShowToolbar=False, ShowSidebar=False)
    alias = Alias.for_file(os.path.realpath(path + "/.background/sky.png"))
    # APFS ancestors can exceed the legacy alias format's 32-bit limit.
    alias.target.cnid_path = None
    # Keep the target catalog ID intact when simulating a stale volume.
    if fixture == "wrong-name":
        alias.volume.name += b"-other"
    elif fixture == "wrong-date":
        from datetime import timedelta
        alias.volume.creation_date += timedelta(days=1)
    elif fixture == "wrong-parent":
        alias.target.folder_cnid += 1
    elif fixture == "wrong-path":
        alias.target.posix_path = b"/other/sky.png"
    root["icvp"] = dict(iconSize=112, backgroundType=2, arrangeBy="none",
                        backgroundImageAlias=alias.to_bytes())
    store["Canopy.app"]["Iloc"] = (180, 219)
    store["Applications"]["Iloc"] = (540, 219)
    if fixture in ("icnv", "Nlsv"):
        root["vstl"] = ("type", fixture)
PY
        if [[ "$fixture" == wrong-* ]]; then
            assert_fail "Sky rejects $fixture alias with matching file ID" \
                python3 "$SCRIPT_DIR/dmg-layout.py" "$layout"
        elif [[ "$fixture" == Nlsv ]]; then
            assert_fail "Sky rejects saved list view despite valid icon metadata" \
                python3 "$SCRIPT_DIR/dmg-layout.py" "$layout"
        else
            assert_ok "Sky accepts $fixture icon view" python3 "$SCRIPT_DIR/dmg-layout.py" "$layout"
        fi
    done
fi

if [[ "${CANOPY_TEST_SKY:-0}" == 1 ]] && python3 -c 'import ds_store, mac_alias' 2>/dev/null; then
    assert_ok "sky background and icon positions survive compression" \
        env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
        "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/sky-adhoc.dmg" --mode ad-hoc --sky
fi

# Simulate two busy detach attempts, then let the exit trap retry.
cat > "$TMP_ROOT/hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == detach ]]; then
    echo retry >> "$DETACH_LOG"
    [[ $(wc -l < "$DETACH_LOG") -gt 2 ]] || exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/hdiutil"
assert_fail "detach failure fails verification" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/hdiutil" \
    DETACH_LOG="$TMP_ROOT/detach" METADATA_MARKER="$TMP_ROOT/metadata" \
    "$DMG_SCRIPT" --verify-only --output "$DMG_ADHOC" --mode ad-hoc --json
assert_ok "exit trap retried detach" test "$(wc -l < "$TMP_ROOT/detach")" -ge 3
assert_ok "mounted image requests passive checks" test -e "$TMP_ROOT/metadata"

# Fake only the disk operations to exercise a mounted symlink and failed rebuild.
cat > "$TMP_ROOT/linked-hdiutil" <<'STUB'
#!/bin/bash
set -eu
case "$1" in
    create) printf replacement > "${9}" ;;
    attach)
        ln -s "$HOST_APP" "$4/Canopy.app"
        ln -s /Applications "$4/Applications"
        echo local > "$4/INSTALL-ADHOC.txt"
        ;;
    verify|detach) exit 0 ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$TMP_ROOT/linked-hdiutil"
cp "$DMG_ADHOC" "$TMP_ROOT/original"
cp "$DMG_ADHOC.sha256" "$TMP_ROOT/original.sha256"
if env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/linked-hdiutil" \
    HOST_APP="$B_OK/Canopy.app" "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_ADHOC" --mode ad-hoc --json > "$TMP_ROOT/rebuild.json"; then
    echo "Unexpectedly accepted linked app on mounted image"
    exit 1
fi
assert_ok "reject mounted symlink" grep -q mounted_app_layout "$TMP_ROOT/rebuild.json"
assert_ok "failed rebuild preserves image" cmp "$TMP_ROOT/original" "$DMG_ADHOC"
assert_ok "failed rebuild preserves checksum" cmp "$TMP_ROOT/original.sha256" "$DMG_ADHOC.sha256"

# 9. Tampered DMG fails SHA-256 sidecar check
printf 'tamper' >> "$DMG_ADHOC"
assert_fail "tampered DMG fails verify-only" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_ADHOC" --mode ad-hoc --json

# 10. Real hdiutil round-trip: release mode succeeds when Developer ID + notary checks pass
DMG_REL="$TMP_ROOT/Canopy-0.2.0-release.dmg"
assert_ok "real hdiutil builds and verifies release DMG (stub Developer ID + notary)" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$DMG_REL" --mode release --json
assert_ok "verify-only passes on valid release DMG under release mode" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json
assert_fail "verify-only refuses release DMG under ad-hoc mode (no mislabeling)" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode ad-hoc --json
assert_fail "release DMG fails verify-only if signing degrades to ad-hoc" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc STUB_NOTARY_PASS=0 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json
assert_fail "release DMG fails verify-only without a stapled ticket" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_TICKET_STATUS=warn \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json
assert_ok "pre-notary verification permits only the ticket and Gatekeeper to be pending" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_TICKET_STATUS=warn \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --pre-notary --json
assert_fail "pre-notary verification still requires hardened runtime and timestamp" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=0 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --pre-notary --json

# 11. Reject --allow-dev-paths in release mode
assert_fail "release mode rejects --allow-dev-paths" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-dev.dmg" --mode release --allow-dev-paths --dry-run

# 12. Missing Applications symlink inside a hand-built DMG fails verify-only
RAW_NO_APP_LINK="$TMP_ROOT/no-apps-link"
mkdir -p "$RAW_NO_APP_LINK"
cp -R "$B_OK/Canopy.app" "$RAW_NO_APP_LINK/Canopy.app"
DMG_NOLINK="$TMP_ROOT/Canopy-0.2.0-nolink-adhoc.dmg"
/usr/bin/hdiutil create -volname "Canopy" -srcfolder "$RAW_NO_APP_LINK" -ov -format UDZO "$DMG_NOLINK" -quiet
printf '%s  %s\n' "$(shasum -a 256 "$DMG_NOLINK" | awk '{print tolower($1)}')" "$(basename "$DMG_NOLINK")" > "${DMG_NOLINK}.sha256"
assert_fail "DMG missing /Applications symlink fails verify-only" \
    env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    "$DMG_SCRIPT" --verify-only --output "$DMG_NOLINK" --mode ad-hoc --json

# 13. Low disk space fails cleanly before DMG creation.
# Simulate a 1 GiB app without allocating it or opening Finder.
mkdir "$TMP_ROOT/size-tools"
printf '%s\n' '#!/bin/bash' 'echo 1024' > "$TMP_ROOT/size-tools/du"
chmod +x "$TMP_ROOT/size-tools/du"
work_space_dry_run() {
    local available="$1"
    shift
    env PATH="$TMP_ROOT/size-tools:$PATH" CANOPY_MIN_FREE_MB= \
        CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
        CANOPY_WORK_AVAILABLE_DISK_MB="$available" CANOPY_OUTPUT_AVAILABLE_DISK_MB=1088 \
        "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/space-adhoc.dmg" \
        --mode ad-hoc --dry-run --json "$@"
}
assert_ok "standard image still fits with 2200 MiB free" work_space_dry_run 2200
assert_fail "Sky reserves space for the writable image" work_space_dry_run 2200 --sky
assert_ok "Sky fits at three app copies plus 128 MiB" work_space_dry_run 3200 --sky

LOW_DMG_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc CANOPY_AVAILABLE_DISK_MB=64 \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-lowdisk-adhoc.dmg" --mode ad-hoc --dry-run --json || true)"
assert_ok "low disk space fails DMG preflight with clear message" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["dmg_disk_space"]["status"] == "fail", by_id
assert "Not enough free disk space" in by_id["dmg_disk_space"]["message"], by_id
' "$LOW_DMG_JSON"

LOW_WORK_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    CANOPY_WORK_AVAILABLE_DISK_MB=64 CANOPY_OUTPUT_AVAILABLE_DISK_MB=10000 \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-lowwork-adhoc.dmg" --mode ad-hoc --dry-run --json || true)"
assert_ok "low disk space on DMG work volume fails preflight even when output volume has space" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["dmg_disk_space"]["status"] == "fail", by_id
assert "work volume" in by_id["dmg_disk_space"]["message"], by_id
' "$LOW_WORK_JSON"

LOW_OUT_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    CANOPY_WORK_AVAILABLE_DISK_MB=10000 CANOPY_OUTPUT_AVAILABLE_DISK_MB=64 \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-lowout-adhoc.dmg" --mode ad-hoc --dry-run --json || true)"
assert_ok "low disk space on DMG output volume fails preflight independently" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["dmg_disk_space"]["status"] == "fail", by_id
assert "output volume" in by_id["dmg_disk_space"]["message"], by_id
' "$LOW_OUT_JSON"

# 14. Real bundle.sh + stage verifier failure on python=true preserves valid JSON parsing in dmg.sh.
B_BAD_PY_META="$TMP_ROOT/bundle-bad-py-meta"
make_stub_bundle_dir "$B_BAD_PY_META" 1 1 none
printf '{"schema_version": 1, "python": true}\n' > "$B_BAD_PY_META/Canopy.app/Contents/Resources/runtime-manifest.json"
DMG_BAD_META_JSON="$("$DMG_SCRIPT" --bundle-dir "$B_BAD_PY_META" --output "$TMP_ROOT/Canopy-badmeta-adhoc.dmg" --mode ad-hoc --dry-run --json || true)"
assert_ok "dmg.sh parses structured JSON failure cleanly when runtime-manifest has python=true" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["source_bundle_verify"]["status"] == "fail", by_id
assert "python" in by_id["source_bundle_verify"]["message"], by_id
' "$DMG_BAD_META_JSON"

# 15. Non-transient hdiutil verify failure preserves exit code + sanitized stderr in JSON without retrying.
VERIFY_FAIL_LOG="$TMP_ROOT/verify-fail.log"
cat > "$TMP_ROOT/verify-fail-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    echo attempt >> "$VERIFY_FAIL_LOG"
    printf 'Checksumming disk image (Apple_APFS : 4)...\n......\nhdiutil: verify failed -\timage not recognised\n"corrupt\tfooter"\n' >&2
    exit 42
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-fail-hdiutil"
VERIFY_FAIL_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-fail-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_FAIL_LOG="$VERIFY_FAIL_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "non-transient hdiutil verify failure surfaces exit code and sanitized stderr in valid JSON without retrying" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=42" in msg and "attempts=1" in msg, msg
assert "image not recognised" in msg, msg
assert "\t" not in msg and "\n" not in msg, msg
' "$VERIFY_FAIL_JSON"
assert_ok "non-transient hdiutil verify failure made exactly 1 attempt" test "$(wc -l < "$VERIFY_FAIL_LOG")" -eq 1

# 16. Real tampered DMG with recomputed sidecar fails closed on attempt 1 with real hdiutil diagnostic.
DMG_CORRUPT="$TMP_ROOT/Canopy-0.2.0-corrupt-adhoc.dmg"
cp "$DMG_NOLINK" "$DMG_CORRUPT"
printf 'corrupt-tail' >> "$DMG_CORRUPT"
printf '%s  %s\n' "$(shasum -a 256 "$DMG_CORRUPT" | awk '{print tolower($1)}')" "$(basename "$DMG_CORRUPT")" > "${DMG_CORRUPT}.sha256"
CORRUPT_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" STUB_SIGN_CLASS=adhoc \
    "$DMG_SCRIPT" --verify-only --output "$DMG_CORRUPT" --mode ad-hoc --json || true)"
assert_ok "real tampered DMG with matching sidecar fails hdiutil verify with real diagnostic on attempt 1" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["dmg_sha256_sidecar"]["status"] == "pass", by_id
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=1" in msg and "attempts=1" in msg, msg
assert "verify failed" in msg.lower() or "recogni" in msg.lower() or "checksum" in msg.lower(), msg
' "$CORRUPT_JSON"

# 17. Transient hdiutil verify Resource busy retries with -nocache and passes only when real verify succeeds.
VERIFY_RETRY_LOG="$TMP_ROOT/verify-retry.log"
cat > "$TMP_ROOT/verify-retry-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    printf '%s\n' "$*" >> "$VERIFY_RETRY_LOG"
    if [[ "$(wc -l < "$VERIFY_RETRY_LOG")" -eq 1 ]]; then
        echo "hdiutil: verify failed - Resource busy" >&2
        exit 1
    fi
    exit 0
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-retry-hdiutil"
VERIFY_RETRY_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-retry-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_RETRY_LOG="$VERIFY_RETRY_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json)"
assert_ok "transient Resource busy recovers on retry with -nocache and full mounted verification" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "pass", d
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["dmg_hdiutil_verify"]["status"] == "pass", by_id
assert "attempt 2" in by_id["dmg_hdiutil_verify"]["message"], by_id
assert "Resource busy" in by_id["dmg_hdiutil_verify"]["message"], by_id
assert by_id["dmg_attach"]["status"] == "pass", by_id
' "$VERIFY_RETRY_JSON"
assert_ok "transient retry passed -nocache and executed 2 verify attempts" \
    bash -c 'test "$(wc -l < "$1")" -eq 2 && grep -q -- "-nocache" "$1"' _ "$VERIFY_RETRY_LOG"

# 18. Persistent transient hdiutil verify error exhausts bounded retries (3 attempts) and fails closed.
VERIFY_BUSY_LOG="$TMP_ROOT/verify-busy.log"
cat > "$TMP_ROOT/verify-busy-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    echo busy >> "$VERIFY_BUSY_LOG"
    echo "hdiutil: verify failed - Resource temporarily unavailable" >&2
    exit 16
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-busy-hdiutil"
VERIFY_BUSY_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-busy-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_BUSY_LOG="$VERIFY_BUSY_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "persistent transient verify failure exhausts 3 attempts and fails closed with diagnostic" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=16" in msg and "attempts=3" in msg, msg
assert "Resource temporarily unavailable" in msg, msg
' "$VERIFY_BUSY_JSON"
assert_ok "persistent transient verify failure ran exactly 3 attempts" test "$(wc -l < "$VERIFY_BUSY_LOG")" -eq 3

# 19. hdiutil create and attach failures preserve exit code and stderr diagnostics in JSON.
cat > "$TMP_ROOT/create-fail-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == create ]]; then
    echo "hdiutil: WARNING: deprecated" >&2
    echo "hdiutil: create failed - No space left on device" >&2
    exit 28
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/create-fail-hdiutil"
CREATE_FAIL_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/create-fail-hdiutil" \
    STUB_SIGN_CLASS=adhoc STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --bundle-dir "$B_OK" --output "$TMP_ROOT/Canopy-createfail-adhoc.dmg" --mode ad-hoc --json || true)"
assert_ok "hdiutil create failure surfaces exit code and stderr (filtering deprecation warning)" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_create"]["message"]
assert by_id["dmg_create"]["status"] == "fail", by_id
assert "exit=28" in msg and "No space left on device" in msg, msg
assert "deprecated" not in msg, msg
' "$CREATE_FAIL_JSON"

cat > "$TMP_ROOT/attach-fail-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == attach ]]; then
    echo "hdiutil: attach failed - no mountable file systems" >&2
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/attach-fail-hdiutil"
ATTACH_FAIL_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/attach-fail-hdiutil" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "hdiutil attach failure surfaces exit code and stderr in JSON" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_attach"]["message"]
assert by_id["dmg_attach"]["status"] == "fail", by_id
assert "exit=1" in msg and "no mountable file systems" in msg, msg
' "$ATTACH_FAIL_JSON"

# 20. Long UTF-8 diagnostic crossing the 297-byte boundary truncates on a character boundary even under LC_ALL=C.
cat > "$TMP_ROOT/verify-utf8-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    /usr/bin/python3 -c '
import sys
# 296 ASCII bytes + 2-byte UTF-8 "é" crosses the 297-byte mark; include an invalid byte too.
payload = (b"hdiutil: verify failed - " + b"a" * 271 + "é".encode("utf-8") + b"tail" + b"\xff" + b"\n")
sys.stderr.buffer.write(payload)
'
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-utf8-hdiutil"
VERIFY_UTF8_JSON="$(env LC_ALL=C CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-utf8-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "LC_ALL=C UTF-8 truncation at 297-char boundary preserves valid JSON report without UnicodeDecodeError" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=1" in msg and "attempts=1" in msg, msg
assert "é..." in msg, msg
detail = msg.split("): ", 1)[1]
assert len(detail) == 300, (len(detail), detail)
' "$VERIFY_UTF8_JSON"

# 20b. Malformed raw bytes inside the retained diagnostic prefix decode with U+FFFD replacement before truncation under LC_ALL=C.
cat > "$TMP_ROOT/verify-malformed-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    /usr/bin/python3 -c '
import sys
# Place malformed bytes before the 297-char cutoff plus a trailing multi-byte char crossing it.
payload = (b"hdiutil: verify failed - bad\xff\xfe " + b"x" * 265 + "é".encode("utf-8") + b"overflow\n")
sys.stderr.buffer.write(payload)
'
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-malformed-hdiutil"
VERIFY_MALFORMED_JSON="$(env LC_ALL=C CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-malformed-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "LC_ALL=C malformed bytes in retained diagnostic decode with replacement and survive JSON truncation" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=1" in msg and "attempts=1" in msg, msg
assert "\ufffd\ufffd" in msg and "é..." in msg, msg
detail = msg.split("): ", 1)[1]
assert len(detail) == 300, (len(detail), detail)
' "$VERIFY_MALFORMED_JSON"

# 21. Incidental diskimagesiod mention in warnings/logs before deterministic checksum failure does not trigger retries.
VERIFY_WARN_LOG="$TMP_ROOT/verify-warn.log"
cat > "$TMP_ROOT/verify-warn-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    echo attempt >> "$VERIFY_WARN_LOG"
    echo "hdiutil: WARNING: diskimagesiod fallback after Resource busy" >&2
    echo "2026-12-28 08:30:00 hdiutil[123:456] diskimagesiod helper active" >&2
    echo "hdiutil: verify failed - checksum failed" >&2
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-warn-hdiutil"
VERIFY_WARN_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-warn-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_WARN_LOG="$VERIFY_WARN_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "warning mentioning diskimagesiod before checksum mismatch fails closed on attempt 1" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "attempts=1" in msg and "checksum failed" in msg, msg
' "$VERIFY_WARN_JSON"
assert_ok "diskimagesiod warning + checksum mismatch ran exactly 1 attempt" test "$(wc -l < "$VERIFY_WARN_LOG")" -eq 1

# 22. Transient diskimagesiod XPC invalidation on the actual failure line still retries and recovers.
VERIFY_XPC_LOG="$TMP_ROOT/verify-xpc.log"
cat > "$TMP_ROOT/verify-xpc-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    echo attempt >> "$VERIFY_XPC_LOG"
    if [[ "$(wc -l < "$VERIFY_XPC_LOG")" -eq 1 ]]; then
        echo "hdiutil: verify failed - Connection to service named com.apple.diskimagesiod was invalidated" >&2
        exit 1
    fi
    exit 0
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-xpc-hdiutil"
VERIFY_XPC_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-xpc-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_XPC_LOG="$VERIFY_XPC_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 STUB_WHISPER_MODE=helper-only \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json)"
assert_ok "transient diskimagesiod XPC invalidation on failure line retries and passes" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "pass", d
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["dmg_hdiutil_verify"]["status"] == "pass", by_id
assert "attempt 2" in by_id["dmg_hdiutil_verify"]["message"], by_id
' "$VERIFY_XPC_JSON"
assert_ok "transient diskimagesiod XPC failure ran exactly 2 attempts" test "$(wc -l < "$VERIFY_XPC_LOG")" -eq 2

# 23. Empty diagnostic and warning-only output fail closed on attempt 1 without retrying.
VERIFY_EMPTY_LOG="$TMP_ROOT/verify-empty.log"
cat > "$TMP_ROOT/verify-empty-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    echo attempt >> "$VERIFY_EMPTY_LOG"
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-empty-hdiutil"
VERIFY_EMPTY_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-empty-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_EMPTY_LOG="$VERIFY_EMPTY_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "empty hdiutil verify failure fails closed on attempt 1 with no-output diagnostic" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=1" in msg and "attempts=1" in msg and "no output" in msg, msg
' "$VERIFY_EMPTY_JSON"
assert_ok "empty hdiutil verify failure ran exactly 1 attempt" test "$(wc -l < "$VERIFY_EMPTY_LOG")" -eq 1

VERIFY_WARNONLY_LOG="$TMP_ROOT/verify-warnonly.log"
cat > "$TMP_ROOT/verify-warnonly-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    echo attempt >> "$VERIFY_WARNONLY_LOG"
    echo "hdiutil: WARNING: diskimagesiod Resource busy" >&2
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-warnonly-hdiutil"
VERIFY_WARNONLY_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-warnonly-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 VERIFY_WARNONLY_LOG="$VERIFY_WARNONLY_LOG" \
    STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "warning-only output mentioning diskimagesiod fails closed on attempt 1 while preserving warning text" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "exit=1" in msg and "attempts=1" in msg and "diskimagesiod" in msg, msg
' "$VERIFY_WARNONLY_JSON"
assert_ok "warning-only hdiutil verify failure ran exactly 1 attempt" test "$(wc -l < "$VERIFY_WARNONLY_LOG")" -eq 1

# 24. Long non-warning log before terminal hdiutil error preserves the terminal error (plus any fitting context).
cat > "$TMP_ROOT/verify-longprefix-hdiutil" <<'STUB'
#!/bin/bash
if [[ "$1" == verify ]]; then
    /usr/bin/python3 -c '
import sys
sys.stderr.write("2026-12-28 hdiutil[123] verbose context " + "x" * 340 + "\n")
sys.stderr.write("partition 4 CRC mismatch\n")
sys.stderr.write("hdiutil: verify failed - checksum failed\n")
'
    exit 1
fi
exec /usr/bin/hdiutil "$@"
STUB
chmod +x "$TMP_ROOT/verify-longprefix-hdiutil"
VERIFY_LONGPREFIX_JSON="$(env CANOPY_DMG_BUNDLE_SCRIPT="$STUB_BUNDLE" CANOPY_DMG_HDIUTIL="$TMP_ROOT/verify-longprefix-hdiutil" \
    CANOPY_DMG_HDIUTIL_RETRY_SLEEP=0 STUB_SIGN_CLASS=developer-id STUB_NOTARY_PASS=1 \
    "$DMG_SCRIPT" --verify-only --output "$DMG_REL" --mode release --json || true)"
assert_ok "long non-warning prefix before terminal hdiutil failure preserves terminal error and fitting context" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
msg = by_id["dmg_hdiutil_verify"]["message"]
assert by_id["dmg_hdiutil_verify"]["status"] == "fail", by_id
assert "attempts=1" in msg, msg
detail = msg.split("): ", 1)[1]
assert len(detail) <= 300, (len(detail), detail)
assert "hdiutil: verify failed - checksum failed" in detail, detail
assert "partition 4 CRC mismatch" in detail, detail
assert "verbose context" not in detail, detail
' "$VERIFY_LONGPREFIX_JSON"

echo "Offline DMG tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
