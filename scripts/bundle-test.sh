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

# Exercise the build path with stub products and a symlink left in an existing bundle.
REBUILD="$TMP_ROOT/rebuild"
REBUILD_RES="$REBUILD/Canopy.app/Contents/Resources"
NOTICES="$REBUILD_RES/ThirdPartyNotices.txt"
mkdir -p "$REBUILD_RES" "$TMP_ROOT/stub-build"
printf 'keep this file intact\n' > "$TMP_ROOT/sentinel"
cp "$TMP_ROOT/sentinel" "$TMP_ROOT/outside.txt"
cp "$TMP_ROOT/sentinel" "$REBUILD_RES/Other-LICENSE.txt"
printf '#!/bin/sh\ndirname "$0"\n' > "$TMP_ROOT/stub-build/swift"
for name in Canopy FieldNotes; do
    printf '#!/bin/sh\nexit 1\n' > "$TMP_ROOT/stub-build/$name"
done
chmod +x "$TMP_ROOT/stub-build/"*
for entry in symlink dangling regular; do
    case "$entry" in
        symlink) ln -s "$TMP_ROOT/outside.txt" "$NOTICES" ;;
        dangling) ln -s "$TMP_ROOT/absent.txt" "$NOTICES" ;;
        regular) cp "$TMP_ROOT/sentinel" "$NOTICES" ;;
    esac
    assert_ok "rebuild with $entry notice succeeds" \
        env -i PATH="$TMP_ROOT/stub-build:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$TMP_ROOT" TMPDIR="$TMP_ROOT/" \
        "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$REBUILD" --check-no-mocks --json
    assert_ok "$entry rebuild stages a non-link notice" test ! -L "$NOTICES"
    assert_ok "$entry rebuild stages complete notices" cmp "$REPO_ROOT/Resources/ThirdPartyNotices.txt" "$NOTICES"
    unlink "$NOTICES"
done
assert_ok "notice target is untouched" cmp "$TMP_ROOT/sentinel" "$TMP_ROOT/outside.txt"
assert_ok "dangling target stays absent" test ! -e "$TMP_ROOT/absent.txt"
assert_ok "unrelated notice is unchanged" cmp "$TMP_ROOT/sentinel" "$REBUILD_RES/Other-LICENSE.txt"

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
        cp "$REPO_ROOT/Resources/hindi.gbnf" "$REPO_ROOT/Resources/ThirdPartyNotices.txt" "$app/Contents/Resources/"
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

# 12. V04 helper-only, legacy-pair, no-voice, invalid, pin, and manifest checks (offline stubs).
make_whisper_synth_bundle() {
    local out_dir="$1"
    local mode="$2" # none | helper-only | legacy-pair | model-only | nonexec
    local app="$out_dir/Canopy.app"
    local fn="$out_dir/FieldNotes.app"
    rm -rf "$out_dir"
    for name in Canopy FieldNotes; do
        local b="$out_dir/$name.app"
        mkdir -p "$b/Contents/MacOS" "$b/Contents/Resources"
        cat > "$b/Contents/MacOS/$name" <<'SH'
#!/bin/sh
exit 0
SH
        chmod +x "$b/Contents/MacOS/$name"
        cat > "$b/Contents/Info.plist" <<PLIST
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
            cp "$REPO_ROOT/Resources/hindi.gbnf" "$REPO_ROOT/Resources/ThirdPartyNotices.txt" "$b/Contents/Resources/"
            printf 'icon' > "$b/Contents/Resources/Canopy.icns"
            plutil -insert CFBundleIconFile -string Canopy.icns "$b/Contents/Info.plist"
            plutil -insert NSMicrophoneUsageDescription -string "Mic test." "$b/Contents/Info.plist"
            plutil -insert NSScreenCaptureUsageDescription -string "Screen test." "$b/Contents/Info.plist"
            plutil -insert NSCameraUsageDescription -string "Camera test." "$b/Contents/Info.plist"
            plutil -insert NSSpeechRecognitionUsageDescription -string "Speech test." "$b/Contents/Info.plist"
            case "$mode" in
                helper-only|legacy-pair|nonexec)
                    cat > "$b/Contents/MacOS/whisper-cli" <<'SH'
#!/bin/sh
echo "stub whisper-cli"
SH
                    if [[ "$mode" != "nonexec" ]]; then
                        chmod +x "$b/Contents/MacOS/whisper-cli"
                    fi
                    printf 'MIT\n' > "$b/Contents/Resources/whisper-license.txt"
                    ;;
            esac
            if [[ "$mode" == "legacy-pair" || "$mode" == "model-only" ]]; then
                printf 'stub-model-bytes' > "$b/Contents/Resources/ggml-base.bin"
            fi
            if [[ "$mode" == "helper-only" || "$mode" == "legacy-pair" ]]; then
                codesign --force --sign - "$b/Contents/MacOS/whisper-cli" >/dev/null 2>&1
                local sha size
                sha="$(shasum -a 256 "$b/Contents/MacOS/whisper-cli" | awk '{print tolower($1)}')"
                size="$(wc -c < "$b/Contents/MacOS/whisper-cli" | tr -d ' ')"
                /usr/bin/python3 - "$b/Contents/Resources/whisper-helper-manifest.json" "$mode" "$sha" "$size" <<'PY'
import json, sys
from pathlib import Path
out, mode, sha, size = sys.argv[1:]
Path(out).write_text(json.dumps({
    "schema_version": 1,
    "mode": mode,
    "binary_path": "Contents/MacOS/whisper-cli",
    "binary_sha256": sha,
    "binary_size_bytes": int(size),
    "architectures": [],
    "version": "stub-1.0",
    "source_commit": "0000000",
    "model_bundled": mode == "legacy-pair",
    "model_sha1": None,
    "license_file": "Contents/Resources/whisper-license.txt",
    "dependencies": {"tool_available": True, "system": [], "relocatable": [], "non_system": []},
}, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
            fi
        fi
        codesign --force --sign - "$b" >/dev/null 2>&1 || true
    done
}

WH_NONE="$TMP_ROOT/whisper-none"
make_whisper_synth_bundle "$WH_NONE" "none"
NONE_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_NONE" --verify-only --json)"
assert_ok "no-voice bundle passes with whisper_mode=none" \
    /usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["whisper_mode"]=="none" and d["counts"]["fail"]==0, d' "$NONE_JSON"

WH_ONLY="$TMP_ROOT/whisper-helper-only"
make_whisper_synth_bundle "$WH_ONLY" "helper-only"
ONLY_SHA="$(shasum -a 256 "$WH_ONLY/Canopy.app/Contents/MacOS/whisper-cli" | awk '{print tolower($1)}')"
ONLY_JSON="$(CANOPY_WHISPER_SHA256="$ONLY_SHA" "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_ONLY" --verify-only --json)"
assert_ok "helper-only bundle passes with whisper_mode=helper-only and matching SHA-256 pin" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["whisper_mode"] == "helper-only", d["whisper_mode"]
assert d["counts"]["fail"] == 0, d
ids = {c["id"]: c["status"] for c in d["checks"]}
assert ids.get("helper_whisper_pair") == "pass", ids
assert ids.get("helper_whisper_pin") == "pass", ids
assert ids.get("helper_whisper_manifest") == "pass", ids
' "$ONLY_JSON"

assert_fail "helper-only bundle fails on wrong CANOPY_WHISPER_SHA256 pin" \
    env CANOPY_WHISPER_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_ONLY" --verify-only --json

WH_PAIR="$TMP_ROOT/whisper-legacy-pair"
make_whisper_synth_bundle "$WH_PAIR" "legacy-pair"
PAIR_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_PAIR" --verify-only --json)"
assert_ok "legacy-pair bundle passes with whisper_mode=legacy-pair" \
    /usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["whisper_mode"]=="legacy-pair" and d["counts"]["fail"]==0, d' "$PAIR_JSON"

WH_MODEL_ONLY="$TMP_ROOT/whisper-model-only"
make_whisper_synth_bundle "$WH_MODEL_ONLY" "model-only"
assert_fail "model-only bundle without whisper-cli fails verification" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_MODEL_ONLY" --verify-only --json

WH_NONEXEC="$TMP_ROOT/whisper-nonexec"
make_whisper_synth_bundle "$WH_NONEXEC" "nonexec"
assert_fail "non-executable whisper-cli fails verification" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_NONEXEC" --verify-only --json

WH_BAD_MANIFEST="$TMP_ROOT/whisper-bad-manifest"
make_whisper_synth_bundle "$WH_BAD_MANIFEST" "helper-only"
/usr/bin/python3 - "$WH_BAD_MANIFEST/Canopy.app/Contents/Resources/whisper-helper-manifest.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
m = json.loads(p.read_text(encoding="utf-8"))
m["mode"] = "legacy-pair"
p.write_text(json.dumps(m, indent=2) + "\n", encoding="utf-8")
PY
assert_fail "whisper-helper-manifest mode mismatch fails verification" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_BAD_MANIFEST" --verify-only --json

# 13. Regression: source_sha256 pin stays distinct from signed binary_sha256.
WH_SIGNED_PIN="$TMP_ROOT/whisper-signed-pin"
make_whisper_synth_bundle "$WH_SIGNED_PIN" "helper-only"
SRC_PIN="1111111111111111111111111111111111111111111111111111111111111111"
/usr/bin/python3 - "$WH_SIGNED_PIN/Canopy.app/Contents/Resources/whisper-helper-manifest.json" "$SRC_PIN" <<'PY'
import json, sys
from pathlib import Path
p, src_pin = sys.argv[1:]
m = json.loads(Path(p).read_text(encoding="utf-8"))
m["source_sha256"] = src_pin
Path(p).write_text(json.dumps(m, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
codesign --force --sign - "$WH_SIGNED_PIN/Canopy.app" >/dev/null 2>&1
SIGNED_PIN_JSON="$(CANOPY_WHISPER_SHA256="$SRC_PIN" "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_SIGNED_PIN" --verify-only --json)"
assert_ok "source_sha256 pin passes even when signed binary_sha256 differs" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["counts"]["fail"] == 0, d
ids = {c["id"]: c["status"] for c in d["checks"]}
assert ids.get("helper_whisper_pin") == "pass", ids
assert ids.get("helper_whisper_manifest") == "pass", ids
' "$SIGNED_PIN_JSON"

assert_fail "mismatched source_sha256 pin fails verification" \
    env CANOPY_WHISPER_SHA256="2222222222222222222222222222222222222222222222222222222222222222" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_SIGNED_PIN" --verify-only --json

# 14. Regression: explicit helper-only without source directory fails (no silent whisper_mode=none).
assert_fail "--whisper-helper-only without source dir fails in --dry-run" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_ROOT/no-helper-src" --whisper-helper-only --dry-run --json
assert_fail "CANOPY_WHISPER_HELPER_ONLY=1 without source dir fails in --dry-run" \
    env CANOPY_WHISPER_HELPER_ONLY=1 \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_ROOT/no-helper-src" --dry-run --json
assert_fail "--whisper-helper-only without source dir fails before build" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_ROOT/no-helper-src" --whisper-helper-only

# 15. Regression: unresolved @loader_path/@executable_path/@rpath dylibs fail; resolved in-bundle pass.
STUB_BIN_DIR="$TMP_ROOT/stub-otool"
mkdir -p "$STUB_BIN_DIR"
cat > "$STUB_BIN_DIR/otool" <<'SH'
#!/bin/sh
mode="$1"
target="$2"
base="$(basename "$target")"
if [ "$mode" = "-L" ]; then
    printf '%s:\n' "$target"
    if [ -n "${OTOOL_DYLIB_DIR:-}" ] && [ -f "$OTOOL_DYLIB_DIR/${base}.L" ]; then
        cat "$OTOOL_DYLIB_DIR/${base}.L"
    else
        cat "$OTOOL_L_FIXTURE"
    fi
elif [ "$mode" = "-l" ]; then
    if [ -n "${OTOOL_DYLIB_DIR:-}" ] && [ -f "$OTOOL_DYLIB_DIR/${base}.l" ]; then
        cat "$OTOOL_DYLIB_DIR/${base}.l"
    elif [ -n "${OTOOL_LOAD_FIXTURE:-}" ] && [ -f "$OTOOL_LOAD_FIXTURE" ]; then
        cat "$OTOOL_LOAD_FIXTURE"
    fi
elif [ "$mode" = "-D" ]; then
    printf '%s:\n' "$target"
    if [ -n "${OTOOL_DYLIB_DIR:-}" ] && [ -f "$OTOOL_DYLIB_DIR/${base}.D" ]; then
        cat "$OTOOL_DYLIB_DIR/${base}.D"
    fi
fi
SH
chmod +x "$STUB_BIN_DIR/otool"

WH_DEPS="$TMP_ROOT/whisper-deps"
make_whisper_synth_bundle "$WH_DEPS" "helper-only"
OTOOL_L="$TMP_ROOT/otool-libs.txt"
OTOOL_LOAD="$TMP_ROOT/otool-load.txt"

cat > "$OTOOL_L" <<'EOF'
	/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)
	@loader_path/libwhisper.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
: > "$OTOOL_LOAD"
# Note: in bash 3.2 `cat` inside a stub script inherits env vars reliably via explicit export;
# assert_fail checks non-zero exit directly.
assert_fail "unresolved @loader_path dylib fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

cat > "$OTOOL_L" <<'EOF'
	@executable_path/../Frameworks/libggml.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
assert_fail "unresolved @executable_path dylib fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

cat > "$OTOOL_L" <<'EOF'
	@loader_path/../../../outside.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
assert_fail "escaping @loader_path outside app bundle fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

cat > "$OTOOL_L" <<'EOF'
	@rpath/libwhisper.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
cat > "$OTOOL_LOAD" <<'EOF'
Load command 15
          cmd LC_RPATH
      cmdsize 32
         path @loader_path/../Frameworks (offset 12)
EOF
assert_fail "unresolved @rpath dylib fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

# Now stage libwhisper.dylib inside Canopy.app/Contents/Resources/whisper-libs/ and re-sign bundle -> must pass!
cat > "$OTOOL_LOAD" <<'EOF'
Load command 15
          cmd LC_RPATH
      cmdsize 40
         path @loader_path/../Resources/whisper-libs (offset 12)
EOF
mkdir -p "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs"
printf 'stub-dylib' > "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs/libwhisper.dylib"
DYLIB_FIXTURES="$TMP_ROOT/dylib-fixtures"
mkdir -p "$DYLIB_FIXTURES"
# Case A: resolved libwhisper.dylib transitively needs missing @loader_path/libggml.dylib -> MUST FAIL.
cat > "$DYLIB_FIXTURES/libwhisper.dylib.D" <<'EOF'
@rpath/libwhisper.dylib
EOF
cat > "$DYLIB_FIXTURES/libwhisper.dylib.L" <<'EOF'
	@rpath/libwhisper.dylib (compatibility version 0.0.0, current version 0.0.0)
	@loader_path/libggml.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
codesign --force --sign - "$WH_DEPS/Canopy.app" >/dev/null 2>&1
assert_fail "missing transitive @loader_path dylib inside bundled libwhisper.dylib fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" OTOOL_DYLIB_DIR="$DYLIB_FIXTURES" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

# Case B: stage libggml.dylib inside bundle with only system deps -> MUST PASS.
printf 'stub-ggml' > "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs/libggml.dylib"
cat > "$DYLIB_FIXTURES/libggml.dylib.D" <<'EOF'
@loader_path/libggml.dylib
EOF
cat > "$DYLIB_FIXTURES/libggml.dylib.L" <<'EOF'
	@loader_path/libggml.dylib (compatibility version 0.0.0, current version 0.0.0)
	/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)
EOF
codesign --force --sign - "$WH_DEPS/Canopy.app" >/dev/null 2>&1
DEPS_OK_JSON="$(env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" OTOOL_DYLIB_DIR="$DYLIB_FIXTURES" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json)"
assert_ok "resolved in-bundle @rpath and transitive @loader_path dylibs pass verification" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["counts"]["fail"] == 0, d
ids = {c["id"]: c["status"] for c in d["checks"]}
assert ids.get("helper_whisper_deps") == "pass", ids
' "$DEPS_OK_JSON"

# Case C: inherited LC_RPATH expands against the declaring image (whisper-cli), not the nested child.
mkdir -p "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs/whisper"
mv "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs/libwhisper.dylib" \
   "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs/whisper/libwhisper.dylib"
cat > "$OTOOL_L" <<'EOF'
	@rpath/whisper/libwhisper.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
cat > "$DYLIB_FIXTURES/libwhisper.dylib.D" <<'EOF'
@rpath/whisper/libwhisper.dylib
EOF
cat > "$DYLIB_FIXTURES/libwhisper.dylib.L" <<'EOF'
	@rpath/whisper/libwhisper.dylib (compatibility version 0.0.0, current version 0.0.0)
	@rpath/libggml.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
codesign --force --sign - "$WH_DEPS/Canopy.app" >/dev/null 2>&1
INHERITED_OK_JSON="$(env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" OTOOL_DYLIB_DIR="$DYLIB_FIXTURES" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json)"
assert_ok "nested child resolves @rpath using parent-declared LC_RPATH" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["counts"]["fail"] == 0, d
ids = {c["id"]: c["status"] for c in d["checks"]}
assert ids.get("helper_whisper_deps") == "pass", ids
' "$INHERITED_OK_JSON"

# Case D: missing target under inherited LC_RPATH still fails closed.
rm -f "$WH_DEPS/Canopy.app/Contents/Resources/whisper-libs/libggml.dylib"
codesign --force --sign - "$WH_DEPS/Canopy.app" >/dev/null 2>&1
assert_fail "missing target under inherited LC_RPATH fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" OTOOL_DYLIB_DIR="$DYLIB_FIXTURES" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

# Case E: nested child declaring escaping LC_RPATH fails closed.
cat > "$DYLIB_FIXTURES/libwhisper.dylib.l" <<'EOF'
Load command 16
          cmd LC_RPATH
      cmdsize 40
         path @loader_path/../../../../../outside (offset 12)
EOF
cat > "$DYLIB_FIXTURES/libwhisper.dylib.L" <<'EOF'
	@rpath/whisper/libwhisper.dylib (compatibility version 0.0.0, current version 0.0.0)
	@rpath/evil.dylib (compatibility version 0.0.0, current version 0.0.0)
EOF
assert_fail "nested child escaping LC_RPATH fails verification" \
    env PATH="$STUB_BIN_DIR:$PATH" OTOOL_L_FIXTURE="$OTOOL_L" OTOOL_LOAD_FIXTURE="$OTOOL_LOAD" OTOOL_DYLIB_DIR="$DYLIB_FIXTURES" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$WH_DEPS" --verify-only --json

# 16. No demo planner, sample data, or test fixtures inside Canopy.app.
CLEAN_DIST="$TMP_ROOT/clean-no-mocks"
make_whisper_synth_bundle "$CLEAN_DIST" "none"
mkdir -p "$CLEAN_DIST/Canopy.app/Contents/Resources/brain/src/canopy_brain"
printf '[project]\nname = "canopy-brain"\nversion = "0.2.0"\n' > "$CLEAN_DIST/Canopy.app/Contents/Resources/brain/pyproject.toml"
printf 'print("clean")\n' > "$CLEAN_DIST/Canopy.app/Contents/Resources/brain/src/canopy_brain/__init__.py"
printf 'print("cli")\n' > "$CLEAN_DIST/Canopy.app/Contents/Resources/brain/src/canopy_brain/cli.py"
codesign --force --sign - "$CLEAN_DIST/Canopy.app" >/dev/null 2>&1
assert_ok "mock-free bundle passes --check-no-mocks" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$CLEAN_DIST" --verify-only --check-no-mocks --json

MOCK_BIN="$TMP_ROOT/mock-bin"
cp -R "$CLEAN_DIST" "$MOCK_BIN"
printf '#!/bin/sh\necho "Dry run"\n' > "$MOCK_BIN/Canopy.app/Contents/MacOS/Canopy"
chmod +x "$MOCK_BIN/Canopy.app/Contents/MacOS/Canopy"
codesign --force --sign - "$MOCK_BIN/Canopy.app" >/dev/null 2>&1
assert_fail "Canopy binary with Dry run string fails --check-no-mocks" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$MOCK_BIN" --verify-only --check-no-mocks --json

MOCK_DEMO="$TMP_ROOT/mock-demo"
cp -R "$CLEAN_DIST" "$MOCK_DEMO"
printf 'DEFAULT_MODEL = "fake:demo"\n' > "$MOCK_DEMO/Canopy.app/Contents/Resources/brain/src/canopy_brain/cli.py"
codesign --force --sign - "$MOCK_DEMO/Canopy.app" >/dev/null 2>&1
assert_fail "staged brain with fake:demo default fails --check-no-mocks" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$MOCK_DEMO" --verify-only --check-no-mocks --json

REAL_BRAIN_DIST="$TMP_ROOT/real-brain-no-mocks"
make_whisper_synth_bundle "$REAL_BRAIN_DIST" "none"
rm -rf "$REAL_BRAIN_DIST/Canopy.app/Contents/Resources/brain"
"$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$REAL_BRAIN_DIST/Canopy.app/Contents/Resources" --skip-runtime-copy >/dev/null
codesign --force --sign - "$REAL_BRAIN_DIST/Canopy.app" >/dev/null 2>&1
REAL_BRAIN_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$REAL_BRAIN_DIST" --verify-only --check-no-mocks --json)"
assert_ok "real staged canopy_brain passes --check-no-mocks with legacy rejection guard" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["bundle_license_Canopy"]["status"] == "pass", by_id
assert by_id["bundle_no_mocks"]["status"] == "pass", by_id
assert by_id["bundle_no_fixtures"]["status"] == "pass", by_id
' "$REAL_BRAIN_JSON"

FIXTURE_DIST="$TMP_ROOT/fixture-dist"
cp -R "$CLEAN_DIST" "$FIXTURE_DIST"
mkdir -p "$FIXTURE_DIST/Canopy.app/Contents/Resources/fixtures"
printf '{"sample":true}\n' > "$FIXTURE_DIST/Canopy.app/Contents/Resources/fixtures/sample.json"
codesign --force --sign - "$FIXTURE_DIST/Canopy.app" >/dev/null 2>&1
assert_fail "bundle containing fixtures/ dir fails verification" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$FIXTURE_DIST" --verify-only --json

SMOKE_DIST="$TMP_ROOT/smoke-dist"
cp -R "$CLEAN_DIST" "$SMOKE_DIST"
printf '#!/bin/sh\nexit 0\n' > "$SMOKE_DIST/Canopy.app/Contents/MacOS/CanopySmoke"
chmod +x "$SMOKE_DIST/Canopy.app/Contents/MacOS/CanopySmoke"
codesign --force --sign - "$SMOKE_DIST/Canopy.app/Contents/MacOS/CanopySmoke" >/dev/null 2>&1
codesign --force --sign - "$SMOKE_DIST/Canopy.app" >/dev/null 2>&1
SMOKE_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$SMOKE_DIST" --verify-only --json || true)"
assert_ok "bundle containing CanopySmoke binary fails bundle_no_fixtures" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["bundle_no_fixtures"]["status"] == "fail", by_id
' "$SMOKE_JSON"

STAGE_FIXTURE="$TMP_ROOT/stage-fixture/Resources"
mkdir -p "$(dirname "$STAGE_FIXTURE")"
cp -R "$STAGE_1" "$STAGE_FIXTURE"
printf '{"sample":1}\n' > "$STAGE_FIXTURE/brain/sample_data.json"
assert_fail "sample_data.json fails runtime hygiene audit" \
    "$STAGE_SCRIPT" --dest "$STAGE_FIXTURE" --verify-manifest --json

# 17. Missing bundled parts, wrong processor type, and low disk fail with clear messages.
NO_LIC="$TMP_ROOT/no-license"
cp -R "$CLEAN_DIST" "$NO_LIC"
rm -f "$NO_LIC/Canopy.app/Contents/Resources/ThirdPartyNotices.txt"
codesign --force --sign - "$NO_LIC/Canopy.app" >/dev/null 2>&1
assert_fail "missing ThirdPartyNotices.txt fails --check-no-mocks" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$NO_LIC" --verify-only --check-no-mocks --json

for mode in warn fail; do
    args=(--repo-root "$REPO_ROOT" --bundle-dir "$NO_LIC" --verify-only --json)
    if [[ "$mode" == fail ]]; then args+=(--check-no-mocks); fi
    result="$("$BUNDLE_SCRIPT" "${args[@]}" || true)"
    assert_ok "missing third-party notices report $mode" /usr/bin/python3 -c '
import json, sys
check = next(c for c in json.loads(sys.argv[1])["checks"] if c["id"] == "bundle_license_Canopy")
assert check["status"] == sys.argv[2], check
assert "ThirdPartyNotices.txt" in check["message"], check
' "$result" "$mode"
done

ARCH_DIST="$TMP_ROOT/wrong-arch"
cp -R "$CLEAN_DIST" "$ARCH_DIST"
/usr/bin/python3 - "$ARCH_DIST/Canopy.app/Contents/MacOS/Canopy" <<'PY'
import struct, sys
from pathlib import Path
# Write a minimal 64-bit little-endian Mach-O header for x86_64 (CPU_TYPE_X86_64 = 0x01000007).
hdr = struct.pack("<IiiIIII", 0xFEEDFACF, 0x01000007, 3, 2, 0, 0, 0)
Path(sys.argv[1]).write_bytes(hdr)
PY
chmod +x "$ARCH_DIST/Canopy.app/Contents/MacOS/Canopy"
codesign --force --sign - "$ARCH_DIST/Canopy.app" >/dev/null 2>&1 || true
ARCH_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$ARCH_DIST" --verify-only --target-arch arm64 --json || true)"
assert_ok "wrong processor type x86_64 on arm64 fails with clear message" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["bundle_arch_Canopy"]["status"] == "fail", by_id
assert "Wrong processor type" in by_id["bundle_arch_Canopy"]["message"], by_id
' "$ARCH_JSON"

LOW_DISK_JSON="$(CANOPY_AVAILABLE_DISK_MB=128 "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_ROOT/nonexistent-dist" --dry-run --json || true)"
assert_ok "low disk space fails dry-run preflight with clear message" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["build_disk_space"]["status"] == "fail", by_id
assert "Not enough free disk space" in by_id["build_disk_space"]["message"], by_id
' "$LOW_DISK_JSON"

STAGE_LOW_DISK="$TMP_ROOT/stage-low-disk/Resources"
assert_fail "low disk space fails bundle-stage-runtime.sh" \
    env CANOPY_AVAILABLE_DISK_MB=64 "$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$STAGE_LOW_DISK" --skip-runtime-copy --json

# 18. Passive processor check runs before executing candidate Python runtime.
BAD_ARCH_PY="$TMP_ROOT/bad-arch-python"
mkdir -p "$BAD_ARCH_PY/bin"
/usr/bin/python3 - "$BAD_ARCH_PY/bin/python3" <<'PY'
import struct, sys
from pathlib import Path
# Non-executable-code Mach-O header for x86_64; fails on arm64 without invoking binary.
Path(sys.argv[1]).write_bytes(struct.pack("<IiiIIII", 0xFEEDFACF, 0x01000007, 3, 2, 0, 0, 0))
PY
chmod +x "$BAD_ARCH_PY/bin/python3"
STAGE_BAD_ARCH="$TMP_ROOT/stage-bad-arch/Resources"
BAD_ARCH_STAGE_JSON="$("$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$STAGE_BAD_ARCH" --python-runtime "$BAD_ARCH_PY" --target-arch arm64 --json || true)"
assert_ok "bundle-stage-runtime.sh checks Mach-O processor before executing Python" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["stage_python_arch"]["status"] == "fail", by_id
assert "does not match target processor arm64" in by_id["stage_python_arch"]["message"], by_id
assert "stage_python_runtime" not in by_id, by_id
' "$BAD_ARCH_STAGE_JSON"

# 19. Reused staged Python (--skip-runtime-copy) also checks Mach-O architecture before executing.
STAGE_REUSED_BAD="$TMP_ROOT/stage-reused-bad/Resources"
mkdir -p "$STAGE_REUSED_BAD/python/bin"
cp "$BAD_ARCH_PY/bin/python3" "$STAGE_REUSED_BAD/python/bin/python3"
chmod +x "$STAGE_REUSED_BAD/python/bin/python3"
REUSED_BAD_JSON="$("$STAGE_SCRIPT" --repo-root "$REPO_ROOT" --dest "$STAGE_REUSED_BAD" --skip-runtime-copy --target-arch arm64 --json || true)"
assert_ok "bundle-stage-runtime.sh checks Mach-O processor when reusing staged Python" \
    /usr/bin/python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["stage_python_arch"]["status"] == "fail", by_id
assert "does not match target processor arm64" in by_id["stage_python_arch"]["message"], by_id
assert "stage_python_runtime" not in by_id, by_id
' "$REUSED_BAD_JSON"
assert_ok "mismatched reused Python prevents writing runtime-manifest.json" \
    test ! -e "$STAGE_REUSED_BAD/runtime-manifest.json"

# 20. Non-object python metadata in runtime-manifest.json fails with structured JSON and zero stderr traceback.
STAGE_BAD_PY_META="$TMP_ROOT/stage-bad-py-meta/Resources"
mkdir -p "$(dirname "$STAGE_BAD_PY_META")"
cp -R "$STAGE_1" "$STAGE_BAD_PY_META"
printf '{"schema_version": 1, "python": true}\n' > "$STAGE_BAD_PY_META/runtime-manifest.json"
BAD_PY_META_ERR="$TMP_ROOT/bad-py-meta.stderr"
BAD_PY_META_OUT="$("$STAGE_SCRIPT" --dest "$STAGE_BAD_PY_META" --verify-manifest --json 2>"$BAD_PY_META_ERR" || true)"
assert_ok "verify-manifest rejects python=true with structured JSON naming field and empty stderr" \
    /usr/bin/python3 -c '
import json, sys
from pathlib import Path
err = Path(sys.argv[2]).read_text(encoding="utf-8")
assert err == "", f"unexpected stderr: {err!r}"
d = json.loads(sys.argv[1])
assert d["status"] == "fail", d
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["manifest_verify"]["status"] == "fail", by_id
assert "python" in by_id["manifest_verify"]["message"], by_id
' "$BAD_PY_META_OUT" "$BAD_PY_META_ERR"

BAD_BUNDLE_META="$TMP_ROOT/bad-bundle-py-meta"
cp -R "$CLEAN_DIST" "$BAD_BUNDLE_META"
printf '{"schema_version": 1, "python": true}\n' > "$BAD_BUNDLE_META/Canopy.app/Contents/Resources/runtime-manifest.json"
printf 'deadbeef  runtime-manifest.json\n' > "$BAD_BUNDLE_META/Canopy.app/Contents/Resources/SHA256SUMS"
codesign --force --sign - "$BAD_BUNDLE_META/Canopy.app" >/dev/null 2>&1
BAD_BUNDLE_META_ERR="$TMP_ROOT/bad-bundle-py-meta.stderr"
BAD_BUNDLE_META_OUT="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$BAD_BUNDLE_META" --verify-only --verify-manifest --json 2>"$BAD_BUNDLE_META_ERR" || true)"
assert_ok "bundle.sh --verify-manifest forwards structured python-field failure with empty stderr" \
    /usr/bin/python3 -c '
import json, sys
from pathlib import Path
err = Path(sys.argv[2]).read_text(encoding="utf-8")
assert err == "", f"unexpected stderr: {err!r}"
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["bundle_manifest_verify"]["status"] == "fail", by_id
assert "python" in by_id["bundle_manifest_verify"]["message"], by_id
' "$BAD_BUNDLE_META_OUT" "$BAD_BUNDLE_META_ERR"

echo "Offline packaging tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
