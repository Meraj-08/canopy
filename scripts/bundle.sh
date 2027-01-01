#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

REPO_ROOT="$DEFAULT_REPO_ROOT"
BUNDLE_DIR=""
METADATA_ONLY=0
OPTIONAL_FIELDNOTES=0
MODE="build" # build | verify-only | dry-run
JSON_OUTPUT=0
REQUIRE_PYTHON=0
STAGE_BRAIN="${CANOPY_STAGE_BRAIN:-0}"
CHECK_NOTARY=0
VERIFY_MANIFEST=0
CHECK_NO_MOCKS="${CANOPY_CHECK_NO_MOCKS:-0}"
HOST_ARCH="${CANOPY_HOST_ARCH:-$(uname -m)}"
MIN_FREE_MB="${CANOPY_MIN_FREE_MB:-1024}"
ALLOW_DEV_PATHS=0
PYTHON_RUNTIME_DIR="${CANOPY_PYTHON_RUNTIME_DIR:-}"
SITE_PACKAGES_DIR="${CANOPY_SITE_PACKAGES_DIR:-}"
SIGN_IDENTITY="${CANOPY_SIGN_IDENTITY:--}"
LOCAL_KEYCHAIN=""
BUNDLE_ID_PREFIX="${CANOPY_BUNDLE_ID_PREFIX:-dev.canopy}"
APP_VERSION="${CANOPY_APP_VERSION:-0.1}"
BUILD_NUMBER="${CANOPY_BUILD_NUMBER:-1}"
WHISPER_HELPER_ONLY="${CANOPY_WHISPER_HELPER_ONLY:-0}"
WHISPER_HELPER_DIR="${CANOPY_WHISPER_HELPER_DIR:-}"
WHISPER_EXPECTED_SHA256="${CANOPY_WHISPER_SHA256:-}"
WHISPER_VERSION="${CANOPY_WHISPER_VERSION:-}"
WHISPER_COMMIT="${CANOPY_WHISPER_COMMIT:-}"
WHISPER_MODE="none"

usage() {
    cat <<'USAGE'
Usage: scripts/bundle.sh [options]

Options:
  --verify-only         Non-destructively verify existing app bundles, signing identity,
                        Info.plist usage descriptions, and Python/helper layout.
  --dry-run             Non-destructively validate source/layout/signing plan (and verify
                        existing bundles if present) without building or signing.
  --metadata-only       Verify without executing the packaged Python interpreter.
  --optional-fieldnotes Allow absent FieldNotes.app, validating it when present.
  --local-keychain <p>  Dedicated keychain for a fingerprint-pinned local build only.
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
  --check-no-mocks      Fail if the built app or staged brain contains fake:demo defaults or mock/demo UI strings.
  --target-arch <arch>  Expected host processor architecture (default: uname -m; env: CANOPY_HOST_ARCH).
  --allow-dev-paths     Allow machine-specific absolute paths during staging/hygiene checks
                        (local diagnostics only; never use for clean-Mac bundles).
  --whisper-helper-only Stage signed whisper-cli helper and license/manifest without ggml-base.bin.
  --whisper-helper-dir <p>  Directory containing whisper-cli (or build/bin/whisper-cli) and LICENSE
                        (implies --whisper-helper-only; env: CANOPY_WHISPER_HELPER_DIR).
  --require-python      Fail verification if neither .venv/bin/python3 nor bundled Python exists.
  --json                Emit verification report as JSON.
  -h, --help            Show this help message.

Environment variables:
  CANOPY_SIGN_IDENTITY       Signing identity (default: "-" for ad-hoc).
  CANOPY_BUNDLE_ID_PREFIX    Bundle identifier prefix (default: "dev.canopy").
  CANOPY_APP_VERSION         CFBundleShortVersionString & runtime manifest version (default: "0.1").
  CANOPY_BUILD_NUMBER        CFBundleVersion build number (default: "1").
  CANOPY_PYTHON_RUNTIME_DIR  Optional relocatable Python 3.11+ runtime directory.
  CANOPY_SITE_PACKAGES_DIR   Optional offline site-packages directory.
  CANOPY_STAGE_BRAIN         Set to 1 to stage brain/ into Canopy.app/Contents/Resources/brain.
  CANOPY_WHISPER_DIR         Optional directory containing whisper-cli, ggml-base.bin, and LICENSE.
  CANOPY_WHISPER_HELPER_DIR  Optional directory for helper-only packaging (no ggml-base.bin).
  CANOPY_WHISPER_HELPER_ONLY Set to 1 to stage helper-only without ggml-base.bin.
  CANOPY_WHISPER_SHA256      Optional pinned SHA-256 hex digest for whisper-cli.
  CANOPY_WHISPER_VERSION     Optional version string recorded in whisper-helper-manifest.json.
  CANOPY_WHISPER_COMMIT      Optional source commit recorded in whisper-helper-manifest.json.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --metadata-only) METADATA_ONLY=1; shift ;;
        --optional-fieldnotes) OPTIONAL_FIELDNOTES=1; shift ;;
        --verify-only)
            MODE="verify-only"
            shift
            ;;
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --local-keychain)
            [[ $# -ge 2 && -z "$LOCAL_KEYCHAIN" && "$2" == /* && -f "$2" && ! -L "$2" ]] || {
                echo "Expected one absolute local keychain file" >&2
                exit 2
            }
            LOCAL_KEYCHAIN="$2"
            shift 2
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
        --check-no-mocks)
            CHECK_NO_MOCKS=1
            shift
            ;;
        --target-arch)
            [[ $# -ge 2 ]] || { echo "Missing value for --target-arch" >&2; exit 2; }
            HOST_ARCH="$2"
            shift 2
            ;;
        --allow-dev-paths)
            ALLOW_DEV_PATHS=1
            shift
            ;;
        --whisper-helper-only)
            WHISPER_HELPER_ONLY=1
            shift
            ;;
        --whisper-helper-dir)
            [[ $# -ge 2 ]] || { echo "Missing value for --whisper-helper-dir" >&2; exit 2; }
            WHISPER_HELPER_DIR="$2"
            WHISPER_HELPER_ONLY=1
            shift 2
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

if [[ -n "$LOCAL_KEYCHAIN" ]]; then
    [[ "$MODE" == build && "$CHECK_NOTARY" -eq 0 && "$SIGN_IDENTITY" =~ ^[0-9A-F]{40}$ ]] || {
        echo "A dedicated keychain requires a local build and a certificate fingerprint" >&2
        exit 2
    }
fi

if [[ -n "$PYTHON_RUNTIME_DIR" ]]; then
    STAGE_BRAIN=1
fi

if [[ -n "$WHISPER_HELPER_DIR" ]]; then
    WHISPER_HELPER_ONLY=1
fi

if [[ "$MODE" == "build" && "$WHISPER_HELPER_ONLY" -eq 1 && -z "$WHISPER_HELPER_DIR" && -z "${CANOPY_WHISPER_DIR:-}" ]]; then
    echo "Helper-only staging requested (--whisper-helper-only / CANOPY_WHISPER_HELPER_ONLY=1) but neither CANOPY_WHISPER_HELPER_DIR nor CANOPY_WHISPER_DIR is set." >&2
    exit 2
fi

if [[ "$MODE" != verify-only && ( "$METADATA_ONLY" == 1 || "$OPTIONAL_FIELDNOTES" == 1 ) ]]; then
    echo "--metadata-only and --optional-fieldnotes require --verify-only" >&2
    exit 2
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
CANOPY_CLASS="unknown"
FIELDNOTES_CLASS=""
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

    if [[ "$METADATA_ONLY" == 1 && -x "$bundled_py" ]]; then
        record_check "python_runtime" "warn" "Bundled interpreter present. Version probe skipped for passive verification."
    elif [[ "$METADATA_ONLY" == 1 ]]; then
        record_check "python_runtime" "fail" "Missing executable bundled Python."
    elif [[ -n "$py_bin" ]]; then
        local py_ver=""
        py_ver="$("$py_bin" -I -B -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")' 2>/dev/null || true)"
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

        local notices="$bundle/Contents/Resources/ThirdPartyNotices.txt"
        if [[ -f "$notices" && ! -L "$notices" && -s "$notices" ]]; then
            record_check "bundle_license_Canopy" "pass" "Bundled ThirdPartyNotices.txt present."
        else
            local severity="warn"
            if [[ "$CHECK_NO_MOCKS" -eq 1 ]]; then severity="fail"; fi
            record_check "bundle_license_Canopy" "$severity" \
                "Missing or invalid Contents/Resources/ThirdPartyNotices.txt in Canopy.app." \
                "Copy Resources/ThirdPartyNotices.txt into Canopy.app/Contents/Resources/."
        fi

        check_no_fixtures_and_mocks "$bundle"

        # Optional whisper helper consistency (no-voice, helper-only V04, or legacy pair)
        local w_bin="$bundle/Contents/MacOS/whisper-cli"
        local w_model="$bundle/Contents/Resources/ggml-base.bin"
        local w_license="$bundle/Contents/Resources/whisper-license.txt"
        if [[ ! -e "$w_bin" && ! -e "$w_model" ]]; then
            WHISPER_MODE="none"
            record_check "helper_whisper_pair" "pass" \
                "Optional whisper-cli helper and ggml-base.bin model are not bundled (no-voice configuration)."
        elif [[ -e "$w_model" && ! -e "$w_bin" ]]; then
            WHISPER_MODE="invalid"
            record_check "helper_whisper_pair" "fail" \
                "Bundled ggml-base.bin model found without executable whisper-cli helper (model='$w_model')." \
                "Bundle an executable Contents/MacOS/whisper-cli with the model, or remove Contents/Resources/ggml-base.bin."
        elif [[ -e "$w_bin" && ! -x "$w_bin" ]]; then
            WHISPER_MODE="invalid"
            record_check "helper_whisper_pair" "fail" \
                "Bundled whisper-cli helper is not executable (bin='$w_bin')." \
                "Set execute permissions on Contents/MacOS/whisper-cli and re-sign Canopy.app."
        elif [[ -x "$w_bin" && ! -e "$w_model" ]]; then
            WHISPER_MODE="helper-only"
            record_check "helper_whisper_pair" "pass" \
                "Bundled whisper-cli helper present without weights (helper-only V04 configuration; requires verified external model at launch)."
            verify_bundled_whisper_helper "$w_bin" "$bundle/Contents/Resources" "$w_license" "helper-only"
        elif [[ -x "$w_bin" && -r "$w_model" && -s "$w_model" ]]; then
            WHISPER_MODE="legacy-pair"
            record_check "helper_whisper_pair" "pass" \
                "Bundled whisper-cli helper and ggml-base.bin model pair are present (legacy bundled configuration)."
            verify_bundled_whisper_helper "$w_bin" "$bundle/Contents/Resources" "$w_license" "legacy-pair"
        else
            WHISPER_MODE="invalid"
            record_check "helper_whisper_pair" "fail" \
                "Incomplete or invalid whisper helper bundle (bin='$w_bin', model='$w_model')." \
                "Provide an executable whisper-cli (alone for helper-only, or with a readable non-empty ggml-base.bin for legacy pair), or remove both."
        fi
    fi

    check_bundle_architecture "$bundle" "$name"

    inspect_bundle_signature "$bundle" "$name"

    if [[ "$CHECK_NOTARY" -eq 1 ]]; then
        check_notary_gates "$bundle" "$name"
    fi

    if [[ "$name" == "Canopy" && "$VERIFY_MANIFEST" -eq 1 ]]; then
        verify_bundle_manifest "$bundle/Contents/Resources"
    fi
}

collect_whisper_deps_json() {
    local bin_path="$1"
    if ! command -v otool >/dev/null 2>&1; then
        printf '{"tool_available":false,"system":[],"relocatable":[],"unresolved_relocatable":[],"non_system":[]}'
        return 0
    fi
    /usr/bin/python3 - "$bin_path" <<'PY'
from __future__ import annotations
import json, re, subprocess, sys
from collections import deque
from pathlib import Path

exec_path = Path(sys.argv[1]).resolve()
exec_dir = exec_path.parent
if exec_dir.name == "MacOS" and exec_dir.parent.name == "Contents":
    bundle_root = exec_dir.parent.parent.resolve()
else:
    bundle_root = exec_dir.resolve()

def run_otool(*args: str) -> tuple[int, str]:
    r = subprocess.run(["otool", *args], capture_output=True, text=True)
    return r.returncode, r.stdout

def parse_rpaths(load_text: str) -> list[str]:
    rpaths = []
    in_rpath = False
    for raw in load_text.splitlines():
        stripped = raw.strip()
        if stripped.startswith("cmd "):
            in_rpath = stripped.endswith("LC_RPATH")
        elif in_rpath and stripped.startswith("path "):
            m = re.match(r"^path\s+(.+?)\s+\(offset\s+\d+\)$", stripped)
            if m:
                rpaths.append(m.group(1).strip())
            in_rpath = False
    return rpaths

def parse_install_id(id_out: str) -> str | None:
    lines = [ln.strip() for ln in id_out.splitlines() if ln.strip()]
    if len(lines) >= 2 and "is not an object file" not in lines[0]:
        return lines[1].split(" (", 1)[0].strip()
    return None

def inside_bundle_file(candidate: Path) -> Path | None:
    try:
        resolved = candidate.resolve()
        resolved.relative_to(bundle_root)
        return resolved if resolved.is_file() else None
    except (OSError, ValueError):
        return None

def expand_rpaths(raw_rpaths: list[str], declaring_dir: Path) -> list[Path]:
    expanded: list[Path] = []
    for rp in raw_rpaths:
        if rp.startswith("@loader_path/"):
            base = declaring_dir / rp[len("@loader_path/"):]
        elif rp == "@loader_path":
            base = declaring_dir
        elif rp.startswith("@executable_path/"):
            base = exec_dir / rp[len("@executable_path/"):]
        elif rp == "@executable_path":
            base = exec_dir
        else:
            # Absolute or external rpath cannot safely resolve inside a portable bundle.
            continue
        try:
            resolved = base.resolve()
            resolved.relative_to(bundle_root)
            if resolved not in expanded:
                expanded.append(resolved)
        except (OSError, ValueError):
            continue
    return expanded

def resolve_relocatable(lib: str, loader_dir: Path, effective_rpaths: list[Path]) -> Path | None:
    if lib.startswith("@loader_path/"):
        return inside_bundle_file(loader_dir / lib[len("@loader_path/"):])
    if lib.startswith("@executable_path/"):
        return inside_bundle_file(exec_dir / lib[len("@executable_path/"):])
    if lib.startswith("@rpath/"):
        rel = lib[len("@rpath/"):]
        for base in effective_rpaths:
            hit = inside_bundle_file(base / rel)
            if hit is not None:
                return hit
        return None
    return None

system, relocatable, unresolved_relocatable, non_system = [], [], [], []
visited: set[Path] = {exec_path}
queue: deque[tuple[Path, list[Path]]] = deque([(exec_path, [])])

while queue:
    cur_path, inherited_rpaths = queue.popleft()
    rc, otool_out = run_otool("-L", str(cur_path))
    lines = otool_out.splitlines()
    is_root = cur_path == exec_path
    if rc != 0 or not lines or "is not an object file" in lines[0]:
        if is_root:
            print(json.dumps({
                "tool_available": True,
                "system": [],
                "relocatable": [],
                "unresolved_relocatable": [],
                "non_system": [],
                "parse_error": True,
            }))
            sys.exit(0)
        unresolved_relocatable.append(f"{cur_path.relative_to(bundle_root).as_posix()} (unreadable/non-Mach-O)")
        continue

    _, load_out = run_otool("-l", str(cur_path))
    # Expand each image's own LC_RPATH entries against that declaring image before inheriting.
    cur_expanded = expand_rpaths(parse_rpaths(load_out), cur_path.parent)
    effective_rpaths: list[Path] = list(cur_expanded)
    for rp in inherited_rpaths:
        if rp not in effective_rpaths:
            effective_rpaths.append(rp)
    install_id = None
    if not is_root:
        _, id_out = run_otool("-D", str(cur_path))
        install_id = parse_install_id(id_out)

    skipped_id = False
    for raw in lines[1:]:
        line = raw.strip()
        if not line:
            continue
        lib = line.split(" (", 1)[0].strip()
        if not lib:
            continue
        if install_id and not skipped_id and lib == install_id:
            skipped_id = True
            continue
        if lib.startswith(("/usr/lib/", "/System/Library/")):
            system.append(lib)
        elif lib.startswith(("@rpath/", "@loader_path/", "@executable_path/")):
            relocatable.append(lib)
            target = resolve_relocatable(lib, cur_path.parent, effective_rpaths)
            if target is None:
                unresolved_relocatable.append(lib)
            elif target not in visited:
                visited.add(target)
                queue.append((target, effective_rpaths))
        else:
            non_system.append(lib)

print(json.dumps({
    "tool_available": True,
    "system": sorted(set(system)),
    "relocatable": sorted(set(relocatable)),
    "unresolved_relocatable": sorted(set(unresolved_relocatable)),
    "non_system": sorted(set(non_system)),
}))
PY
}

write_whisper_helper_manifest() {
    local bin_path="$1" res_dir="$2" helper_mode="$3" version="$4" commit="$5" source_sha256="${6:-}"
    local archs=""
    if command -v lipo >/dev/null 2>&1; then
        archs="$(lipo -archs "$bin_path" 2>/dev/null || true)"
    fi
    local deps_json
    deps_json="$(collect_whisper_deps_json "$bin_path")"
    local has_license=0
    [[ -s "$res_dir/whisper-license.txt" ]] && has_license=1
    local has_fixture=0
    [[ -s "$res_dir/whisper-self-test.wav" ]] && has_fixture=1
    /usr/bin/python3 - "$bin_path" "$res_dir/whisper-helper-manifest.json" "$helper_mode" "$version" "$commit" "$archs" "$deps_json" "$has_license" "$has_fixture" "$source_sha256" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

bin_path, out_path, mode, version, commit, archs, deps_raw, has_lic, has_fix, src_sha = sys.argv[1:]
p = Path(bin_path)
h = hashlib.sha256()
with p.open("rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
manifest = {
    "schema_version": 1,
    "mode": mode,
    "binary_path": "Contents/MacOS/whisper-cli",
    "binary_sha256": h.hexdigest(),
    "binary_size_bytes": p.stat().st_size,
    "source_sha256": src_sha.strip().lower() or None,
    "architectures": sorted(archs.split()) if archs.strip() else [],
    "version": version.strip() or None,
    "source_commit": commit.strip() or None,
    "model_bundled": mode == "legacy-pair",
    "model_sha1": "465707469ff3a37a2b9b8d8f89f2f99de7299dac" if mode == "legacy-pair" else None,
    "license_file": "Contents/Resources/whisper-license.txt" if has_lic == "1" else None,
    "fixture_file": "Contents/Resources/whisper-self-test.wav" if has_fix == "1" else None,
    "dependencies": json.loads(deps_raw),
}
Path(out_path).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
}

verify_bundled_whisper_helper() {
    local w_bin="$1" res_dir="$2" w_license="$3" expected_mode="$4"
    if [[ -s "$w_license" ]]; then
        record_check "helper_whisper_license" "pass" "Bundled whisper-license.txt is present."
    else
        record_check "helper_whisper_license" "warn" \
            "Bundled whisper-cli helper is missing Contents/Resources/whisper-license.txt." \
            "Copy the whisper LICENSE file into Contents/Resources/whisper-license.txt."
    fi

    if [[ -s "$res_dir/whisper-self-test.wav" ]]; then
        record_check "helper_whisper_fixture" "pass" "Bundled whisper-self-test.wav fixture is present."
    else
        record_check "helper_whisper_fixture" "warn" \
            "Bundled whisper-cli helper is missing Contents/Resources/whisper-self-test.wav." \
            "Copy scripts/fixtures/whisper-self-test.wav into Contents/Resources/whisper-self-test.wav for offline self-test."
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

    # Dependency inventory check (otool -L) for clean-Mac portability.
    local deps_json
    deps_json="$(collect_whisper_deps_json "$w_bin")"
    local dep_status
    dep_status="$(/usr/bin/python3 - "$deps_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
if not d.get("tool_available"):
    print("WARN\totool unavailable; cannot audit whisper-cli dynamic library dependencies.")
elif d.get("parse_error"):
    print("INFO\twhisper-cli is not a Mach-O binary; skipping otool -L dependency audit.")
elif d.get("unresolved_relocatable"):
    print("UNRESOLVED\t" + ", ".join(d["unresolved_relocatable"][:6]))
elif d.get("non_system"):
    print("NON_SYS\t" + ", ".join(d["non_system"][:6]))
else:
    n_sys = len(d.get("system", []))
    n_rel = len(d.get("relocatable", []))
    print(f"PASS\twhisper-cli links only system/resolved bundle libraries ({n_sys} system, {n_rel} relocatable).")
PY
)"
    local ds_kind="${dep_status%%$'\t'*}"
    local ds_msg="${dep_status#*$'\t'}"
    case "$ds_kind" in
        PASS) record_check "helper_whisper_deps" "pass" "$ds_msg" ;;
        INFO) record_check "helper_whisper_deps" "warn" "$ds_msg" ;;
        WARN) record_check "helper_whisper_deps" "warn" "$ds_msg" ;;
        UNRESOLVED)
            record_check "helper_whisper_deps" "fail" \
                "whisper-cli has unresolved or out-of-bundle relative dylib dependencies: $ds_msg" \
                "Stage all referenced @loader_path/@executable_path/@rpath libraries inside Canopy.app or link statically."
            ;;
        NON_SYS)
            if [[ "$ALLOW_DEV_PATHS" -eq 1 ]]; then
                record_check "helper_whisper_deps" "warn" \
                    "whisper-cli links non-system absolute libraries (--allow-dev-paths): $ds_msg" \
                    "Rebuild whisper-cli statically or relocate dylibs into the bundle before clean-Mac shipping."
            else
                record_check "helper_whisper_deps" "fail" \
                    "whisper-cli links non-system absolute libraries that fail on clean Macs: $ds_msg" \
                    "Rebuild whisper-cli without Homebrew/user absolute dylib paths or bundle with @rpath/@loader_path."
            fi
            ;;
    esac

    # Keep the input pin (source_sha256) distinct from the signed binary digest (binary_sha256).
    local actual_sha256 manifest_path="$res_dir/whisper-helper-manifest.json" manifest_source_sha256=""
    actual_sha256="$(shasum -a 256 "$w_bin" | awk '{print tolower($1)}')"
    if [[ -f "$manifest_path" ]]; then
        manifest_source_sha256="$(/usr/bin/python3 - "$manifest_path" <<'PY'
import json, sys
from pathlib import Path
try:
    m = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    val = m.get("source_sha256")
    print(val.strip().lower() if isinstance(val, str) else "")
except Exception:
    print("")
PY
)"
    fi
    if [[ -n "$WHISPER_EXPECTED_SHA256" ]]; then
        local expected_lower pin_actual pin_label
        expected_lower="$(printf '%s' "$WHISPER_EXPECTED_SHA256" | tr '[:upper:]' '[:lower:]')"
        if [[ -n "$manifest_source_sha256" ]]; then
            pin_actual="$manifest_source_sha256"
            pin_label="source_sha256"
        else
            pin_actual="$actual_sha256"
            pin_label="binary"
        fi
        if [[ "$pin_actual" == "$expected_lower" ]]; then
            record_check "helper_whisper_pin" "pass" "whisper-cli $pin_label SHA-256 matches pinned CANOPY_WHISPER_SHA256."
        else
            record_check "helper_whisper_pin" "fail" \
                "whisper-cli $pin_label SHA-256 mismatch (expected $expected_lower, got $pin_actual)." \
                "Rebuild or re-stage the pinned whisper-cli binary."
        fi
    fi

    # Optional whisper-helper-manifest.json verification.
    if [[ -f "$manifest_path" ]]; then
        local m_res
        m_res="$(/usr/bin/python3 - "$manifest_path" "$w_bin" "$expected_mode" "$actual_sha256" "$ALLOW_DEV_PATHS" <<'PY'
import json, sys
from pathlib import Path

mp, bp, exp_mode, actual_sha, allow_dev = sys.argv[1:]
try:
    m = json.loads(Path(mp).read_text(encoding="utf-8"))
except Exception as exc:
    print(f"FAIL\tInvalid whisper-helper-manifest.json: {exc}")
    sys.exit(0)
if m.get("schema_version") != 1:
    print(f"FAIL\tUnsupported whisper-helper-manifest schema_version: {m.get('schema_version')}")
    sys.exit(0)
if m.get("mode") != exp_mode:
    print(f"FAIL\twhisper-helper-manifest mode '{m.get('mode')}' does not match bundle layout '{exp_mode}'.")
    sys.exit(0)
if m.get("binary_sha256") != actual_sha:
    print("FAIL\twhisper-cli SHA-256 does not match whisper-helper-manifest.json.")
    sys.exit(0)
actual_size = Path(bp).stat().st_size
if m.get("binary_size_bytes") != actual_size:
    print("FAIL\twhisper-cli byte size does not match whisper-helper-manifest.json.")
    sys.exit(0)
unresolved_rel = (m.get("dependencies") or {}).get("unresolved_relocatable") or []
if unresolved_rel:
    print("FAIL\twhisper-helper-manifest records unresolved relative dependencies: " + ", ".join(unresolved_rel[:4]))
    sys.exit(0)
non_sys = (m.get("dependencies") or {}).get("non_system") or []
if non_sys and allow_dev != "1":
    print("FAIL\twhisper-helper-manifest records non-system dependencies: " + ", ".join(non_sys[:4]))
    sys.exit(0)
print(f"PASS\tVerified whisper-helper-manifest.json (schema v1, mode={exp_mode}).")
PY
)"
        local m_kind="${m_res%%$'\t'*}"
        local m_msg="${m_res#*$'\t'}"
        if [[ "$m_kind" == "PASS" ]]; then
            record_check "helper_whisper_manifest" "pass" "$m_msg"
        else
            record_check "helper_whisper_manifest" "fail" "$m_msg" \
                "Re-stage whisper-cli cleanly so whisper-helper-manifest.json matches the signed binary."
        fi
    else
        record_check "helper_whisper_manifest" "warn" \
            "No whisper-helper-manifest.json present (legacy or pre-V04 helper bundle)." \
            "Re-stage with scripts/bundle.sh to record helper build pin and dependency inventory."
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

    if [[ "$label" == "Canopy" && "$SIGN_CLASS" == "developer-id" ]]; then
        local ent_plist=""
        ent_plist="$(codesign -d --entitlements - --xml "$bundle" 2>/dev/null || true)"
        if [[ -n "$ent_plist" ]] && [[ "$(printf '%s' "$ent_plist" | /usr/bin/plutil -extract "com\\.apple\\.security\\.device\\.audio-input" raw -o - - 2>/dev/null || true)" == "true" ]]; then
            record_check "notary_entitlements_${label}" "pass" \
                "Hardened runtime audio-input entitlement is present on $label."
        else
            record_check "notary_entitlements_${label}" "fail" \
                "Missing com.apple.security.device.audio-input entitlement on Developer ID signed $label." \
                "Sign $label with --entitlements Resources/Canopy.entitlements."
        fi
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

check_bundle_architecture() {
    local bundle="$1" label="$2"
    local arch_json
    arch_json="$(/usr/bin/python3 - "$bundle" "$HOST_ARCH" <<'PY'
import json, struct, sys
from pathlib import Path

bundle = Path(sys.argv[1])
host_arch = sys.argv[2]

def mach_o_archs(path: Path) -> list[str]:
    if not path.is_file() or path.is_symlink():
        return []
    try:
        raw = path.read_bytes()[:4096]
    except OSError:
        return []
    if len(raw) < 8:
        return []
    magic_be, = struct.unpack(">I", raw[:4])
    magic_le, = struct.unpack("<I", raw[:4])
    cputypes = []
    if magic_be in (0xCAFEBABE, 0xCAFEBABF):
        nfat, = struct.unpack(">I", raw[4:8])
        stride = 20 if magic_be == 0xCAFEBABE else 32
        for i in range(min(nfat, 16)):
            off = 8 + i * stride
            if off + 4 <= len(raw):
                ct, = struct.unpack(">i", raw[off:off+4])
                cputypes.append(ct)
    elif magic_le in (0xFEEDFACE, 0xFEEDFACF):
        ct, = struct.unpack("<i", raw[4:8])
        cputypes.append(ct)
    elif magic_be in (0xFEEDFACE, 0xFEEDFACF):
        ct, = struct.unpack(">i", raw[4:8])
        cputypes.append(ct)
    mapping = {0x0100000C: "arm64", 0x01000007: "x86_64"}
    return [mapping.get(c, hex(c)) for c in cputypes]

targets = [
    ("main", bundle / "Contents" / "MacOS" / bundle.stem),
    ("whisper_cli", bundle / "Contents" / "MacOS" / "whisper-cli"),
    ("python", bundle / "Contents" / "Resources" / "python" / "bin" / "python3"),
]
mismatches = []
checked = []
for tag, p in targets:
    archs = mach_o_archs(p)
    if archs:
        checked.append(f"{tag}={','.join(archs)}")
        if host_arch not in archs:
            mismatches.append(f"{p.name} ({', '.join(archs)})")

print(json.dumps({"host": host_arch, "checked": checked, "mismatches": mismatches}))
PY
)"
    local mismatch_msg checked_msg
    mismatch_msg="$(/usr/bin/python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["mismatches"]))' "$arch_json")"
    checked_msg="$(/usr/bin/python3 -c 'import json,sys; print(", ".join(json.loads(sys.argv[1])["checked"]))' "$arch_json")"
    if [[ -n "$mismatch_msg" ]]; then
        record_check "bundle_arch_${label}" "fail" \
            "Wrong processor type for ${label}: $mismatch_msg does not match host processor ($HOST_ARCH)." \
            "Install or build a Canopy package matching $HOST_ARCH (Apple silicon arm64 vs Intel x86_64)."
    elif [[ -n "$checked_msg" ]]; then
        record_check "bundle_arch_${label}" "pass" \
            "Processor architecture matches $HOST_ARCH ($checked_msg)."
    fi
}

check_no_fixtures_and_mocks() {
    local bundle="$1"
    local scan_json
    scan_json="$(/usr/bin/python3 - "$bundle" <<'PY'
import ast, json, os, re, sys
from pathlib import Path

bundle = Path(sys.argv[1])
contents = bundle / "Contents"
macos_dir = contents / "MacOS"
res_dir = contents / "Resources"

fixture_hits = []
mock_hits = []

has_whisper_cli = (macos_dir / "whisper-cli").is_file()
allowed_execs = {"Canopy", "whisper-cli"}
if macos_dir.is_dir():
    for entry in sorted(macos_dir.iterdir()):
        if entry.name not in allowed_execs:
            fixture_hits.append(f"unexpected executable in Contents/MacOS: {entry.name}")

smoke_name = "Canopy" + "Smoke"
live_smoke_name = "CanopyLive" + "Smoke"
for root_entry in sorted(bundle.rglob("*")):
    name = root_entry.name
    if root_entry == bundle:
        continue
    if name.endswith(".xctest") or name in ("FieldNotes.app", f"{live_smoke_name}.app", f"{smoke_name}.app"):
        fixture_hits.append(f"embedded test bundle: {root_entry.relative_to(bundle).as_posix()}")

forbidden_dirs = {"tests", "fixtures", "benchmarks", "testdata", "__tests__", "test_fixtures"}
if res_dir.is_dir():
    for dirpath, dirnames, filenames in os.walk(res_dir):
        dp = Path(dirpath)
        for dname in dirnames:
            if dname in forbidden_dirs:
                fixture_hits.append(f"forbidden fixture dir: {(dp / dname).relative_to(bundle).as_posix()}")
        for fname in filenames:
            p = dp / fname
            rel = p.relative_to(bundle).as_posix()
            if (
                fname == "benchmark_suite.py"
                or fname.startswith(("test_", "fixture", "sample_", "sample-", smoke_name, live_smoke_name))
                or fname.endswith("_test.py")
                or fname in ("sample.json", "sample.txt", "sample.csv", "sample.md", "demo.py")
                or (fname.endswith(".wav") and not (fname == "whisper-self-test.wav" and has_whisper_cli))
            ):
                fixture_hits.append(f"forbidden sample/fixture file: {rel}")

# Scan Canopy binary printable strings passively (never executes the binary).
main_bin = macos_dir / "Canopy"
binary_mock_markers = [
    "fake:demo",
    "sample note",
    "Dry run",
    "Preview \u00b7 Dry run",
    "Offline simulation",
    "Built-in offline simulation",
    "Check simulation mode",
    "Demo on this Mac",
    "Preview locally",
]
if main_bin.is_file():
    try:
        raw_bin = main_bin.read_bytes()
        text_bin = raw_bin.decode("utf-8", errors="ignore")
        for marker in binary_mock_markers:
            if marker in text_bin:
                mock_hits.append(f"Canopy binary contains mock/demo string: {marker!r}")
    except OSError:
        pass

# Scan staged brain Python files for fake:demo defaults and simulation/sample UI markers.
def has_non_guard_fake_demo(source_text):
    try:
        tree = ast.parse(source_text)
    except SyntaxError:
        return "fake:demo" in source_text.lower()
    ignored = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            if (
                node.body
                and isinstance(node.body[0], ast.Expr)
                and isinstance(node.body[0].value, ast.Constant)
                and isinstance(node.body[0].value.value, str)
            ):
                ignored.add(node.body[0].value)
        elif isinstance(node, ast.Compare) and all(
            isinstance(op, (ast.Eq, ast.NotEq, ast.In, ast.NotIn)) for op in node.ops
        ):
            for operand in [node.left, *node.comparators]:
                if isinstance(operand, ast.Constant):
                    ignored.add(operand)
                elif isinstance(operand, (ast.Tuple, ast.List, ast.Set)):
                    for elt in operand.elts:
                        if isinstance(elt, ast.Constant):
                            ignored.add(elt)
    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Constant)
            and isinstance(node.value, str)
            and node not in ignored
            and "fake:demo" in node.value.lower()
        ):
            return True
    return False


brain_dir = res_dir / "brain"
brain_patterns = [
    ("simulation_mcp", re.compile(r'Check simulation mode|Check simulation spend|"simulation"\s*:\s*True')),
    ("dry_run_ui", re.compile(r'"Dry run"')),
    ("sample_note_ui", re.compile(r'sample note', re.IGNORECASE)),
]
if brain_dir.is_dir():
    for py in sorted(brain_dir.rglob("*.py")):
        try:
            txt = py.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        rel = py.relative_to(bundle).as_posix()
        if has_non_guard_fake_demo(txt):
            mock_hits.append(f"{rel} matches fake:demo")
        for label, pat in brain_patterns:
            if pat.search(txt):
                mock_hits.append(f"{rel} matches {label}")

print(json.dumps({
    "fixture_hits": fixture_hits[:10],
    "mock_hits": mock_hits[:10],
}))
PY
)"
    local f_msg m_msg
    f_msg="$(/usr/bin/python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["fixture_hits"]))' "$scan_json")"
    m_msg="$(/usr/bin/python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["mock_hits"]))' "$scan_json")"

    if [[ -n "$f_msg" ]]; then
        record_check "bundle_no_fixtures" "fail" \
            "Built app contains test fixtures, sample data, or developer test binaries: $f_msg" \
            "Strip all test fixtures, sample data, and smoke executables from Canopy.app."
    else
        record_check "bundle_no_fixtures" "pass" \
            "No test fixtures, sample data, or developer test binaries found in Canopy.app."
    fi

    if [[ -n "$m_msg" ]]; then
        local m_status="warn"
        if [[ "$CHECK_NO_MOCKS" -eq 1 ]]; then
            m_status="fail"
        fi
        record_check "bundle_no_mocks" "$m_status" \
            "Built app still contains demo planner or mock/simulation strings: $m_msg" \
            "Remove fake:demo defaults and mock/simulation UI strings before release (pass --check-no-mocks to enforce)."
    else
        record_check "bundle_no_mocks" "pass" \
            "No fake:demo default or mock/simulation strings found in Canopy.app."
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
    local args=(--dest "$res_dir" --verify-manifest --target-arch "$HOST_ARCH" --json)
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

sign_nested_bundle_libraries() {
    local bundle="$1"
    local subdir
    for subdir in "$bundle/Contents/Resources/whisper-libs" "$bundle/Contents/Frameworks"; do
        [[ -d "$subdir" ]] || continue
        local lib_path
        while IFS= read -r -d '' lib_path; do
            if file "$lib_path" 2>/dev/null | grep -q "Mach-O"; then
                sign_path "$lib_path"
            fi
        done < <(find "$subdir" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)
    done
}

emit_report() {
    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        /usr/bin/python3 - "$REPORT_FILE" "$MODE" "$REPO_ROOT" "$BUNDLE_DIR" "$SIGN_CLASS" "$SIGN_DETAIL" "$WHISPER_MODE" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$CANOPY_CLASS" "$FIELDNOTES_CLASS" <<'PY'
import json, sys

report_file, mode, repo_root, bundle_dir, sign_class, sign_detail, whisper_mode, p, w, f, canopy_class, fieldnotes_class = sys.argv[1:]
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
    "signing_classes": {"Canopy": canopy_class, **({"FieldNotes": fieldnotes_class} if fieldnotes_class else {})},
    "signing_identity": sign_detail,
    "whisper_mode": whisper_mode,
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

stage_update_installer() {
    local contents="$1/Contents" installer_sha
    cp "$REPO_ROOT/install.sh" "$contents/Resources/install.sh"
    installer_sha="$(shasum -a 256 "$contents/Resources/install.sh" | awk '{print $1}')"
    plutil -insert CanopyInstallerSHA256 -string "$installer_sha" "$contents/Info.plist"
}

sign_path() {
    local target="$1"
    if [[ -n "${LOCAL_KEYCHAIN:-}" ]]; then
        codesign --force --keychain "$LOCAL_KEYCHAIN" --sign "$SIGN_IDENTITY" "$target"
    elif [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
        if [[ "$(basename "$target")" == "Canopy.app" ]]; then
            local ent_file="$REPO_ROOT/Resources/Canopy.entitlements"
            [[ -f "$ent_file" ]] || { echo "Missing entitlements file: $ent_file" >&2; exit 1; }
            codesign --force --options runtime --timestamp --entitlements "$ent_file" --sign "$SIGN_IDENTITY" "$target"
        else
            codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$target"
        fi
    else
        codesign --force --sign "$SIGN_IDENTITY" "$target"
    fi
}

run_verification() {
    validate_source_layout
    local canopy_id="" fieldnotes_id=""
    if [[ "$MODE" == "verify-only" || ( "$MODE" == "dry-run" && ( -d "$BUNDLE_DIR/Canopy.app" || -d "$BUNDLE_DIR/FieldNotes.app" ) ) ]]; then
        SIGN_CLASS=unknown
        SIGN_DETAIL=""
        validate_bundle_info_and_helpers Canopy || true
        CANOPY_CLASS="$SIGN_CLASS"
        if [[ "$OPTIONAL_FIELDNOTES" == 0 || -e "$BUNDLE_DIR/FieldNotes.app" || -L "$BUNDLE_DIR/FieldNotes.app" ]]; then
            SIGN_CLASS=unknown
            SIGN_DETAIL=""
            validate_bundle_info_and_helpers FieldNotes || true
            FIELDNOTES_CLASS="$SIGN_CLASS"
        fi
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
        if [[ "$WHISPER_HELPER_ONLY" -eq 1 && -z "$WHISPER_HELPER_DIR" && -z "${CANOPY_WHISPER_DIR:-}" ]]; then
            record_check "helper_whisper_source" "fail" \
                "Helper-only staging requested (--whisper-helper-only / CANOPY_WHISPER_HELPER_ONLY=1) but neither CANOPY_WHISPER_HELPER_DIR nor CANOPY_WHISPER_DIR is set." \
                "Pass --whisper-helper-dir <path> or set CANOPY_WHISPER_HELPER_DIR."
        fi
        record_check "usage_desc_accessibility_tcc" "warn" \
            "Accessibility (AX) has no Info.plist usage description key on macOS; runtime AXIsProcessTrusted() requires a user grant in System Settings > Privacy & Security > Accessibility." \
            "Pair Accessibility consent with a stable Developer ID signature so grants survive rebuilds/upgrades."
        check_build_disk_space "$BUNDLE_DIR" || true
    fi
}

check_build_disk_space() {
    local target_dir="$1"
    local probe_dir="$target_dir"
    while [[ ! -d "$probe_dir" && "$probe_dir" != "/" ]]; do
        probe_dir="$(dirname "$probe_dir")"
    done
    local avail_mb=""
    if [[ -n "${CANOPY_AVAILABLE_DISK_MB:-}" ]]; then
        avail_mb="$CANOPY_AVAILABLE_DISK_MB"
    else
        avail_mb="$(df -Pm "$probe_dir" 2>/dev/null | awk 'NR==2 {print $4}')"
    fi
    if [[ "$avail_mb" =~ ^[0-9]+$ ]] && [[ "$avail_mb" -lt "$MIN_FREE_MB" ]]; then
        record_check "build_disk_space" "fail" \
            "Not enough free disk space to build Canopy.app (${avail_mb} MB free, need at least ${MIN_FREE_MB} MB)." \
            "Free disk space on this Mac and retry the build."
        return 1
    fi
    record_check "build_disk_space" "pass" \
        "Sufficient free disk space (${avail_mb:-unknown} MB free, minimum ${MIN_FREE_MB} MB)."
}

if [[ "$MODE" == "verify-only" || "$MODE" == "dry-run" ]]; then
    run_verification
    emit_report
    [[ "$FAIL_COUNT" -eq 0 ]] || exit 1
    exit 0
fi

cd "$REPO_ROOT"
check_build_disk_space "$BUNDLE_DIR" || { emit_report; exit 1; }
classify_signing_identity "$SIGN_IDENTITY" "configured"
# Releases leave Claude Code's sign-in and handoff out. Set this only for a personal build.
build_flags=()
if [[ "${CANOPY_ENABLE_CLAUDE_CODE:-}" == 1 ]]; then build_flags=(-Xswiftc -DCANOPY_ENABLE_CLAUDE_CODE); fi
swift build -c release ${build_flags[@]+"${build_flags[@]}"}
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
<key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
<key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
    if [[ "$name" == Canopy ]]; then
        mkdir -p "$bundle/Contents/Resources"
        stage_update_installer "$bundle"
        # cp follows destination links, including dangling links, on incremental builds.
        notices="$bundle/Contents/Resources/ThirdPartyNotices.txt"
        if [[ -L "$notices" ]]; then
            unlink "$notices"
        fi
        cp Resources/hindi.gbnf Resources/ThirdPartyNotices.txt "$bundle/Contents/Resources/"
        # Incremental builds may still contain the standalone onboarding credit.
        for prior in "$bundle/Contents/Resources/"*-LICENSE.txt; do
            if [[ -f "$prior" && ! -L "$prior" ]] && grep -q "^Canopy onboarding adapts Freefall's setup flow," "$prior"; then
                rm -f "$prior"
            fi
        done
        make_dock_icon Resources/CanopyIcon.png "$bundle/Contents/Resources/Canopy.icns"
        plist="$bundle/Contents/Info.plist"
        plutil -insert CFBundleIconFile -string Canopy.icns "$plist"
        plutil -insert NSScreenCaptureUsageDescription -string "Capture a selected poster region or share a checked app window with your configured planner during Live mode." "$plist"
        plutil -insert NSCameraUsageDescription -string "Play rock paper scissors using hand poses on this Mac." "$plist"
        plutil -insert NSMicrophoneUsageDescription -string "Record a voice command or listen for commands while Live mode is on." "$plist"
        plutil -insert NSSpeechRecognitionUsageDescription -string "Transcribe recorded commands using Apple Speech." "$plist"
        if [[ "$STAGE_BRAIN" -eq 1 ]]; then
            stage_args=(
                --repo-root "$REPO_ROOT"
                --dest "$bundle/Contents/Resources"
                --bundle-id "${BUNDLE_ID_PREFIX}.Canopy"
                --bundle-version "$APP_VERSION"
                --signing-class "$SIGN_CLASS"
                --target-arch "$HOST_ARCH"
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
            refresh_args=(--dest "$bundle/Contents/Resources" --refresh-checksums --target-arch "$HOST_ARCH")
            if [[ "$ALLOW_DEV_PATHS" -eq 1 ]]; then
                refresh_args+=(--allow-dev-paths)
            fi
            "$SCRIPT_DIR/bundle-stage-runtime.sh" "${refresh_args[@]}"
        fi
        if [[ -n "$WHISPER_HELPER_DIR" && -n "${CANOPY_WHISPER_DIR:-}" && "$WHISPER_HELPER_DIR" != "${CANOPY_WHISPER_DIR}" ]]; then
            echo "Conflicting whisper directories: CANOPY_WHISPER_HELPER_DIR and CANOPY_WHISPER_DIR are both set to different paths." >&2
            exit 2
        fi
        effective_whisper_dir="${WHISPER_HELPER_DIR:-${CANOPY_WHISPER_DIR:-}}"
        if [[ -n "$effective_whisper_dir" ]]; then
            whisper_src_bin="$effective_whisper_dir/build/bin/whisper-cli"
            if [[ ! -f "$whisper_src_bin" && -f "$effective_whisper_dir/whisper-cli" ]]; then
                whisper_src_bin="$effective_whisper_dir/whisper-cli"
            fi
            [[ -x "$whisper_src_bin" ]] || { echo "Missing executable whisper-cli in $effective_whisper_dir" >&2; exit 1; }
            actual_src_sha="$(shasum -a 256 "$whisper_src_bin" | awk '{print tolower($1)}')"
            if [[ -n "$WHISPER_EXPECTED_SHA256" ]]; then
                expected_src_sha="$(printf '%s' "$WHISPER_EXPECTED_SHA256" | tr '[:upper:]' '[:lower:]')"
                [[ "$actual_src_sha" == "$expected_src_sha" ]] || {
                    echo "whisper-cli SHA-256 mismatch (expected $expected_src_sha, got $actual_src_sha)" >&2
                    exit 1
                }
            fi
            mkdir -p "$bundle/Contents/Resources"
            if [[ -f "$REPO_ROOT/scripts/fixtures/whisper-self-test.wav" ]]; then
                cp "$REPO_ROOT/scripts/fixtures/whisper-self-test.wav" "$bundle/Contents/Resources/whisper-self-test.wav"
            fi
            if [[ "$WHISPER_HELPER_ONLY" -eq 1 ]]; then
                [[ -s "$effective_whisper_dir/LICENSE" ]] || { echo "Missing LICENSE in $effective_whisper_dir for helper-only bundle." >&2; exit 1; }
                [[ ! -e "$bundle/Contents/Resources/ggml-base.bin" ]] || {
                    echo "Refusing helper-only bundle: unexpected ggml-base.bin already present in $bundle/Contents/Resources." >&2
                    exit 1
                }
                cp "$effective_whisper_dir/LICENSE" "$bundle/Contents/Resources/whisper-license.txt"
                cp "$whisper_src_bin" "$bundle/Contents/MacOS/whisper-cli"
                chmod +x "$bundle/Contents/MacOS/whisper-cli"
                sign_path "$bundle/Contents/MacOS/whisper-cli"
                write_whisper_helper_manifest "$bundle/Contents/MacOS/whisper-cli" "$bundle/Contents/Resources" "helper-only" "$WHISPER_VERSION" "$WHISPER_COMMIT" "$actual_src_sha"
            else
                model="$effective_whisper_dir/ggml-base.bin"
                [[ "$(shasum "$model" | cut -d' ' -f1)" == 465707469ff3a37a2b9b8d8f89f2f99de7299dac ]] || exit 1
                cp "$model" "$bundle/Contents/Resources/"
                cp "$effective_whisper_dir/LICENSE" "$bundle/Contents/Resources/whisper-license.txt"
                cp "$whisper_src_bin" "$bundle/Contents/MacOS/whisper-cli"
                chmod +x "$bundle/Contents/MacOS/whisper-cli"
                sign_path "$bundle/Contents/MacOS/whisper-cli"
                write_whisper_helper_manifest "$bundle/Contents/MacOS/whisper-cli" "$bundle/Contents/Resources" "legacy-pair" "$WHISPER_VERSION" "$WHISPER_COMMIT" "$actual_src_sha"
            fi
        fi
    fi
    sign_nested_bundle_libraries "$bundle"
    sign_path "$bundle"
    codesign --verify --strict "$bundle"
done

MODE="verify-only"
run_verification
emit_report
[[ "$FAIL_COUNT" -eq 0 ]] || exit 1
