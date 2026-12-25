#!/bin/bash
set -euo pipefail

# Canopy installer for macOS.
# Downloads only from https://github.com/Meraj-08/canopy/releases,
# verifies SHA256SUMS before mounting or installing, requires no sudo,
# refuses to replace a running Canopy app, and preserves all user settings.

REPO="Meraj-08/canopy"
API_BASE="https://api.github.com/repos/${REPO}/releases"
DOWNLOAD_PREFIX="https://github.com/${REPO}/releases/download/"

INSTALL_DIR="${HOME}/Applications"
TARGET_VERSION="latest"
DRY_RUN=0

# Offline test hook: strictly restricted to loopback http://127.0.0.1:<port> or http://localhost:<port>.
TEST_BASE_URL="${CANOPY_INSTALL_TEST_BASE_URL:-}"
TEST_ARCH="${CANOPY_INSTALL_TEST_ARCH:-}"
HDIUTIL_BIN="${CANOPY_INSTALL_TEST_HDIUTIL:-/usr/bin/hdiutil}"
PGREP_BIN="${CANOPY_INSTALL_TEST_PGREP:-/usr/bin/pgrep}"
CURL_BIN="${CANOPY_INSTALL_TEST_CURL:-/usr/bin/curl}"
PROTO_ARGS=(--proto '=https' --proto-redir '=https')

usage() {
    cat <<'USAGE'
Usage: install.sh [options]

Downloads and installs Canopy.app from https://github.com/Meraj-08/canopy/releases.

Options:
  --version <tag>       Install a specific release tag (e.g. v0.1.0). Default: latest.
  --install-dir <dir>   Writable destination folder (default: ~/Applications). No sudo is used.
  --dry-run             Check release availability and chosen asset without installing.
  -h, --help            Show this help message.

Safety guarantees:
  - Downloads only from github.com/Meraj-08/canopy releases.
  - Verifies SHA256SUMS before mounting or replacing anything.
  - Never uses sudo.
  - Never replaces a running Canopy app silently.
  - Preserves settings, conversation history, and login Keychain items.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "Missing value for --version." >&2; exit 2; }
            TARGET_VERSION="$2"
            shift 2
            ;;
        --install-dir)
            [[ $# -ge 2 ]] || { echo "Missing value for --install-dir." >&2; exit 2; }
            INSTALL_DIR="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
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

validate_tool_override() {
    local label="$1" p="$2"
    if [[ "$p" != /* || ! -x "$p" || -d "$p" ]]; then
        echo "Error: $label must be an absolute path to an executable file: $p" >&2
        exit 2
    fi
}

validate_tool_override "CANOPY_INSTALL_TEST_HDIUTIL" "$HDIUTIL_BIN"
validate_tool_override "CANOPY_INSTALL_TEST_PGREP" "$PGREP_BIN"
validate_tool_override "CANOPY_INSTALL_TEST_CURL" "$CURL_BIN"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Canopy installer supports macOS only." >&2
    exit 1
fi

# Validate optional offline test base URL: strictly loopback HTTP only.
if [[ -n "$TEST_BASE_URL" ]]; then
    case "$TEST_BASE_URL" in
        http://127.0.0.1:*|http://localhost:*)
            TEST_BASE_URL="${TEST_BASE_URL%/}"
            API_BASE="${TEST_BASE_URL}/releases"
            DOWNLOAD_PREFIX="${TEST_BASE_URL}/download/"
            PROTO_ARGS=(--proto '=http' --proto-redir '=http')
            ;;
        *)
            echo "Error: Refusing non-loopback CANOPY_INSTALL_TEST_BASE_URL '$TEST_BASE_URL'." >&2
            echo "Canopy only downloads from https://github.com/${REPO}/releases." >&2
            exit 1
            ;;
    esac
fi

HOST_ARCH="${TEST_ARCH:-$(uname -m)}"
case "$HOST_ARCH" in
    arm64|x86_64) ;;
    *)
        echo "Error: Unsupported processor architecture '$HOST_ARCH'." >&2
        exit 1
        ;;
esac

if [[ "$TARGET_VERSION" != "latest" ]]; then
    if [[ ! "$TARGET_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$ ]]; then
        echo "Error: Invalid version tag '$TARGET_VERSION'. Expected e.g. v0.1.0." >&2
        exit 1
    fi
    if [[ "$TARGET_VERSION" != v* ]]; then
        TARGET_VERSION="v${TARGET_VERSION}"
    fi
fi

# Never replace a running Canopy app silently.
check_not_running() {
    if "$PGREP_BIN" -f 'Canopy\.app/Contents/MacOS/Canopy' >/dev/null 2>&1; then
        echo "Canopy is currently running. Quit Canopy first, then run this installer again." >&2
        exit 1
    fi
    if "$PGREP_BIN" -f 'canopy_brain' >/dev/null 2>&1; then
        echo "Canopy's background helper (canopy_brain) is still running. Quit Canopy first, then run this installer again." >&2
        exit 1
    fi
}

check_install_dir_writable() {
    if [[ -e "$INSTALL_DIR" ]]; then
        if [[ ! -d "$INSTALL_DIR" ]]; then
            echo "Error: Install path is not a directory: $INSTALL_DIR" >&2
            exit 1
        fi
        if [[ ! -w "$INSTALL_DIR" ]]; then
            echo "Error: '$INSTALL_DIR' is not writable without sudo." >&2
            echo "Run again with a writable folder such as --install-dir \"$HOME/Applications\"." >&2
            exit 1
        fi
    else
        local parent
        parent="$(dirname "$INSTALL_DIR")"
        if [[ ! -d "$parent" || ! -w "$parent" ]]; then
            echo "Error: Cannot create '$INSTALL_DIR' without sudo." >&2
            echo "Run again with a writable folder such as --install-dir \"$HOME/Applications\"." >&2
            exit 1
        fi
    fi
}

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/canopy-install.XXXXXX")"
ATTACHED_MNT=""
STAGED_NEW=""
BACKUP_APP=""

cleanup() {
    local exit_code=$?
    if [[ -n "$ATTACHED_MNT" ]]; then
        "$HDIUTIL_BIN" detach "$ATTACHED_MNT" -quiet >/dev/null 2>&1 ||
            "$HDIUTIL_BIN" detach "$ATTACHED_MNT" -force -quiet >/dev/null 2>&1 || true
    fi
    if [[ -n "$STAGED_NEW" && -e "$STAGED_NEW" ]]; then
        rm -rf "$STAGED_NEW"
    fi
    if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" && ! -e "$INSTALL_DIR/Canopy.app" ]]; then
        mv "$BACKUP_APP" "$INSTALL_DIR/Canopy.app" || true
    fi
    rm -rf "$TMP_WORK"
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

if [[ "$DRY_RUN" -eq 0 ]]; then
    check_not_running
    check_install_dir_writable
fi

# Fetch release metadata.
if [[ "$TARGET_VERSION" == "latest" ]]; then
    RELEASE_API_URL="${API_BASE}/latest"
else
    RELEASE_API_URL="${API_BASE}/tags/${TARGET_VERSION}"
fi

META_FILE="$TMP_WORK/release.json"
HTTP_CODE="$("$CURL_BIN" -sS -L "${PROTO_ARGS[@]}" --max-redirs 5 --connect-timeout 15 --max-time 60 \
    -H "Accept: application/vnd.github+json" \
    -o "$META_FILE" -w '%{http_code}' "$RELEASE_API_URL" || true)"

if [[ "$HTTP_CODE" == "404" ]]; then
    if [[ "$TARGET_VERSION" == "latest" ]]; then
        echo "No published Canopy release exists yet at https://github.com/${REPO}/releases." >&2
    else
        echo "Release '${TARGET_VERSION}' was not found at https://github.com/${REPO}/releases." >&2
    fi
    echo "To build from source instead, follow docs/setup.md." >&2
    exit 1
fi

if [[ ! "$HTTP_CODE" =~ ^2[0-9][0-9]$ ]]; then
    echo "Failed to check Canopy releases (HTTP ${HTTP_CODE:-error}). Check your internet connection and try again." >&2
    exit 1
fi

# Parse release metadata and strictly validate asset URLs belong to this repo's releases.
PARSED_FILE="$TMP_WORK/parsed.tsv"
/usr/bin/python3 - "$META_FILE" "$HOST_ARCH" "$DOWNLOAD_PREFIX" > "$PARSED_FILE" <<'PY'
import json, sys

meta_path, host_arch, allowed_prefix = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(meta_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    print(f"Error: Could not parse release metadata: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(data, dict):
    print("Error: Invalid release metadata format.", file=sys.stderr)
    sys.exit(1)

if data.get("draft") is True:
    print("No published Canopy release exists yet (only a draft was returned).", file=sys.stderr)
    sys.exit(1)

tag = str(data.get("tag_name") or "").strip()
assets = data.get("assets") or []
if not isinstance(assets, list) or not assets:
    print("No downloadable release files were found in the latest Canopy release.", file=sys.stderr)
    sys.exit(1)

dmg_candidates = []
checksums_asset = None
for asset in assets:
    if not isinstance(asset, dict):
        continue
    name = str(asset.get("name") or "")
    url = str(asset.get("browser_download_url") or "")
    if not name or not url:
        continue
    if "/" in name or "\\" in name or ".." in name:
        print(f"Error: Refusing unsafe asset filename '{name}'.", file=sys.stderr)
        sys.exit(1)
    if not url.startswith(allowed_prefix):
        print(f"Error: Refusing download URL outside Canopy releases: {url}", file=sys.stderr)
        sys.exit(1)
    if name == "SHA256SUMS":
        checksums_asset = (name, url)
    elif name.lower().endswith(".dmg"):
        dmg_candidates.append((name, url))

if not checksums_asset:
    print("Error: Release is missing SHA256SUMS. Refusing to install without checksum verification.", file=sys.stderr)
    sys.exit(1)

# Prefer matching architecture DMG, then universal DMG.
selected = None
for name, url in dmg_candidates:
    low = name.lower()
    if host_arch in low:
        selected = (name, url)
        break
if selected is None:
    for name, url in dmg_candidates:
        if "universal" in name.lower():
            selected = (name, url)
            break

if selected is None:
    print(f"Error: No Canopy macOS DMG for {host_arch} was found in release '{tag}'.", file=sys.stderr)
    sys.exit(1)

dmg_name, dmg_url = selected
sum_name, sum_url = checksums_asset
print(f"{tag}\t{dmg_name}\t{dmg_url}\t{sum_name}\t{sum_url}")
PY

IFS=$'\t' read -r TAG DMG_NAME DMG_URL SUM_NAME SUM_URL < "$PARSED_FILE"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "Would install Canopy ${TAG} (${DMG_NAME}) into ${INSTALL_DIR}/Canopy.app"
    exit 0
fi

echo "Found Canopy ${TAG} (${DMG_NAME})."
echo "Downloading checksum file ${SUM_NAME}..."
SUM_PATH="$TMP_WORK/$SUM_NAME"
if ! "$CURL_BIN" -fsSL "${PROTO_ARGS[@]}" --max-redirs 5 --connect-timeout 15 --max-time 60 \
    -o "$SUM_PATH" "$SUM_URL"; then
    echo "Error: Failed to download ${SUM_NAME}. Nothing was installed." >&2
    exit 1
fi

EXPECTED_SHA="$(/usr/bin/python3 - "$SUM_PATH" "$DMG_NAME" <<'PY'
import re, sys
sum_path, target = sys.argv[1], sys.argv[2]
found = []
with open(sum_path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line:
            continue
        m = re.match(r'^([0-9a-fA-F]{64})\s+\*?(.+)$', line)
        if not m:
            print("Error: Malformed SHA256SUMS line.", file=sys.stderr)
            sys.exit(1)
        digest, name = m.group(1).lower(), m.group(2).strip()
        if name == target:
            found.append(digest)
if len(found) != 1:
    print(f"Error: Expected exactly one SHA-256 entry for '{target}' in SHA256SUMS (found {len(found)}).", file=sys.stderr)
    sys.exit(1)
print(found[0])
PY
)"

echo "Downloading ${DMG_NAME}..."
DMG_PATH="$TMP_WORK/$DMG_NAME"
if ! "$CURL_BIN" -fsSL "${PROTO_ARGS[@]}" --max-redirs 5 --connect-timeout 15 --max-time 600 \
    -o "$DMG_PATH" "$DMG_URL"; then
    echo "Error: Download interrupted or failed for ${DMG_NAME}. Nothing was installed." >&2
    exit 1
fi

ACTUAL_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print tolower($1)}')"
if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    echo "Error: Checksum mismatch for ${DMG_NAME}." >&2
    echo "  Expected: ${EXPECTED_SHA}" >&2
    echo "  Actual:   ${ACTUAL_SHA}" >&2
    echo "Refusing to install. Your existing Canopy app and settings were not changed." >&2
    exit 1
fi
echo "Checksum verified (${ACTUAL_SHA:0:12}...)."

# Re-check right before installing.
check_not_running
mkdir -p "$INSTALL_DIR"

MOUNT_DIR="$TMP_WORK/mnt"
mkdir -p "$MOUNT_DIR"
echo "Mounting ${DMG_NAME} read-only..."
"$HDIUTIL_BIN" attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_DIR" -quiet
ATTACHED_MNT="$MOUNT_DIR"

if [[ ! -d "$MOUNT_DIR/Canopy.app" ]]; then
    echo "Error: Downloaded disk image does not contain Canopy.app. Nothing was installed." >&2
    exit 1
fi

STAGED_NEW="$INSTALL_DIR/.Canopy.app.new.$$"
BACKUP_APP="$INSTALL_DIR/.Canopy.app.backup.$$"
echo "Installing Canopy.app into ${INSTALL_DIR}..."
cp -R "$MOUNT_DIR/Canopy.app" "$STAGED_NEW"

if [[ -d "$INSTALL_DIR/Canopy.app" ]]; then
    mv "$INSTALL_DIR/Canopy.app" "$BACKUP_APP"
fi
mv "$STAGED_NEW" "$INSTALL_DIR/Canopy.app"
STAGED_NEW=""

if [[ -e "$BACKUP_APP" ]]; then
    rm -rf "$BACKUP_APP"
fi
BACKUP_APP=""

echo ""
echo "Installed Canopy ${TAG} at ${INSTALL_DIR}/Canopy.app"
echo "Your settings, history, and login Keychain items were kept."

LOW_DMG="$(printf '%s' "$DMG_NAME" | tr '[:upper:]' '[:lower:]')"
if [[ "$LOW_DMG" == *adhoc* || "$LOW_DMG" == *ad-hoc* || "$LOW_DMG" == *local* ]]; then
    echo ""
    echo "Note: This build is ad-hoc signed and not notarized with Apple."
    echo "First-open steps on macOS:"
    echo "  1. Open ${INSTALL_DIR} in Finder."
    echo "  2. Right-click Canopy.app and choose Open, or go to System Settings > Privacy & Security and click Open Anyway."
    echo "  3. Grant Accessibility permission to Canopy.app (and Screen Recording only if you use window sharing)."
    echo "  4. Ad-hoc upgrades can require re-granting macOS permissions."
else
    echo ""
    echo "First-open steps on macOS:"
    echo "  1. Open Canopy.app from ${INSTALL_DIR}."
    echo "  2. Grant Accessibility permission to Canopy.app (and Screen Recording only if you use window sharing)."
fi
