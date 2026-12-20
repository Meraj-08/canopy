#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

REPO_ROOT="$DEFAULT_REPO_ROOT"
BUNDLE_DIR=""
MODE="build" # build | verify-only | dry-run
JSON_OUTPUT=0
REQUIRE_PYTHON=0
STAGE_BRAIN="${CANOPY_STAGE_BRAIN:-0}"
CHECK_NOTARY=0
VERIFY_MANIFEST=0
ALLOW_DEV_PATHS=0
PYTHON_RUNTIME_DIR="${CANOPY_PYTHON_RUNTIME_DIR:-}"
SITE_PACKAGES_DIR="${CANOPY_SITE_PACKAGES_DIR:-}"
SIGN_IDENTITY="${CANOPY_SIGN_IDENTITY:--}"
BUNDLE_ID_PREFIX="${CANOPY_BUNDLE_ID_PREFIX:-dev.canopy}"

usage() {
    cat <<'USAGE'
Usage: scripts/bundle.sh [options]

Options:
  --verify-only         Non-destructively verify existing app bundles, signing identity,
                        Info.plist usage descriptions, and Python/helper layout.
  --dry-run             Non-destructively validate source/layout/signing plan (and verify
                        existing bundles if present) without building or signing.
  --bundle-dir <path>   Directory containing Canopy.app and FieldNotes.app (default: <repo-root>/dist).
  --repo-root <path>    Repository root to validate against (default: script parent directory).
  --python-runtime <p>  Stage a relocatable Python 3.11+ runtime into Contents/Resources/python
                        (implies --stage-brain; env: CANOPY_PYTHON_RUNTIME_DIR).
  --site-packages <p>   Pre-populated offline site-packages directory for the staged runtime
                        (env: CANOPY_SITE_PACKAGES_DIR).
  --stage-brain         Stage brain/ into Contents/Resources/brain with manifest and SHA256SUMS
                        (env: CANOPY_STAGE_BRAIN=1).
  --verify-manifest     Verify Contents/Resources/runtime-manifest.json, SHA256SUMS, and hygiene.
  --check-notary        Run offline signing/hardened-runtime/timestamp/stapler/Gatekeeper gates.
  --allow-dev-paths     Allow machine-specific absolute paths during staging/hygiene checks
                        (local diagnostics only; never use for clean-Mac bundles).
  --require-python      Fail verification if neither .venv/bin/python3 nor bundled Python exists.
  --json                Emit verification report as JSON.
  -h, --help            Show this help message.

Environment variables:
  CANOPY_SIGN_IDENTITY       Signing identity (default: "-" for ad-hoc).
  CANOPY_BUNDLE_ID_PREFIX    Bundle identifier prefix (default: "dev.canopy").
  CANOPY_PYTHON_RUNTIME_DIR  Optional relocatable Python 3.11+ runtime directory.
  CANOPY_SITE_PACKAGES_DIR   Optional offline site-packages directory.
  CANOPY_STAGE_BRAIN         Set to 1 to stage brain/ into Canopy.app/Contents/Resources/brain.
  CANOPY_WHISPER_DIR         Optional directory containing whisper-cli, ggml-base.bin, and LICENSE.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --verify-only)
            MODE="verify-only"
            shift
            ;;
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --bundle-dir)
            [[ $# -ge 2 ]] || { echo "Missing value for --bundle-dir" >&2; exit 2; }
            BUNDLE_DIR="$2"
            shift 2
            ;;
        --repo-root)
            [[ $# -ge 2 ]] || { echo "Missing value for --repo-root" >&2; exit 2; }
            REPO_ROOT="$2"
            shift 2
            ;;
        --python-runtime)
            [[ $# -ge 2 ]] || { echo "Missing value for --python-runtime" >&2; exit 2; }
            PYTHON_RUNTIME_DIR="$2"
            STAGE_BRAIN=1
            shift 2
            ;;
        --site-packages)
            [[ $# -ge 2 ]] || { echo "Missing value for --site-packages" >&2; exit 2; }
            SITE_PACKAGES_DIR="$2"
            shift 2
            ;;
        --stage-brain)
            STAGE_BRAIN=1
            shift
            ;;
        --verify-manifest)
            VERIFY_MANIFEST=1
            shift
            ;;
        --check-notary)
            CHECK_NOTARY=1
            shift
            ;;
        --allow-dev-paths)
            ALLOW_DEV_PATHS=1
            shift
            ;;
        --require-python)
            REQUIRE_PYTHON=1
            shift
            ;;
        --json)
            JSON_OUTPUT=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ -n "$PYTHON_RUNTIME_DIR" ]]; then
    STAGE_BRAIN=1
fi

if [[ -z "$BUNDLE_DIR" ]]; then
    BUNDLE_DIR="$REPO_ROOT/dist"
fi

# Accumulate structured findings in a temporary TSV file (id, status, message, remediation)
REPORT_FILE="$(mktemp "${TMPDIR:-/tmp}/canopy-bundle-report.XXXXXX")"
trap 'rm -f "$REPORT_FILE"' EXIT
FAIL_COUNT=0
WARN_COUNT=0
PASS_COUNT=0
SIGN_CLASS="unknown"
SIGN_DETAIL=""

sanitize_tsv() {
    printf '%s' "$1" | tr '\t\r\n' '   '
}

record_check() {
    local id="$1" status="$2" message="$3" remediation="${4:-}"
    printf '%s\t%s\t%s\t%s\n' \
        "$(sanitize_tsv "$id")" \
        "$(sanitize_tsv "$status")" \
        "$(sanitize_tsv "$message")" \
        "$(sanitize_tsv "$remediation")" >> "$REPORT_FILE"
    case "$status" in
        pass) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        warn) WARN_COUNT=$((WARN_COUNT + 1)) ;;
        fail) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
    esac
}

plist_get_raw() {
    local plist="$1" key="$2"
    /usr/bin/plutil -extract "$key" raw -o - "$plist" 2>/dev/null || true
}

is_nonempty_trimmed() {
    local val="$1"
    local trimmed
    trimmed="$(printf '%s' "$val" | awk '{$1=$1; print}')"
    [[ -n "$trimmed" ]]
}

version_at_least() {
    local actual="$1" min_major="$2" min_minor="$3"
    awk -v v="$actual" -v maj="$min_major" -v min="$min_minor" '
        BEGIN {
            n = split(v, parts, ".")
            if (n < 1 || parts[1] !~ /^[0-9]+$/) exit 1
            m1 = parts[1] + 0
            m2 = (n >= 2 && parts[2] ~ /^[0-9]+$/) ? parts[2] + 0 : 0
            if (m1 > maj || (m1 == maj && m2 >= min)) exit 0
            exit 1
        }
    '
}

classify_signing_identity() {
    local identity="$1" context_label="$2"
    local trimmed
    trimmed="$(printf '%s' "$identity" | awk '{$1=$1; print}')"
    if [[ -z "$trimmed" || "$trimmed" == "-" || "$trimmed" == "adhoc" || "$trimmed" == "ad-hoc" ]]; then
        SIGN_CLASS="ad-hoc"
        SIGN_DETAIL="ad-hoc (-)"
        record_check "signing_identity_${context_label}" "warn" \
            "Signing identity is ad-hoc (-); rebuilds change CDHash and create TCC upgrade-persistence risk." \
            "Sign with a stable 'Developer ID Application: <Team>' identity (via CANOPY_SIGN_IDENTITY) so Accessibility, Screen Recording, Microphone, and Camera grants persist across upgrades."
    elif [[ "$trimmed" == "Developer ID Application:"* ]]; then
        SIGN_CLASS="developer-id"
        SIGN_DETAIL="$trimmed"
        record_check "signing_identity_${context_label}" "pass" \
            "Signing identity is Developer ID Application ($trimmed); stable code identity supports TCC persistence across upgrades (notarization is still required for Gatekeeper on clean Macs)."
    else
        SIGN_CLASS="custom"
        SIGN_DETAIL="$trimmed"
        record_check "signing_identity_${context_label}" "warn" \
            "Signing identity is custom/non-Developer-ID ($trimmed); clean-Mac Gatekeeper and upgrade persistence may be restricted." \
            "Use a 'Developer ID Application: <Team>' certificate for clean-Mac distribution."
    fi
}

inspect_bundle_signature() {
    local bundle="$1" label="$2"
    if ! command -v codesign >/dev/null 2>&1; then
        record_check "codesign_${label}" "warn" \
            "codesign tool unavailable; cannot verify bundle signature for $bundle." \
            "Run on macOS with Xcode Command Line Tools installed."
        return 0
    fi

    local verify_err=""
    if verify_err="$(codesign --verify --strict "$bundle" 2>&1)"; then
        record_check "codesign_verify_${label}" "pass" \
            "Strict codesign verification passed for $label."
    else
        record_check "codesign_verify_${label}" "fail" \
            "Strict codesign verification failed for $label: $verify_err" \
            "Sign the bundle (e.g. ./scripts/bundle.sh) with a valid identity or ad-hoc (-) before distribution."
        return 0
    fi

    local info=""
    info="$(codesign -dv --verbose=4 "$bundle" 2>&1 || true)"
    local signature_line="" authority_line="" team_id=""
    signature_line="$(awk -F= '/^Signature=/{print $2; exit}' <<< "$info")"
    authority_line="$(awk -F= '/^Authority=/{print $2; exit}' <<< "$info")"
    team_id="$(awk -F= '/^TeamIdentifier=/{print $2; exit}' <<< "$info")"

    if [[ "$signature_line" == "adhoc" ]]; then
        classify_signing_identity "adhoc" "$label"
    elif [[ -n "$authority_line" ]]; then
        classify_signing_identity "$authority_line" "$label"
        if [[ -n "$team_id" && "$team_id" != "not set" ]]; then
            record_check "team_identifier_${label}" "pass" \
                "TeamIdentifier recorded for $label: $team_id."
        fi
    else
        record_check "signing_identity_${label}" "warn" \
            "Could not determine signing authority from codesign output for $label." \
            "Inspect with 'codesign -dv --verbose=4 $bundle'."
    fi
}

validate_source_layout() {
    local check_pkg="$REPO_ROOT/Package.swift"
    if [[ -f "$check_pkg" ]]; then
        record_check "source_package_swift" "pass" "Found Package.swift."
    else
        record_check "source_package_swift" "fail" \
            "Missing Package.swift at $check_pkg." \
            "Pass --repo-root pointing at the Canopy repository root."
    fi

    local icon_src="$REPO_ROOT/Resources/CanopyIcon.png"
    if [[ -f "$icon_src" ]]; then
        record_check "source_icon" "pass" "Found Resources/CanopyIcon.png."
    else
        record_check "source_icon" "fail" \
            "Missing Resources/CanopyIcon.png at $icon_src." \
            "Ensure CanopyIcon.png is present before bundling."
    fi

    local gbnf_src="$REPO_ROOT/Resources/hindi.gbnf"
    if [[ -f "$gbnf_src" ]]; then
        record_check "source_hindi_grammar" "pass" "Found Resources/hindi.gbnf."
    else
        record_check "source_hindi_grammar" "fail" \
            "Missing Resources/hindi.gbnf at $gbnf_src." \
            "Ensure Resources/hindi.gbnf is present before bundling."
    fi

    # Brain Python source package layout
    local brain_init="$REPO_ROOT/brain/src/canopy_brain/__init__.py"
    local brain_cli="$REPO_ROOT/brain/src/canopy_brain/cli.py"
    local brain_pyproject="$REPO_ROOT/brain/pyproject.toml"
    local bundled_brain_cli="$BUNDLE_DIR/Canopy.app/Contents/Resources/brain/src/canopy_brain/cli.py"

    if [[ -f "$brain_init" && -f "$brain_cli" && -f "$brain_pyproject" ]]; then
        record_check "python_brain_layout" "pass" \
            "Found canopy_brain package layout under brain/src/canopy_brain and brain/pyproject.toml."
    elif [[ -f "$bundled_brain_cli" ]]; then
        record_check "python_brain_layout" "pass" \
            "Found bundled canopy_brain package under Canopy.app/Contents/Resources/brain."
    else
        record_check "python_brain_layout" "fail" \
            "Missing canopy_brain package files (expected brain/src/canopy_brain/{__init__.py,cli.py} and brain/pyproject.toml)." \
            "Ensure the brain Python package is present at repo root or bundled in Contents/Resources/brain."
    fi

    # Explicit Python 3.11+ runtime check (never modifies system or installs packages)
    local py_bin=""
    local bundled_py="$BUNDLE_DIR/Canopy.app/Contents/Resources/python/bin/python3"
    local venv_py="$REPO_ROOT/.venv/bin/python3"
    if [[ -x "$bundled_py" ]]; then
        py_bin="$bundled_py"
    elif [[ -x "$venv_py" ]]; then
        py_bin="$venv_py"
    fi

    if [[ -n "$py_bin" ]]; then
        local py_ver=""
        py_ver="$("$py_bin" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")' 2>/dev/null || true)"
        if [[ -n "$py_ver" ]] && version_at_least "$py_ver" 3 11; then
            record_check "python_runtime" "pass" \
                "Found explicit Python runtime at $py_bin (version $py_ver >= 3.11)."
        elif [[ -n "$py_ver" ]]; then
            record_check "python_runtime" "fail" \
                "Python runtime at $py_bin is $py_ver; Canopy requires Python 3.11 or newer." \
                "Recreate .venv with Python 3.11+ (e.g. python3.11 -m venv .venv)."
        else
            record_check "python_runtime" "fail" \
                "Could not determine Python version for $py_bin." \
                "Ensure the Python binary is executable and functional on this architecture."
        fi
    else
        local missing_status="warn"
        if [[ "$REQUIRE_PYTHON" -eq 1 ]]; then
            missing_status="fail"
        fi
        record_check "python_runtime" "$missing_status" \
            "No explicit Python runtime found (.venv/bin/python3 or Contents/Resources/python/bin/python3); clean Macs cannot rely on system Python 3.9." \
            "Create .venv with Python 3.11+ or bundle a relocatable Python 3.11+ runtime inside Canopy.app/Contents/Resources/python."
    fi
}

validate_bundle_info_and_helpers() {
    local name="$1"
    local bundle="$BUNDLE_DIR/$name.app"
    local plist="$bundle/Contents/Info.plist"
    local expected_id="${BUNDLE_ID_PREFIX}.${name}"

    if [[ ! -d "$bundle" ]]; then
        record_check "bundle_exists_${name}" "fail" \
            "Bundle not found: $bundle." \
            "Run ./scripts/bundle.sh to build and sign $name.app."
        return 1
    fi
    record_check "bundle_exists_${name}" "pass" "Found bundle $bundle."

    if [[ ! -f "$plist" ]]; then
        record_check "info_plist_${name}" "fail" \
            "Missing Info.plist in $bundle/Contents/Info.plist." \
            "Rebuild $name.app via ./scripts/bundle.sh."
        return 1
    fi

    if /usr/bin/plutil -lint "$plist" >/dev/null 2>&1; then
        record_check "info_plist_lint_${name}" "pass" "Info.plist is valid XML/plist for $name."
    else
        record_check "info_plist_lint_${name}" "fail" \
            "Info.plist failed plutil -lint for $name." \
            "Fix malformed Info.plist in $plist."
        return 1
    fi

    local actual_id actual_exec actual_name actual_pkg_type actual_ver actual_short_ver actual_min_os
    actual_id="$(plist_get_raw "$plist" CFBundleIdentifier)"
    actual_exec="$(plist_get_raw "$plist" CFBundleExecutable)"
    actual_name="$(plist_get_raw "$plist" CFBundleName)"
    actual_pkg_type="$(plist_get_raw "$plist" CFBundlePackageType)"
    actual_ver="$(plist_get_raw "$plist" CFBundleVersion)"
    actual_short_ver="$(plist_get_raw "$plist" CFBundleShortVersionString)"
    actual_min_os="$(plist_get_raw "$plist" LSMinimumSystemVersion)"

    if [[ "$actual_id" == "$expected_id" ]]; then
        record_check "bundle_id_${name}" "pass" "CFBundleIdentifier matches expected '$expected_id'."
    else
        record_check "bundle_id_${name}" "fail" \
            "CFBundleIdentifier mismatch for $name: expected '$expected_id', found '${actual_id:-<missing>}'." \
            "Set CFBundleIdentifier to '$expected_id' or pass matching CANOPY_BUNDLE_ID_PREFIX."
    fi

    local exec_path="$bundle/Contents/MacOS/$name"
    if [[ "$actual_exec" == "$name" && -x "$exec_path" ]]; then
        record_check "bundle_executable_${name}" "pass" \
            "CFBundleExecutable '$actual_exec' exists and is executable."
    else
        record_check "bundle_executable_${name}" "fail" \
            "Executable check failed for $name (CFBundleExecutable='${actual_exec:-<missing>}', path='$exec_path')." \
            "Ensure Contents/MacOS/$name exists, is executable, and matches CFBundleExecutable."
    fi

    if [[ "$actual_name" == "$name" && "$actual_pkg_type" == "APPL" ]]; then
        record_check "bundle_metadata_${name}" "pass" \
            "CFBundleName='$actual_name' and CFBundlePackageType='$actual_pkg_type'."
    else
        record_check "bundle_metadata_${name}" "fail" \
            "Metadata mismatch for $name (CFBundleName='${actual_name:-<missing>}', CFBundlePackageType='${actual_pkg_type:-<missing>}')." \
            "Set CFBundleName to '$name' and CFBundlePackageType to 'APPL'."
    fi

    if is_nonempty_trimmed "$actual_ver" && is_nonempty_trimmed "$actual_short_ver"; then
        record_check "bundle_version_${name}" "pass" \
            "Bundle version metadata present ($actual_short_ver / $actual_ver)."
    else
        record_check "bundle_version_${name}" "fail" \
            "Missing CFBundleVersion or CFBundleShortVersionString for $name." \
            "Populate both CFBundleVersion and CFBundleShortVersionString in Info.plist."
    fi

    if [[ -n "$actual_min_os" ]] && version_at_least "$actual_min_os" 14 0; then
        record_check "min_system_version_${name}" "pass" \
            "LSMinimumSystemVersion is $actual_min_os (>= 14.0)."
    else
        record_check "min_system_version_${name}" "fail" \
            "LSMinimumSystemVersion is '${actual_min_os:-<missing>}'; expected >= 14.0." \
            "Set LSMinimumSystemVersion to at least 14.0 to match Package.swift."
    fi

    if [[ "$name" == "Canopy" ]]; then
        # Required Info.plist usage descriptions (mic, screen, camera, speech)
        local key label value
        for pair in \
            "NSMicrophoneUsageDescription:Microphone" \
            "NSScreenCaptureUsageDescription:Screen Recording" \
            "NSCameraUsageDescription:Camera" \
            "NSSpeechRecognitionUsageDescription:Speech Recognition"; do
            key="${pair%%:*}"
            label="${pair#*:}"
            value="$(plist_get_raw "$plist" "$key")"
            if is_nonempty_trimmed "$value"; then
                record_check "usage_desc_${key}" "pass" \
                    "$key ($label) is present and non-empty."
            else
                record_check "usage_desc_${key}" "fail" \
                    "$key ($label) is missing or empty in Canopy Info.plist." \
                    "Add a clear, non-empty $key string to Canopy.app/Contents/Info.plist."
            fi
        done

        # Accessibility (AX) TCC caveat: macOS has no Info.plist usage description key for AX
        record_check "usage_desc_accessibility_tcc" "warn" \
            "Accessibility (AX) has no Info.plist usage description key on macOS; runtime AXIsProcessTrusted() requires a user grant in System Settings > Privacy & Security > Accessibility." \
            "Pair Accessibility consent with a stable Developer ID signature so grants survive rebuilds/upgrades."

        # Bundled app resources
        local icon_file
        icon_file="$(plist_get_raw "$plist" CFBundleIconFile)"
        if [[ "$icon_file" == "Canopy.icns" && -s "$bundle/Contents/Resources/Canopy.icns" ]]; then
            record_check "bundle_icon_Canopy" "pass" "CFBundleIconFile=Canopy.icns and icon file present."
        else
            record_check "bundle_icon_Canopy" "fail" \
                "Canopy icon check failed (CFBundleIconFile='${icon_file:-<missing>}', file='$bundle/Contents/Resources/Canopy.icns')." \
                "Rebuild Canopy.app via ./scripts/bundle.sh to generate Canopy.icns."
        fi

        if [[ -s "$bundle/Contents/Resources/hindi.gbnf" ]]; then
            record_check "bundle_hindi_grammar_Canopy" "pass" "Bundled hindi.gbnf grammar present."
        else
            record_check "bundle_hindi_grammar_Canopy" "fail" \
                "Missing Contents/Resources/hindi.gbnf in Canopy.app." \
                "Copy Resources/hindi.gbnf into Canopy.app/Contents/Resources/."
        fi

        # Optional whisper helper pair consistency
        local w_bin="$bundle/Contents/MacOS/whisper-cli"
        local w_model="$bundle/Contents/Resources/ggml-base.bin"
        local w_license="$bundle/Contents/Resources/whisper-license.txt"
        if [[ ! -e "$w_bin" && ! -e "$w_model" ]]; then
            record_check "helper_whisper_pair" "pass" \
                "Optional whisper-cli helper and ggml-base.bin model are not bundled."
        elif [[ -x "$w_bin" && -r "$w_model" && -s "$w_model" ]]; then
            record_check "helper_whisper_pair" "pass" \
                "Bundled whisper-cli helper and ggml-base.bin model pair are present."
            if [[ -s "$w_license" ]]; then
                record_check "helper_whisper_license" "pass" "Bundled whisper-license.txt is present."
            else
                record_check "helper_whisper_license" "warn" \
                    "Bundled whisper-cli helper is missing Contents/Resources/whisper-license.txt." \
                    "Copy the whisper LICENSE file into Contents/Resources/whisper-license.txt."
            fi
            if command -v codesign >/dev/null 2>&1; then
                local helper_sig_err=""
                if helper_sig_err="$(codesign --verify --strict "$w_bin" 2>&1)"; then
                    record_check "codesign_verify_whisper_cli" "pass" \
                        "Strict codesign verification passed for bundled whisper-cli."
                else
                    record_check "codesign_verify_whisper_cli" "fail" \
                        "Strict codesign verification failed for whisper-cli: $helper_sig_err" \
                        "Sign Contents/MacOS/whisper-cli before signing Canopy.app."
                fi
            fi
        else
            record_check "helper_whisper_pair" "fail" \
                "Incomplete or invalid whisper helper bundle (bin='$w_bin', model='$w_model')." \
                "Bundle both an executable whisper-cli and a readable non-empty ggml-base.bin, or remove both."
        fi
    fi

    inspect_bundle_signature "$bundle" "$name"

    if [[ "$CHECK_NOTARY" -eq 1 ]]; then
        check_notary_gates "$bundle" "$name"
    fi

    if [[ "$name" == "Canopy" && "$VERIFY_MANIFEST" -eq 1 ]]; then
        verify_bundle_manifest "$bundle/Contents/Resources"
    fi
}

check_notary_gates() {
    local bundle="$1" label="$2"
    if ! command -v codesign >/dev/null 2>&1; then
        record_check "notary_tools_${label}" "warn" \
            "codesign unavailable; clean-Mac notary gate requires macOS with Xcode CLT."
        return 0
    fi

    local info=""
    info="$(codesign -dv --verbose=4 "$bundle" 2>&1 || true)"
    if grep -q "flags=.*(runtime)" <<< "$info"; then
        record_check "notary_hardened_runtime_${label}" "pass" \
            "Hardened runtime flag is enabled for $label."
    else
        record_check "notary_hardened_runtime_${label}" "warn" \
            "Hardened runtime flag is not enabled for $label (human gate for notarization)." \
            "Sign with 'Developer ID Application: <Team>' using --options runtime --timestamp."
    fi

    if grep -qE "^Timestamp=" <<< "$info"; then
        record_check "notary_timestamp_${label}" "pass" \
            "Secure signing timestamp present for $label."
    else
        record_check "notary_timestamp_${label}" "warn" \
            "No secure timestamp recorded for $label (required by Apple notarization)." \
            "Pass --timestamp with a Developer ID Application certificate."
    fi

    if command -v xcrun >/dev/null 2>&1; then
        if xcrun stapler validate "$bundle" >/dev/null 2>&1; then
            record_check "notary_stapler_${label}" "pass" \
                "Notarization ticket is stapled and valid for $label."
        else
            record_check "notary_stapler_${label}" "warn" \
                "No stapled notarization ticket found for $label (expected for local/offline builds)." \
                "Human gate: notarize with 'xcrun notarytool submit' and run 'xcrun stapler staple'."
        fi
    fi

    if command -v spctl >/dev/null 2>&1; then
        local spctl_out=""
        if spctl_out="$(spctl --assess --type execute --verbose "$bundle" 2>&1)"; then
            record_check "gatekeeper_spctl_${label}" "pass" \
                "Gatekeeper assessment passed for $label."
        else
            record_check "gatekeeper_spctl_${label}" "warn" \
                "Gatekeeper assessment did not pass for $label (clean-Mac human gate): $spctl_out" \
                "Requires Developer ID signing and Apple notarization before Gatekeeper distribution."
        fi
    fi
}

verify_bundle_manifest() {
    local res_dir="$1"
    local stage_script="$SCRIPT_DIR/bundle-stage-runtime.sh"
    if [[ ! -x "$stage_script" ]]; then
        record_check "bundle_manifest_verify" "fail" \
            "Missing executable $stage_script." \
            "Restore scripts/bundle-stage-runtime.sh with chmod +x."
        return 0
    fi
    local args=(--dest "$res_dir" --verify-manifest --json)
    if [[ "$ALLOW_DEV_PATHS" -eq 1 ]]; then
        args+=(--allow-dev-paths)
    fi
    local out=""
    if out="$("$stage_script" "${args[@]}" 2>&1)"; then
        record_check "bundle_manifest_verify" "pass" \
            "Staged runtime manifest, SHA256SUMS, and hygiene checks passed for $res_dir."
    else
        local reason
        reason="$(/usr/bin/python3 -c 'import json,sys
try:
    d=json.loads(sys.argv[1])
    fails=[c["message"] for c in d.get("checks",[]) if c.get("status")=="fail"]
    print("; ".join(fails) or "verification failed")
except Exception:
    print(sys.argv[1][:240])' "$out" 2>/dev/null || echo "verification failed")"
        record_check "bundle_manifest_verify" "fail" \
            "Staged runtime manifest/hygiene verification failed: $reason" \
            "Re-stage Contents/Resources cleanly with scripts/bundle-stage-runtime.sh."
    fi
}

sign_nested_runtime_binaries() {
    local py_dir="$1"
    [[ -d "$py_dir" ]] || return 0
    # Sign Mach-O shared libraries and executables inside-out before sealing Canopy.app.
    local bin_path
    while IFS= read -r -d '' bin_path; do
        if file "$bin_path" 2>/dev/null | grep -q "Mach-O"; then
            sign_path "$bin_path"
        fi
    done < <(find "$py_dir" -type f \( -name '*.so' -o -name '*.dylib' -o -path '*/bin/*' \) -print0)
}

emit_report() {
    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        /usr/bin/python3 - "$REPORT_FILE" "$MODE" "$REPO_ROOT" "$BUNDLE_DIR" "$SIGN_CLASS" "$SIGN_DETAIL" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" <<'PY'
import json, sys

report_file, mode, repo_root, bundle_dir, sign_class, sign_detail, p, w, f = sys.argv[1:]
checks = []
with open(report_file, "r", encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split("\t", 3)
        while len(parts) < 4:
            parts.append("")
        cid, status, msg, rem = parts
        entry = {"id": cid, "status": status, "message": msg}
        if rem:
            entry["remediation"] = rem
        checks.append(entry)

overall = "fail" if int(f) > 0 else ("warn" if int(w) > 0 else "pass")
print(json.dumps({
    "mode": mode,
    "status": overall,
    "repo_root": repo_root,
    "bundle_dir": bundle_dir,
    "signing_class": sign_class,
    "signing_identity": sign_detail,
    "counts": {"pass": int(p), "warn": int(w), "fail": int(f)},
    "checks": checks,
}, indent=2))
PY
    else
        echo "Canopy bundle report (mode=$MODE, bundle_dir=$BUNDLE_DIR, signing=$SIGN_CLASS)"
        while IFS=$'\t' read -r cid status msg rem; do
            [[ -n "${cid:-}" ]] || continue
            local upper
            upper="$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')"
            echo "  [$upper] $cid: $msg"
            if [[ -n "${rem:-}" ]]; then
                echo "          fix: $rem"
            fi
        done < "$REPORT_FILE"
        echo "Summary: $PASS_COUNT pass, $WARN_COUNT warn, $FAIL_COUNT fail"
    fi
}

make_dock_icon() (
    local source="$1" output="$2" metadata property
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

    local scratch
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/canopy-icon.XXXXXX")"
    trap 'rm -rf "$scratch"' EXIT
    mkdir "$scratch/Canopy.iconset"
    local size
    for size in 16 32 128 256 512; do
        /usr/bin/sips -z "$size" "$size" "$source" \
            --out "$scratch/Canopy.iconset/icon_${size}x${size}.png" > /dev/null
        /usr/bin/sips -z "$((2 * size))" "$((2 * size))" "$source" \
            --out "$scratch/Canopy.iconset/icon_${size}x${size}@2x.png" > /dev/null
    done
    /usr/bin/iconutil -c icns "$scratch/Canopy.iconset" -o "$scratch/Canopy.icns"
    mv -f "$scratch/Canopy.icns" "$output"
)

sign_path() {
    local target="$1"
    if [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
        codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$target"
    else
        codesign --force --sign "$SIGN_IDENTITY" "$target"
    fi
}

run_verification() {
    validate_source_layout
    local canopy_id="" fieldnotes_id=""
    if [[ "$MODE" == "verify-only" || ( "$MODE" == "dry-run" && ( -d "$BUNDLE_DIR/Canopy.app" || -d "$BUNDLE_DIR/FieldNotes.app" ) ) ]]; then
        validate_bundle_info_and_helpers Canopy || true
        validate_bundle_info_and_helpers FieldNotes || true
        if [[ -f "$BUNDLE_DIR/Canopy.app/Contents/Info.plist" && -f "$BUNDLE_DIR/FieldNotes.app/Contents/Info.plist" ]]; then
            canopy_id="$(plist_get_raw "$BUNDLE_DIR/Canopy.app/Contents/Info.plist" CFBundleIdentifier)"
            fieldnotes_id="$(plist_get_raw "$BUNDLE_DIR/FieldNotes.app/Contents/Info.plist" CFBundleIdentifier)"
            if [[ -n "$canopy_id" && -n "$fieldnotes_id" && "$canopy_id" != "$fieldnotes_id" ]]; then
                record_check "bundle_ids_distinct" "pass" \
                    "Canopy ($canopy_id) and FieldNotes ($fieldnotes_id) use distinct bundle identifiers."
            else
                record_check "bundle_ids_distinct" "fail" \
                    "Canopy ($canopy_id) and FieldNotes ($fieldnotes_id) do not have distinct non-empty bundle identifiers." \
                    "Assign unique CFBundleIdentifier values to each bundle."
            fi
        fi
    else
        # Pre-build dry-run: report planned bundle IDs, required usage keys, and signing classification
        classify_signing_identity "$SIGN_IDENTITY" "planned"
        record_check "planned_bundle_ids" "pass" \
            "Planned bundle IDs: Canopy='${BUNDLE_ID_PREFIX}.Canopy', FieldNotes='${BUNDLE_ID_PREFIX}.FieldNotes'."
        record_check "planned_usage_descriptions" "pass" \
            "Planned Info.plist usage descriptions: NSMicrophoneUsageDescription, NSScreenCaptureUsageDescription, NSCameraUsageDescription, NSSpeechRecognitionUsageDescription."
        record_check "usage_desc_accessibility_tcc" "warn" \
            "Accessibility (AX) has no Info.plist usage description key on macOS; runtime AXIsProcessTrusted() requires a user grant in System Settings > Privacy & Security > Accessibility." \
            "Pair Accessibility consent with a stable Developer ID signature so grants survive rebuilds/upgrades."
    fi
}

if [[ "$MODE" == "verify-only" || "$MODE" == "dry-run" ]]; then
    run_verification
    emit_report
    [[ "$FAIL_COUNT" -eq 0 ]] || exit 1
    exit 0
fi

cd "$REPO_ROOT"
classify_signing_identity "$SIGN_IDENTITY" "configured"
swift build -c release
bin="$(swift build -c release --show-bin-path)"
for name in Canopy FieldNotes; do
    bundle="$BUNDLE_DIR/$name.app"
    mkdir -p "$bundle/Contents/MacOS"
    cp "$bin/$name" "$bundle/Contents/MacOS/$name"
    cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>${BUNDLE_ID_PREFIX}.$name</string>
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
        cp Resources/hindi.gbnf Resources/Freefall-LICENSE.txt "$bundle/Contents/Resources/"
        make_dock_icon Resources/CanopyIcon.png "$bundle/Contents/Resources/Canopy.icns"
        plist="$bundle/Contents/Info.plist"
        plutil -insert CFBundleIconFile -string Canopy.icns "$plist"
        plutil -insert NSScreenCaptureUsageDescription -string "Capture a selected poster region or share a checked app window with your configured planner during Live mode." "$plist"
        plutil -insert NSCameraUsageDescription -string "Play rock paper scissors using hand poses on this Mac." "$plist"
        plutil -insert NSMicrophoneUsageDescription -string "Record a voice command or listen for commands while Live mode is on." "$plist"
        plutil -insert NSSpeechRecognitionUsageDescription -string "Transcribe recorded commands using Apple Speech." "$plist"
        if [[ "$STAGE_BRAIN" -eq 1 ]]; then
            local stage_args=(
                --repo-root "$REPO_ROOT"
                --dest "$bundle/Contents/Resources"
                --bundle-id "${BUNDLE_ID_PREFIX}.Canopy"
                --bundle-version "0.1"
                --signing-class "$SIGN_CLASS"
            )
            if [[ -n "$PYTHON_RUNTIME_DIR" ]]; then
                stage_args+=(--python-runtime "$PYTHON_RUNTIME_DIR")
            else
                stage_args+=(--skip-runtime-copy)
            fi
            if [[ -n "$SITE_PACKAGES_DIR" ]]; then
                stage_args+=(--site-packages "$SITE_PACKAGES_DIR")
            fi
            if [[ "$ALLOW_DEV_PATHS" -eq 1 ]]; then
                stage_args+=(--allow-dev-paths)
            fi
            "$SCRIPT_DIR/bundle-stage-runtime.sh" "${stage_args[@]}"
            sign_nested_runtime_binaries "$bundle/Contents/Resources/python"
            local refresh_args=(--dest "$bundle/Contents/Resources" --refresh-checksums)
            if [[ "$ALLOW_DEV_PATHS" -eq 1 ]]; then
                refresh_args+=(--allow-dev-paths)
            fi
            "$SCRIPT_DIR/bundle-stage-runtime.sh" "${refresh_args[@]}"
        fi
        if [[ -n "${CANOPY_WHISPER_DIR:-}" ]]; then
            model="$CANOPY_WHISPER_DIR/ggml-base.bin"
            [[ "$(shasum "$model" | cut -d' ' -f1)" == 465707469ff3a37a2b9b8d8f89f2f99de7299dac ]] || exit 1
            mkdir -p "$bundle/Contents/Resources"
            cp "$model" "$bundle/Contents/Resources/"
            cp "$CANOPY_WHISPER_DIR/LICENSE" "$bundle/Contents/Resources/whisper-license.txt"
            cp "$CANOPY_WHISPER_DIR/build/bin/whisper-cli" "$bundle/Contents/MacOS/"
            sign_path "$bundle/Contents/MacOS/whisper-cli"
        fi
    fi
    sign_path "$bundle"
    codesign --verify --strict "$bundle"
done

MODE="verify-only"
run_verification
emit_report
[[ "$FAIL_COUNT" -eq 0 ]] || exit 1
