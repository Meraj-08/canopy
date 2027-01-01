#!/bin/bash
set -euo pipefail

# Repeatable local macOS DMG packager & verifier for Canopy.
#
# Never installs to /Applications, never touches Keychain or
# trust settings, never calls the network, never signs or mutates the input app
# bundle, and never mounts under /Volumes (always uses a private mktemp -d).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

REPO_ROOT="$DEFAULT_REPO_ROOT"
BUNDLE_DIR=""
OUTPUT_DMG=""
DMG_MODE="build"         # build | verify-only | dry-run
SIGN_MODE="release"      # release | ad-hoc
PRE_NOTARY=0
ALLOW_DEV_PATHS=0
REQUIRE_WHISPER=0
USER_APPLICATIONS=0
SKY=0
JSON_OUTPUT=0
VOLUME_NAME="Canopy"
BUNDLE_ID_PREFIX="${CANOPY_BUNDLE_ID_PREFIX:-dev.canopy}"

BUNDLE_SCRIPT="${CANOPY_DMG_BUNDLE_SCRIPT:-$SCRIPT_DIR/bundle.sh}"
HDIUTIL_BIN="${CANOPY_DMG_HDIUTIL:-/usr/bin/hdiutil}"

usage() {
    cat <<'USAGE'
Usage: scripts/dmg.sh [options]

Packages and verifies a self-contained macOS installer disk image (.dmg) with
an /Applications shortcut by default, reusing scripts/bundle.sh for bundle, manifest,
Python runtime, whisper helper/fixture/manifest, and signing verification.

Options:
  --bundle-dir <path>   Directory containing Canopy.app (required for build/dry-run).
  --output <path>       Output .dmg path (build/dry-run) or input .dmg path (verify-only).
  --repo-root <path>    Repository root passed to bundle.sh (default: parent of scripts/).
  --mode <mode>         Signing expectation: "release" (default) or "ad-hoc" (explicit opt-in).
  --pre-notary          In release mode, allow missing stapled ticket / Gatekeeper pass
                        (still requires Developer ID, hardened runtime, and timestamp).
  --allow-dev-paths     Pass --allow-dev-paths to bundle.sh (local ad-hoc diagnostics only;
                        rejected in release mode).
  --require-whisper    Require a bundled whisper-cli and its supporting artifacts.
  --sky                 Use the Sky layout with --mode ad-hoc and /Applications.
                        Stage Canopy.app alone, without FieldNotes.app.
                        Incompatible with --user-applications.
  --user-applications  Ad-hoc only. Guide installation to ~/Applications and omit the system shortcut.
  --verify-only         Non-destructively verify an existing .dmg and its .sha256 sidecar.
  --dry-run             Validate inputs, signing mode, and planned output without creating a DMG.
  --volume-name <name>  DMG volume name (default: Canopy).
  --json                Emit structured JSON report.
  -h, --help            Show this help message.

Sky requirements:
  - Sky builds use Swift and automate Finder to open and close a window on a
    private writable image. macOS may ask for permission to control Finder.
  - Sky builds and --sky --verify-only require Python 3 with ds_store==1.3.4
    and mac_alias==2.2.4. Verification reads the saved layout on a read-only mount.
  - Dry runs skip layout creation and verification. Neither --dry-run nor
    --verify-only automates Finder.

Safety guarantees:
  - Refuses ad-hoc or unsigned bundles in release mode.
  - Refuses deceptive filenames (e.g. "release", "signed", "notarized") in ad-hoc mode.
  - Requires self-contained Contents/Resources/python/bin/python3, runtime-manifest.json,
    SHA256SUMS, and (when whisper-cli is present) whisper-helper-manifest.json,
    whisper-license.txt, and whisper-self-test.wav.
  - Never installs, modifies trust/Keychain, signs, or hits the network.

Environment overrides (offline test hooks only):
  CANOPY_DMG_BUNDLE_SCRIPT        Absolute executable path replacing scripts/bundle.sh.
  CANOPY_DMG_HDIUTIL              Absolute executable path replacing /usr/bin/hdiutil.
  CANOPY_DMG_HDIUTIL_RETRY_SLEEP  Non-negative integer seconds between transient verify retries.
  CANOPY_BUNDLE_ID_PREFIX         Bundle identifier prefix passed to bundle.sh (default: dev.canopy).
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bundle-dir)
            [[ $# -ge 2 ]] || { echo "Missing value for --bundle-dir" >&2; exit 2; }
            BUNDLE_DIR="$2"; shift 2 ;;
        --output)
            [[ $# -ge 2 ]] || { echo "Missing value for --output" >&2; exit 2; }
            OUTPUT_DMG="$2"; shift 2 ;;
        --repo-root)
            [[ $# -ge 2 ]] || { echo "Missing value for --repo-root" >&2; exit 2; }
            REPO_ROOT="$2"; shift 2 ;;
        --mode)
            [[ $# -ge 2 ]] || { echo "Missing value for --mode" >&2; exit 2; }
            SIGN_MODE="$2"; shift 2 ;;
        --pre-notary)
            PRE_NOTARY=1; shift ;;
        --allow-dev-paths)
            ALLOW_DEV_PATHS=1; shift ;;
        --require-whisper)
            REQUIRE_WHISPER=1; shift ;;
        --sky) SKY=1; shift ;;
        --user-applications)
            USER_APPLICATIONS=1; shift ;;
        --verify-only)
            DMG_MODE="verify-only"; shift ;;
        --dry-run)
            DMG_MODE="dry-run"; shift ;;
        --volume-name)
            [[ $# -ge 2 ]] || { echo "Missing value for --volume-name" >&2; exit 2; }
            VOLUME_NAME="$2"; shift 2 ;;
        --json)
            JSON_OUTPUT=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2 ;;
    esac
done

case "$SIGN_MODE" in
    release|ad-hoc) ;;
    *) echo "Invalid --mode '$SIGN_MODE' (expected 'release' or 'ad-hoc')." >&2; exit 2 ;;
esac

if [[ "$SIGN_MODE" == "release" && "$ALLOW_DEV_PATHS" -eq 1 ]]; then
    echo "Refusing --allow-dev-paths in release mode." >&2
    exit 2
fi

if [[ "$SKY" == 1 && ( "$SIGN_MODE" != ad-hoc || "$USER_APPLICATIONS" == 1 ) ]]; then
    echo "--sky requires --mode ad-hoc and the system Applications shortcut." >&2
    exit 2
fi
if [[ "$SIGN_MODE" == "release" && "$USER_APPLICATIONS" -eq 1 ]]; then
    echo "Refusing --user-applications in release mode." >&2
    exit 2
fi

if [[ "$SIGN_MODE" == "ad-hoc" && "$PRE_NOTARY" -eq 1 ]]; then
    echo "Refusing --pre-notary in ad-hoc mode." >&2
    exit 2
fi

validate_tool_path() {
    local label="$1" p="$2"
    if [[ -z "$p" ]]; then
        echo "Invalid empty override for $label." >&2
        exit 2
    fi
    if [[ "$p" != /* || ! -x "$p" || -d "$p" ]]; then
        echo "Override for $label must be an absolute path to an executable file: $p" >&2
        exit 2
    fi
}

validate_tool_path "CANOPY_DMG_BUNDLE_SCRIPT" "$BUNDLE_SCRIPT"
validate_tool_path "CANOPY_DMG_HDIUTIL" "$HDIUTIL_BIN"

if [[ -n "${CANOPY_DMG_HDIUTIL_RETRY_SLEEP:-}" && ! "${CANOPY_DMG_HDIUTIL_RETRY_SLEEP}" =~ ^[0-9]+$ ]]; then
    echo "Invalid CANOPY_DMG_HDIUTIL_RETRY_SLEEP (expected non-negative integer): $CANOPY_DMG_HDIUTIL_RETRY_SLEEP" >&2
    exit 2
fi

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
[[ -n "$TMP_BASE" ]] || TMP_BASE="/tmp"
REPORT_FILE="$(mktemp "$TMP_BASE/canopy-dmg-report.XXXXXX")"
TMP_WORK="$(mktemp -d "$TMP_BASE/canopy-dmg-work.XXXXXX")"
ATTACHED_MNT=""
PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
DMG_SHA256=""
APP_VERSION=""
SIGNING_CLASS=""
WHISPER_MODE=""

detach_image() {
    "$HDIUTIL_BIN" detach "$ATTACHED_MNT" -quiet >/dev/null 2>&1 ||
        "$HDIUTIL_BIN" detach "$ATTACHED_MNT" -force -quiet >/dev/null 2>&1 || return 1
    ATTACHED_MNT=""
}

cleanup() {
    if [[ -n "$ATTACHED_MNT" ]] && ! detach_image; then
        echo "Unable to detach $ATTACHED_MNT. Retaining temporary directory." >&2
        rm -f "$REPORT_FILE"
        return 1
    fi
    rm -f "$REPORT_FILE"
    rm -rf "$TMP_WORK"
}
trap cleanup EXIT

summarize_hdiutil_output() {
    local raw="$1"
    printf '%s' "$raw" | /usr/bin/python3 -c '
import re, sys

MAX_LEN = 300
raw = sys.stdin.buffer.read().decode("utf-8", errors="replace").replace("\x00", "").replace("\r", "\n")
all_lines = []
lines = []
for line in raw.split("\n"):
    line = line.replace("\t", " ").strip()
    if not line:
        continue
    all_lines.append(line)
    if re.fullmatch(r"\.+", line) or line.startswith("Checksumming ") or re.match(r"^hdiutil:\s*WARNING:", line, re.IGNORECASE):
        continue
    lines.append(line)

if not lines:
    out = all_lines[-1] if all_lines else ""
    if len(out) > MAX_LEN:
        out = out[: MAX_LEN - 3] + "..."
else:
    candidates = lines[-3:]
    joined = "; ".join(candidates)
    if len(joined) <= MAX_LEN:
        out = joined
    else:
        fail_indices = [
            i for i, line in enumerate(lines)
            if re.match(r"^hdiutil:\s*\S+\s+failed\b", line, re.IGNORECASE)
        ]
        idx = fail_indices[-1] if fail_indices else len(lines) - 1
        primary = lines[idx]
        if len(primary) > MAX_LEN:
            out = primary[: MAX_LEN - 3] + "..."
        else:
            kept = [primary]
            total = len(primary)
            for after in lines[idx + 1 : idx + 3]:
                if total + 2 + len(after) <= MAX_LEN:
                    kept.append(after)
                    total += 2 + len(after)
                else:
                    break
            preceding = lines[max(0, idx - 2) : idx]
            for prev in reversed(preceding):
                if total + 2 + len(prev) <= MAX_LEN:
                    kept.insert(0, prev)
                    total += 2 + len(prev)
                else:
                    break
            out = "; ".join(kept)

sys.stdout.buffer.write(out.encode("utf-8"))
'
}

is_transient_hdiutil_verify_error() {
    local raw="$1"
    [[ -n "$raw" ]] || return 1
    printf '%s' "$raw" | /usr/bin/python3 -c '
import re, sys

raw = sys.stdin.buffer.read().decode("utf-8", errors="replace").replace("\x00", "").replace("\r", "\n")
diag_lines = []
for line in raw.split("\n"):
    line = line.replace("\t", " ").strip()
    if not line:
        continue
    if re.fullmatch(r"\.+", line) or line.startswith("Checksumming ") or re.match(r"^(?:hdiutil:\s*)?WARNING:", line, re.IGNORECASE):
        continue
    diag_lines.append(line)

if not diag_lines:
    sys.exit(1)

failure_lines = [
    line for line in diag_lines
    if re.match(r"^hdiutil:\s*verify(?:\s+failed\b|:.*\bfailed\b)", line, re.IGNORECASE)
]
target = failure_lines[-1] if failure_lines else diag_lines[-1]

transient_re = re.compile(
    r"(?:"
    r"resource\s+busy"
    r"|resource\s+temporarily\s+unavailable"
    r"|temporarily\s+unavailable"
    r"|timed\s+out"
    r"|connection(?:\s+to\s+service[^\n;,]*?)?\s+(?:was\s+)?(?:invalidated|interrupted|reset|lost)"
    r"|(?:could\s+not|failed\s+to|unable\s+to)\s+(?:connect|communicate)[^\n;,]*?diskimagesiod"
    r"|diskimagesiod[^\n;,]*?(?:busy|unavailable|timed\s+out|invalidated|interrupted|terminated|exited|crashed)"
    r"|try\s+again"
    r"|\b(?:ebusy|eagain)\b"
    r")",
    re.IGNORECASE,
)
sys.exit(0 if transient_re.search(target) else 1)
'
}

record_check() {
    local cid="$1" status="$2" msg="$3" rem="${4:-}"
    printf '%s\t%s\t%s\t%s\n' "$cid" "$status" "$msg" "$rem" >> "$REPORT_FILE"
    case "$status" in
        pass) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        warn) WARN_COUNT=$((WARN_COUNT + 1)) ;;
        fail) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
    esac
}

emit_report() {
    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        /usr/bin/python3 - "$REPORT_FILE" "$DMG_MODE" "$SIGN_MODE" "$PRE_NOTARY" "$OUTPUT_DMG" "$BUNDLE_DIR" "$DMG_SHA256" "$APP_VERSION" "$SIGNING_CLASS" "$WHISPER_MODE" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" <<'PY'
import json, sys

(report_file, dmg_mode, sign_mode, pre_notary, output_dmg, bundle_dir,
 dmg_sha256, app_version, signing_class, whisper_mode, p, w, f) = sys.argv[1:]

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
    "mode": dmg_mode,
    "sign_mode": sign_mode,
    "pre_notary": pre_notary == "1",
    "status": overall,
    "output_dmg": output_dmg,
    "sidecar_sha256": (output_dmg + ".sha256") if output_dmg else "",
    "bundle_dir": bundle_dir,
    "dmg_sha256": dmg_sha256,
    "app_version": app_version,
    "signing_class": signing_class,
    "whisper_mode": whisper_mode,
    "counts": {"pass": int(p), "warn": int(w), "fail": int(f)},
    "checks": checks,
}, indent=2))
PY
    else
        echo "Canopy DMG report (mode=$DMG_MODE, sign_mode=$SIGN_MODE, output=$OUTPUT_DMG)"
        while IFS=$'\t' read -r cid status msg rem; do
            [[ -n "${cid:-}" ]] || continue
            printf '[%s] %s: %s\n' "$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')" "$cid" "$msg"
            if [[ -n "${rem:-}" && "$status" != "pass" ]]; then
                printf '        fix: %s\n' "$rem"
            fi
        done < "$REPORT_FILE"
        echo "Summary: $PASS_COUNT pass, $WARN_COUNT warn, $FAIL_COUNT fail"
    fi
}

check_output_label() {
    local dmg_path="$1"
    local base
    base="$(basename "$dmg_path" | tr '[:upper:]' '[:lower:]')"
    if [[ "$base" != *.dmg ]]; then
        record_check "output_extension" "fail" \
            "Output path must end with .dmg: $dmg_path" \
            "Use a filename ending in .dmg."
        return 1
    fi
    if [[ "$SIGN_MODE" == "ad-hoc" ]]; then
        if grep -qE '(^|[^a-z])(release|signed|notarized|official|production)([^a-z]|$)' <<< "$base"; then
            record_check "adhoc_label_honesty" "fail" \
                "Refusing deceptive filename '$base' for ad-hoc build." \
                "Rename output to include '-adhoc' (e.g. Canopy-<version>-adhoc.dmg) and remove release/signed/notarized labels."
            return 1
        fi
        if ! grep -qE '(^|[^a-z])(adhoc|ad-hoc|local)([^a-z]|$)' <<< "$base"; then
            record_check "adhoc_label_honesty" "fail" \
                "Ad-hoc DMG filename '$base' must clearly indicate ad-hoc/local status." \
                "Include '-adhoc' (or '-local') in the DMG filename."
            return 1
        fi
        record_check "adhoc_label_honesty" "pass" \
            "Ad-hoc DMG filename '$base' is honestly labeled."
    else
        if grep -qE '(^|[^a-z])(adhoc|ad-hoc|unsigned)([^a-z]|$)' <<< "$base"; then
            record_check "release_label_honesty" "fail" \
                "Release DMG filename '$base' must not carry ad-hoc/unsigned labels." \
                "Use --mode ad-hoc for local ad-hoc builds, or use a release filename for Developer ID signed builds."
            return 1
        fi
        record_check "release_label_honesty" "pass" \
            "Release DMG filename '$base' is consistent with release mode."
    fi
}

verify_bundle_dir() {
    local target_dir="$1"
    local context="$2"
    local canopy_app="$target_dir/Canopy.app"

    local fieldnotes="$target_dir/FieldNotes.app"
    if [[ -L "$canopy_app" || -L "$fieldnotes" || ( -e "$fieldnotes" && ! -d "$fieldnotes" ) ]]; then
        record_check "${context}_app_layout" "fail" "Each included app must be a real directory inside $target_dir."
        return 1
    fi
    if [[ ! -d "$canopy_app" ]]; then
        record_check "${context}_app_exists" "fail" \
            "Missing Canopy.app in $target_dir." \
            "Pass --bundle-dir pointing to a directory containing Canopy.app."
        return 1
    fi
    record_check "${context}_app_exists" "pass" "Found Canopy.app in $target_dir."

    if [[ -f "$canopy_app/Contents/Info.plist" ]]; then
        APP_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$canopy_app/Contents/Info.plist" 2>/dev/null || true)"
    fi

    # Require self-contained relocatable Python 3.11+ inside the app bundle.
    local bundled_py="$canopy_app/Contents/Resources/python/bin/python3"
    if [[ ! -x "$bundled_py" ]]; then
        record_check "${context}_bundled_python" "fail" \
            "Missing self-contained Python runtime at $bundled_py." \
            "Stage a relocatable Python 3.11+ runtime via scripts/bundle.sh --python-runtime <dir>."
        return 1
    fi
    record_check "${context}_bundled_python" "pass" \
        "Found bundled Python runtime at Contents/Resources/python/bin/python3."

    # Require runtime manifest and SHA256SUMS inside the app bundle.
    local res_dir="$canopy_app/Contents/Resources"
    if [[ ! -s "$res_dir/runtime-manifest.json" || ! -s "$res_dir/SHA256SUMS" ]]; then
        record_check "${context}_runtime_manifest" "fail" \
            "Missing Contents/Resources/runtime-manifest.json or SHA256SUMS." \
            "Re-stage Canopy.app with scripts/bundle.sh --python-runtime <dir>."
        return 1
    fi
    record_check "${context}_runtime_manifest" "pass" \
        "Found runtime-manifest.json and SHA256SUMS."

    # Delegate full bundle, manifest, hygiene, helper, and signature checks to bundle.sh.
    local bargs=(
        --verify-only
        --optional-fieldnotes
        --bundle-dir "$target_dir"
        --repo-root "$REPO_ROOT"
        --verify-manifest
        --require-python
        --check-notary
        --json
    )
    if [[ "$ALLOW_DEV_PATHS" -eq 1 ]]; then
        bargs+=(--allow-dev-paths)
    fi
    if [[ "$SIGN_MODE" == "release" ]]; then
        bargs+=(--check-no-mocks)
    fi

    if [[ "$context" == mounted ]]; then
        bargs+=(--metadata-only)
    fi
    local b_json=""
    local b_rc=0
    b_json="$(CANOPY_BUNDLE_ID_PREFIX="$BUNDLE_ID_PREFIX" "$BUNDLE_SCRIPT" "${bargs[@]}" 2>&1)" || b_rc=$?

    local parsed=""
    if ! parsed="$(/usr/bin/python3 - "$b_json" "$b_rc" "$SIGN_MODE" "$PRE_NOTARY" "$context" <<'PY'
import json, sys

raw, rc_s, sign_mode, pre_notary_s, ctx = sys.argv[1:]
rc = int(rc_s)
pre_notary = pre_notary_s == "1"

try:
    d = json.loads(raw)
except Exception:
    print(f"STATUS=fail\nMSG=bundle.sh did not emit valid JSON (exit={rc}): {raw[:240]}")
    raise SystemExit(0)

classes = d.get("signing_classes", {})
sign_class = classes.get("Canopy", "unknown")
allowed = {"developer-id"} if sign_mode == "release" else {"ad-hoc", "adhoc", "local-dev"}
mismatches = [name for name in sorted(set(classes) | {"Canopy"}) if classes.get(name) not in allowed]
whisper_mode = str(d.get("whisper_mode", "unknown"))
checks = d.get("checks", [])
fail_msgs = [f"{c.get('id')}: {c.get('message')}" for c in checks if c.get("status") == "fail"]

print(f"SIGN_CLASS={sign_class}")
print(f"WHISPER_MODE={whisper_mode}")

if rc != 0 or d.get("counts", {}).get("fail", 0) > 0:
    msg = "; ".join(fail_msgs[:4]) or f"bundle.sh exited {rc}"
    print(f"BUNDLE_STATUS=fail\nBUNDLE_MSG={msg}")
else:
    print("BUNDLE_STATUS=pass\nBUNDLE_MSG=bundle.sh verification passed with 0 failures.")

if whisper_mode == "invalid":
    print("WHISPER_STATUS=fail\nWHISPER_MSG=Invalid whisper helper/model configuration.")
else:
    print(f"WHISPER_STATUS=pass\nWHISPER_MSG=whisper_mode={whisper_mode}")

def check_status(prefix: str) -> list[str]:
    return [c.get("status", "missing") for c in checks if str(c.get("id", "")).startswith(prefix)]

if mismatches:
    print("SIGN_POLICY_STATUS=fail\nSIGN_POLICY_MSG=Signing mode mismatch for " + ", ".join(mismatches))
elif sign_mode == "release":
    hr = check_status("notary_hardened_runtime_")
    ts = check_status("notary_timestamp_")
    st = check_status("notary_stapler_")
    gk = check_status("gatekeeper_spctl_")
    problems = []
    if not hr or any(s != "pass" for s in hr):
        problems.append("hardened runtime not verified")
    if not ts or any(s != "pass" for s in ts):
        problems.append("secure timestamp not verified")
    if not pre_notary:
        if not st or any(s != "pass" for s in st):
            problems.append("notarization ticket not stapled")
        if not gk or any(s != "pass" for s in gk):
            problems.append("Gatekeeper assessment did not pass")
    if problems:
        print("SIGN_POLICY_STATUS=fail\nSIGN_POLICY_MSG=Release signing gate failed: " + ", ".join(problems))
    elif pre_notary and (any(s != "pass" for s in st) or any(s != "pass" for s in gk)):
        print("SIGN_POLICY_STATUS=warn\nSIGN_POLICY_MSG=Developer ID pre-notary bundle (notarization ticket/Gatekeeper pending).")
    else:
        print("SIGN_POLICY_STATUS=pass\nSIGN_POLICY_MSG=Developer ID release signing and notarization gates passed.")
else:
    print("SIGN_POLICY_STATUS=pass\nSIGN_POLICY_MSG=All apps use local signing.")
PY
    )"; then
        record_check "${context}_bundle_verify" "fail" "Failed to parse bundle.sh JSON report."
        return 1
    fi

    local bundle_status="" bundle_msg="" whisper_status="" whisper_msg="" sp_status="" sp_msg=""
    while IFS='=' read -r k v; do
        case "$k" in
            SIGN_CLASS) SIGNING_CLASS="$v" ;;
            WHISPER_MODE) WHISPER_MODE="$v" ;;
            BUNDLE_STATUS) bundle_status="$v" ;;
            BUNDLE_MSG) bundle_msg="$v" ;;
            WHISPER_STATUS) whisper_status="$v" ;;
            WHISPER_MSG) whisper_msg="$v" ;;
            SIGN_POLICY_STATUS) sp_status="$v" ;;
            SIGN_POLICY_MSG) sp_msg="$v" ;;
            STATUS) bundle_status="$v" ;;
            MSG) bundle_msg="$v" ;;
        esac
    done <<< "$parsed"

    record_check "${context}_bundle_verify" "${bundle_status:-fail}" "${bundle_msg:-bundle.sh failed}"
    [[ -n "$whisper_status" ]] && record_check "${context}_whisper_mode" "$whisper_status" "$whisper_msg"

    # When whisper-cli is bundled, explicitly require manifest, license, and self-test fixture.
    local whisper_cli="$canopy_app/Contents/MacOS/whisper-cli"
    if [[ "$REQUIRE_WHISPER" -eq 1 && ( ! -f "$whisper_cli" || ! -x "$whisper_cli" ) ]]; then
        record_check "${context}_whisper_artifacts" "fail" \
            "Missing executable whisper-cli in Canopy.app." \
            "Stage the helper with scripts/bundle.sh --whisper-helper-dir."
    elif [[ -e "$whisper_cli" ]]; then
        local missing_w=()
        [[ -s "$res_dir/whisper-helper-manifest.json" ]] || missing_w+=("whisper-helper-manifest.json")
        [[ -s "$res_dir/whisper-license.txt" ]] || missing_w+=("whisper-license.txt")
        [[ -s "$res_dir/whisper-self-test.wav" ]] || missing_w+=("whisper-self-test.wav")
        if [[ ${#missing_w[@]} -gt 0 ]]; then
            record_check "${context}_whisper_artifacts" "fail" \
                "Missing required whisper helper artifacts in Contents/Resources: ${missing_w[*]}." \
                "Package whisper-cli with scripts/bundle.sh so manifest, license, and whisper-self-test.wav are staged."
        else
            record_check "${context}_whisper_artifacts" "pass" \
                "Whisper helper manifest, license, and self-test fixture are present."
        fi
    fi

    if [[ -n "$sp_status" ]]; then
        local rem=""
        if [[ "$sp_status" == "fail" && "$SIGN_MODE" == "release" ]]; then
            rem="Sign with Developer ID Application (--options runtime --timestamp) and notarize, or pass --mode ad-hoc with an '-adhoc.dmg' filename for local builds."
        fi
        record_check "${context}_signing_policy" "$sp_status" "$sp_msg" "$rem"
    fi
}

verify_dmg_contents() {
    local dmg_path="$1"
    if [[ ! -s "$dmg_path" ]]; then
        record_check "dmg_exists" "fail" "DMG file missing or empty: $dmg_path."
        return 1
    fi
    record_check "dmg_exists" "pass" "Found DMG file: $dmg_path."

    # Verify SHA-256 sidecar if present (required in verify-only mode).
    DMG_SHA256="$(shasum -a 256 "$dmg_path" | awk '{print tolower($1)}')"
    local sidecar="${dmg_path}.sha256"
    if [[ -f "$sidecar" ]]; then
        local expected_sha
        expected_sha="$(awk '{print tolower($1)}' "$sidecar" | head -n 1)"
        if [[ "$expected_sha" == "$DMG_SHA256" ]]; then
            record_check "dmg_sha256_sidecar" "pass" "DMG matches SHA-256 sidecar ($DMG_SHA256)."
        else
            record_check "dmg_sha256_sidecar" "fail" \
                "DMG SHA-256 mismatch (expected $expected_sha, actual $DMG_SHA256)." \
                "Rebuild or re-download the DMG; do not install a modified image."
            return 1
        fi
    else
        record_check "dmg_sha256_sidecar" "fail" \
            "Missing SHA-256 sidecar file: $sidecar." \
            "Generate the sidecar alongside the DMG via scripts/dmg.sh."
        return 1
    fi

    local verify_attempt=0
    local verify_max_attempts=3
    local verify_rc=0
    local verify_out=""
    local last_transient_rc=0
    local last_transient_detail=""
    while [[ "$verify_attempt" -lt "$verify_max_attempts" ]]; do
        verify_attempt=$((verify_attempt + 1))
        verify_rc=0
        verify_out="$("$HDIUTIL_BIN" verify "$dmg_path" -nocache 2>&1)" || verify_rc=$?
        if [[ "$verify_rc" -eq 0 ]]; then
            break
        fi
        if [[ "$verify_attempt" -lt "$verify_max_attempts" ]] && is_transient_hdiutil_verify_error "$verify_out"; then
            last_transient_rc="$verify_rc"
            last_transient_detail="$(summarize_hdiutil_output "$verify_out")"
            local sleep_s="${CANOPY_DMG_HDIUTIL_RETRY_SLEEP:-$verify_attempt}"
            if [[ "$sleep_s" -gt 0 ]]; then
                sleep "$sleep_s"
            fi
            continue
        fi
        break
    done

    if [[ "$verify_rc" -eq 0 ]]; then
        if [[ "$verify_attempt" -gt 1 ]]; then
            record_check "dmg_hdiutil_verify" "pass" \
                "hdiutil verify passed on attempt ${verify_attempt} after transient failure (exit=${last_transient_rc}: ${last_transient_detail})."
        else
            record_check "dmg_hdiutil_verify" "pass" "hdiutil verify passed."
        fi
    else
        local verify_detail
        verify_detail="$(summarize_hdiutil_output "$verify_out")"
        if [[ -n "$verify_detail" ]]; then
            record_check "dmg_hdiutil_verify" "fail" \
                "hdiutil verify failed for $dmg_path (exit=${verify_rc}, attempts=${verify_attempt}): ${verify_detail}"
        else
            record_check "dmg_hdiutil_verify" "fail" \
                "hdiutil verify failed for $dmg_path (exit=${verify_rc}, attempts=${verify_attempt}, no output)."
        fi
        return 1
    fi

    local mnt="$TMP_WORK/mnt"
    mkdir -p "$mnt"
    local attach_rc=0
    local attach_out=""
    attach_out="$("$HDIUTIL_BIN" attach "$dmg_path" -mountpoint "$mnt" -nobrowse -noautoopen -readonly -noverify 2>&1)" || attach_rc=$?
    if [[ "$attach_rc" -ne 0 ]]; then
        local attach_detail
        attach_detail="$(summarize_hdiutil_output "$attach_out")"
        if [[ -n "$attach_detail" ]]; then
            record_check "dmg_attach" "fail" \
                "Failed to attach DMG read-only at $mnt (exit=${attach_rc}): ${attach_detail}"
        else
            record_check "dmg_attach" "fail" \
                "Failed to attach DMG read-only at $mnt (exit=${attach_rc}, no output)."
        fi
        return 1
    fi
    ATTACHED_MNT="$mnt"
    record_check "dmg_attach" "pass" "Attached DMG read-only in private temp mountpoint."

    if [[ "$USER_APPLICATIONS" -eq 1 ]]; then
        if [[ -e "$mnt/Applications" || -L "$mnt/Applications" ]]; then
            record_check "dmg_applications_symlink" "fail" "User Applications image contains an unexpected system Applications shortcut."
        else
            record_check "dmg_user_applications" "pass" "User Applications image omits the system Applications shortcut."
        fi
    elif [[ -L "$mnt/Applications" ]]; then
        local link_target
        link_target="$(readlink "$mnt/Applications")"
        if [[ "$link_target" == "/Applications" ]]; then
            record_check "dmg_applications_symlink" "pass" "Found /Applications symlink inside DMG."
        else
            record_check "dmg_applications_symlink" "fail" \
                "DMG Applications symlink points to '$link_target' instead of '/Applications'."
        fi
    else
        record_check "dmg_applications_symlink" "fail" \
            "Missing Applications shortcut symlink inside DMG root." \
            "Rebuild DMG via scripts/dmg.sh."
    fi

    # Verify ad-hoc notice matches mode.
    if [[ "$SIGN_MODE" == "ad-hoc" ]]; then
        if [[ "$USER_APPLICATIONS" -eq 1 && -s "$mnt/INSTALL-ADHOC.txt" ]] &&
            ! grep -Fq '~/Applications/Canopy.app' "$mnt/INSTALL-ADHOC.txt"; then
            record_check "dmg_adhoc_notice" "fail" "Install instructions are missing the user Applications destination."
        elif [[ -s "$mnt/INSTALL-ADHOC.txt" ]]; then
            record_check "dmg_adhoc_notice" "pass" "INSTALL-ADHOC.txt disclosure present in DMG."
        else
            record_check "dmg_adhoc_notice" "fail" "Missing INSTALL-ADHOC.txt in ad-hoc DMG."
        fi
    elif [[ -e "$mnt/INSTALL-ADHOC.txt" ]]; then
        record_check "dmg_release_no_adhoc_notice" "fail" \
            "Release DMG unexpectedly contains INSTALL-ADHOC.txt."
    else
        record_check "dmg_release_no_adhoc_notice" "pass" "Release DMG has no ad-hoc notice."
    fi

    if [[ "$SKY" == 1 ]]; then
        if python3 "$SCRIPT_DIR/dmg-layout.py" "$mnt"; then
            record_check "sky_layout" "pass" "Verified Finder bounds, icons and background alias."
        else
            record_check "sky_layout" "fail" "Invalid Finder layout."
        fi
    fi
    # Re-verify mounted Canopy.app end-to-end inside the DMG.
    verify_bundle_dir "$mnt" "mounted"

    if ! detach_image; then
        record_check "dmg_detach" "fail" "Could not detach $ATTACHED_MNT. Cleanup will retry."
        return 1
    fi
    record_check "dmg_detach" "pass" "Detached private DMG mountpoint cleanly."
}

if [[ "$DMG_MODE" == "verify-only" ]]; then
    if [[ -z "$OUTPUT_DMG" ]]; then
        echo "Missing required --output <path.dmg> for --verify-only." >&2
        exit 2
    fi
    check_output_label "$OUTPUT_DMG" || true
    verify_dmg_contents "$OUTPUT_DMG" || true
    emit_report
    [[ "$FAIL_COUNT" -eq 0 ]] || exit 1
    exit 0
fi

# build or dry-run
if [[ -z "$BUNDLE_DIR" ]]; then
    BUNDLE_DIR="$REPO_ROOT/dist"
fi
if [[ -z "$OUTPUT_DMG" ]]; then
    if [[ "$SIGN_MODE" == "ad-hoc" ]]; then
        OUTPUT_DMG="$REPO_ROOT/dist/Canopy-adhoc.dmg"
    else
        OUTPUT_DMG="$REPO_ROOT/dist/Canopy-release.dmg"
    fi
fi

check_output_label "$OUTPUT_DMG" || true
verify_bundle_dir "$BUNDLE_DIR" "source" || true
if [[ "$SKY" == 1 && -e "$BUNDLE_DIR/FieldNotes.app" ]]; then
    record_check "sky_source" "fail" "Sky cannot include FieldNotes.app. Stage Canopy.app alone in a separate --bundle-dir."
fi

probe_volume_info() {
    local target_dir="$1"
    local probe_dir="$target_dir"
    while [[ ! -d "$probe_dir" && "$probe_dir" != "/" ]]; do
        probe_dir="$(dirname "$probe_dir")"
    done
    df -Pm "$probe_dir" 2>/dev/null | awk 'NR==2 {print $1 "\t" $4}'
}

check_dmg_disk_space() {
    local output_dir="$1" work_dir="$2" bundle_dir="$3"
    local bundle_mb=64
    if [[ -d "$bundle_dir/Canopy.app" ]]; then
        bundle_mb="$(du -sm "$bundle_dir/Canopy.app" 2>/dev/null | awk '{print $1}')"
        [[ "$bundle_mb" =~ ^[0-9]+$ ]] || bundle_mb=64
    fi
    # Sky conversion keeps a writable image alongside staging and the compressed DMG.
    local work_copies=2
    if [[ "$SKY" == 1 ]]; then
        work_copies=3
    fi
    local work_need_mb="${CANOPY_MIN_FREE_MB:-$((bundle_mb * work_copies + 128))}"
    [[ "$work_need_mb" -ge 256 ]] || work_need_mb=256
    local out_need_mb="${CANOPY_MIN_FREE_MB:-$((bundle_mb + 64))}"
    [[ "$out_need_mb" -ge 128 ]] || out_need_mb=128

    local work_info out_info work_dev out_dev work_avail_mb out_avail_mb
    work_info="$(probe_volume_info "$work_dir")"
    out_info="$(probe_volume_info "$output_dir")"
    work_dev="${work_info%%$'\t'*}"
    work_avail_mb="${work_info#*$'\t'}"
    out_dev="${out_info%%$'\t'*}"
    out_avail_mb="${out_info#*$'\t'}"

    if [[ -n "${CANOPY_WORK_AVAILABLE_DISK_MB:-}" ]]; then
        work_avail_mb="$CANOPY_WORK_AVAILABLE_DISK_MB"
    elif [[ -n "${CANOPY_AVAILABLE_DISK_MB:-}" ]]; then
        work_avail_mb="$CANOPY_AVAILABLE_DISK_MB"
    fi
    if [[ -n "${CANOPY_OUTPUT_AVAILABLE_DISK_MB:-}" ]]; then
        out_avail_mb="$CANOPY_OUTPUT_AVAILABLE_DISK_MB"
    elif [[ -n "${CANOPY_AVAILABLE_DISK_MB:-}" ]]; then
        out_avail_mb="$CANOPY_AVAILABLE_DISK_MB"
    fi

    if [[ "$work_avail_mb" =~ ^[0-9]+$ ]] && [[ "$work_avail_mb" -lt "$work_need_mb" ]]; then
        record_check "dmg_disk_space" "fail" \
            "Not enough free disk space on the DMG work volume (${work_avail_mb} MB free at ${work_dir}, need at least ${work_need_mb} MB)." \
            "Free disk space on the temporary/work volume (or set TMPDIR to a volume with enough space) and try again."
        return 1
    fi

    if [[ "$out_dev" != "$work_dev" || -n "${CANOPY_OUTPUT_AVAILABLE_DISK_MB:-}" ]]; then
        if [[ "$out_avail_mb" =~ ^[0-9]+$ ]] && [[ "$out_avail_mb" -lt "$out_need_mb" ]]; then
            record_check "dmg_disk_space" "fail" \
                "Not enough free disk space on the DMG output volume (${out_avail_mb} MB free at ${output_dir}, need at least ${out_need_mb} MB)." \
                "Free disk space on the output volume and try again."
            return 1
        fi
        record_check "dmg_disk_space" "pass" \
            "Sufficient free disk space for DMG packaging (work: ${work_avail_mb:-unknown} MB free / need ${work_need_mb} MB; output: ${out_avail_mb:-unknown} MB free / need ${out_need_mb} MB)."
    else
        record_check "dmg_disk_space" "pass" \
            "Sufficient free disk space for DMG packaging (${work_avail_mb:-unknown} MB free, need ${work_need_mb} MB)."
    fi
}

check_dmg_disk_space "$(dirname "$OUTPUT_DMG")" "$TMP_WORK" "$BUNDLE_DIR" || true

if [[ "$DMG_MODE" == "dry-run" ]]; then
    record_check "dry_run_no_write" "pass" "Dry run complete; no DMG created at $OUTPUT_DMG."
    emit_report
    [[ "$FAIL_COUNT" -eq 0 ]] || exit 1
    exit 0
fi

if [[ "$FAIL_COUNT" -ne 0 ]]; then
    emit_report
    exit 1
fi

# Stage clean DMG root in private temp dir without modifying input bundles.
STAGE_ROOT="$TMP_WORK/stage"
mkdir -p "$STAGE_ROOT"
cp -R "$BUNDLE_DIR/Canopy.app" "$STAGE_ROOT/Canopy.app"
if [[ -d "$BUNDLE_DIR/FieldNotes.app" ]]; then
    cp -R "$BUNDLE_DIR/FieldNotes.app" "$STAGE_ROOT/FieldNotes.app"
fi
if [[ "$USER_APPLICATIONS" -eq 0 ]]; then
    ln -s /Applications "$STAGE_ROOT/Applications"
fi

if [[ "$SIGN_MODE" == "ad-hoc" ]]; then
    cat > "$STAGE_ROOT/INSTALL-ADHOC.txt" <<EOF
Canopy Local Ad-Hoc Build
=========================

This disk image contains a local ad-hoc build (signing_class=${SIGNING_CLASS:-adhoc}).
It is NOT Developer ID signed or notarized by Apple.

EOF
    if [[ "$USER_APPLICATIONS" -eq 1 ]]; then
        cat >> "$STAGE_ROOT/INSTALL-ADHOC.txt" <<'EOF'
1. Quit Canopy if it is running.
2. In Finder, press Command-Shift-G and enter ~/Applications. If needed,
   create an Applications folder inside your home folder first.
3. If ~/Applications/Canopy.app already exists, move it to a dated backup
   folder outside Applications. Keep the backup so you can restore it.
4. Drag Canopy.app from this disk image into your home Applications folder.
5. Eject the disk image, then open ~/Applications/Canopy.app from Finder.
EOF
    else
        cat >> "$STAGE_ROOT/INSTALL-ADHOC.txt" <<'EOF'
1. Quit Canopy. If you already have a copy in your home Applications folder,
   move it to a backup folder outside Applications before installing here.
2. Drag Canopy.app onto the Applications shortcut in this window.
3. Eject the disk image. In Finder, open Applications and double-click the
   Canopy.app you just copied.
EOF
    fi
    cat >> "$STAGE_ROOT/INSTALL-ADHOC.txt" <<'EOF'

Use this image for local testing. macOS may ask again for Accessibility,
Screen Recording, Microphone, or Camera permissions after an ad-hoc rebuild.
EOF
fi

mkdir -p "$(dirname "$OUTPUT_DMG")"
TMP_DMG="$TMP_WORK/build.dmg"
create_rc=0
sky_failure() {
    record_check "sky_$1" "fail" "Sky image step failed: $1."
    emit_report
    exit 1
}

if [[ "$SKY" == 1 ]]; then
    mkdir "$STAGE_ROOT/.background" || sky_failure prepare
    swift "$SCRIPT_DIR/dmg-sky.swift" "$REPO_ROOT/website/assets/sky-hero.webp" \
        "$STAGE_ROOT/.background/sky.png" || sky_failure render
    chflags hidden "$STAGE_ROOT/INSTALL-ADHOC.txt" || sky_failure prepare
    # Write the alias on the final filesystem so it survives compression.
    rw="$TMP_WORK/sky.dmg"
    mkdir "$TMP_WORK/Canopy" || sky_failure prepare
    "$HDIUTIL_BIN" create -quiet -fs HFS+ -volname "$VOLUME_NAME" -srcfolder "$STAGE_ROOT" -format UDRW "$rw" || sky_failure create
    "$HDIUTIL_BIN" attach "$rw" -quiet -nobrowse -noautoopen -mountpoint "$TMP_WORK/Canopy" || sky_failure attach
    ATTACHED_MNT="$TMP_WORK/Canopy"
    # Finder flushes its background bookmarks and positions on detach.
    if ! osascript "$SCRIPT_DIR/dmg-layout.applescript" "$(cd "$ATTACHED_MNT" && pwd -P)"; then
        record_check "sky_layout" "fail" "Finder could not save the Sky layout. Check Finder automation access."
        emit_report
        exit 1
    fi
    detach_image || sky_failure detach
    create_out="$("$HDIUTIL_BIN" convert "$rw" -format UDZO -o "$TMP_DMG" 2>&1)" || create_rc=$?
else
    create_out="$("$HDIUTIL_BIN" create -volname "$VOLUME_NAME" -srcfolder "$STAGE_ROOT" -ov -format UDZO "$TMP_DMG" 2>&1)" || create_rc=$?
fi
if [[ "$create_rc" -ne 0 ]]; then
    create_detail="$(summarize_hdiutil_output "$create_out")"
    if [[ -n "$create_detail" ]]; then
        record_check "dmg_create" "fail" \
            "hdiutil create failed for $OUTPUT_DMG (exit=${create_rc}): ${create_detail}"
    else
        record_check "dmg_create" "fail" \
            "hdiutil create failed for $OUTPUT_DMG (exit=${create_rc}, no output)."
    fi
    emit_report
    exit 1
fi

DMG_SHA256="$(shasum -a 256 "$TMP_DMG" | awk '{print tolower($1)}')"
printf '%s  %s\n' "$DMG_SHA256" "$(basename "$OUTPUT_DMG")" > "${TMP_DMG}.sha256"
record_check "dmg_create" "pass" "Staged compressed UDZO DMG and SHA-256 sidecar."

# Preserve any previous output until the new pair passes mounted verification.
if verify_dmg_contents "$TMP_DMG" && [[ "$FAIL_COUNT" -eq 0 ]]; then
    if [[ -d "$OUTPUT_DMG" || -d "${OUTPUT_DMG}.sha256" ]]; then
        record_check "dmg_publish" "fail" "DMG and checksum paths must not be directories."
    else
        mv -f "$TMP_DMG" "$OUTPUT_DMG"
        mv -f "${TMP_DMG}.sha256" "${OUTPUT_DMG}.sha256"
        record_check "dmg_publish" "pass" "Published verified DMG and SHA-256 sidecar at $OUTPUT_DMG."
    fi
fi
emit_report
[[ "$FAIL_COUNT" -eq 0 ]] || exit 1
