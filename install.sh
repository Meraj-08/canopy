#!/bin/bash
set -euo pipefail

# Canopy installer for macOS.
# Downloads only from https://github.com/Meraj-08/canopy/releases,
# verifies SHA256SUMS plus app/signing identity before installing, requires no sudo,
# refuses to replace a running Canopy app, and preserves all user settings.

REPO="Meraj-08/canopy"
EXPECTED_BUNDLE_ID="dev.canopy.Canopy"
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
SYSCTL_BIN="${CANOPY_INSTALL_TEST_SYSCTL:-/usr/sbin/sysctl}"
CODESIGN_BIN=/usr/bin/codesign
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
  - Verifies the Canopy bundle ID, code signature, and upgrade signing continuity.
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
validate_tool_override "CANOPY_INSTALL_TEST_SYSCTL" "$SYSCTL_BIN"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Canopy installer supports macOS only." >&2
    exit 1
fi

# Validate optional offline test base URL: strictly loopback HTTP only.
if [[ -n "$TEST_BASE_URL" ]]; then
    case "$TEST_BASE_URL" in
        http://127.0.0.1:*|http://localhost:*)
            [[ "$TEST_BASE_URL" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/?$ ]] || exit 2
            CODESIGN_BIN="${CANOPY_INSTALL_TEST_CODESIGN:-/usr/bin/codesign}"
            validate_tool_override "CANOPY_INSTALL_TEST_CODESIGN" "$CODESIGN_BIN"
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
# A shell running under Rosetta on Apple silicon reports x86_64.
if [[ -z "$TEST_ARCH" && "$HOST_ARCH" == "x86_64" &&
    "$("$SYSCTL_BIN" -n sysctl.proc_translated 2>/dev/null || true)" == "1" ]]; then
    HOST_ARCH="arm64"
fi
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

# Populate SIGN_CLASS, SIGN_TEAM, and SIGN_REQUIREMENT after verifying a bundle.
# This uses only macOS system tools and never reads or changes a signing keychain.
inspect_app_identity() {
    local app="$1" label="$2"
    local plist="$app/Contents/Info.plist"
    local bundle_id="" info="" requirement="" authority="" signature="" team=""

    if [[ ! -f "$plist" ]]; then
        echo "Error: ${label} is missing Contents/Info.plist." >&2
        return 1
    fi
    bundle_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null || true)"
    if [[ "$bundle_id" != "$EXPECTED_BUNDLE_ID" ]]; then
        echo "Error: ${label} has bundle identifier '${bundle_id:-<missing>}', expected '${EXPECTED_BUNDLE_ID}'." >&2
        return 1
    fi
    if ! "$CODESIGN_BIN" --verify --deep --strict "$app" >/dev/null 2>&1; then
        echo "Error: ${label} does not have a valid strict code signature." >&2
        return 1
    fi
    info="$("$CODESIGN_BIN" -dv --verbose=4 "$app" 2>&1 || true)"
    if ! grep -Fxq "Identifier=$EXPECTED_BUNDLE_ID" <<< "$info"; then
        echo "Error: ${label} has an unexpected signed identifier." >&2
        return 1
    fi
    requirement="$("$CODESIGN_BIN" -dr - "$app" 2>&1 || true)"
    signature="$(printf '%s\n' "$info" | awk -F= '/^Signature=/{print $2; exit}')"
    authority="$(printf '%s\n' "$info" | awk -F= '/^Authority=/{print $2; exit}')"
    team="$(printf '%s\n' "$info" | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
    requirement="$(printf '%s\n' "$requirement" | sed -n 's/^.*designated => //p' | head -n 1)"

    SIGN_TEAM="$team"
    SIGN_REQUIREMENT="$requirement"
    if [[ "$signature" == "adhoc" ]]; then
        SIGN_CLASS="ad-hoc"
    elif [[ "$authority" == "Developer ID Application:"* && -n "$team" && "$team" != "not set" && -n "$requirement" ]]; then
        SIGN_CLASS="developer-id"
    elif [[ -n "$authority" && -n "$requirement" ]]; then
        SIGN_CLASS="custom"
    else
        echo "Error: Could not determine the signing identity for ${label}." >&2
        return 1
    fi
}

verify_install_identity() {
    local incoming="$1" existing="$INSTALL_DIR/Canopy.app"
    local incoming_class incoming_team incoming_requirement
    local existing_class existing_team existing_requirement

    inspect_app_identity "$incoming" "Downloaded Canopy.app" || return 1
    incoming_class="$SIGN_CLASS"
    incoming_team="$SIGN_TEAM"
    incoming_requirement="$SIGN_REQUIREMENT"

    # A release-named asset must really carry a stable Developer ID identity.
    # Explicit -adhoc/local assets remain usable for development, with an honest warning below.
    local low_name
    low_name="$(printf '%s' "$DMG_NAME" | tr '[:upper:]' '[:lower:]')"
    if [[ "$low_name" != *-adhoc.dmg && "$low_name" != *-ad-hoc.dmg && "$low_name" != *-local.dmg &&
          "$incoming_class" != "developer-id" ]]; then
        echo "Error: Release ${DMG_NAME} is not signed with a Developer ID Application identity." >&2
        echo "Refusing an identity that cannot preserve macOS permissions across upgrades." >&2
        return 1
    fi

    if [[ -d "$existing" ]]; then
        inspect_app_identity "$existing" "Installed Canopy.app" || {
            echo "The installed app was left unchanged. Move it aside only after reviewing its identity." >&2
            return 1
        }
        existing_class="$SIGN_CLASS"
        existing_team="$SIGN_TEAM"
        existing_requirement="$SIGN_REQUIREMENT"

        if [[ "$existing_class" != "ad-hoc" && "$existing_class" != "$incoming_class" ]]; then
            echo "Error: Refusing to replace a $existing_class installation with a $incoming_class build. The installed app is unchanged." >&2
            return 1
        elif [[ "$existing_class" == "developer-id" ]]; then
            if [[ "$existing_team" != "$incoming_team" || "$existing_requirement" != "$incoming_requirement" ]]; then
                echo "Error: Downloaded Canopy.app has a different Developer ID designated requirement." >&2
                echo "Refusing the upgrade so existing macOS permission grants are not silently orphaned." >&2
                return 1
            fi
            echo "Upgrade identity verified (Developer ID team ${incoming_team}); macOS permission identity is unchanged."
        elif [[ "$existing_class" == "$incoming_class" && "$incoming_class" == "custom" ]]; then
            if [[ "$existing_requirement" != "$incoming_requirement" ]]; then
                echo "Error: Downloaded Canopy.app has a different designated requirement." >&2
                echo "Refusing the upgrade so existing macOS permission grants are not silently orphaned." >&2
                return 1
            fi
            echo "Upgrade signing requirement verified; app identity is unchanged."
        elif [[ "$existing_class" == "ad-hoc" && "$incoming_class" == "ad-hoc" ]]; then
            echo "Warning: Ad-hoc signatures cannot prove stable macOS permission identity; permissions may be requested again."
        else
            echo "Warning: Signing class changed from ${existing_class} to ${incoming_class}; macOS may ask for permissions again."
        fi
    elif [[ "$incoming_class" == "developer-id" ]]; then
        echo "App identity verified (Developer ID team ${incoming_team})."
    fi

    VERIFIED_SIGN_CLASS="$incoming_class"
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

# Parse release metadata using built-in macOS JXA (no Xcode/CLT python3 stub required).
PARSED_FILE="$TMP_WORK/parsed.tsv"
if ! /usr/bin/osascript -l JavaScript - "$META_FILE" "$HOST_ARCH" "$DOWNLOAD_PREFIX" > "$PARSED_FILE" <<'JXA'
ObjC.import("Foundation");

function run(argv) {
  var metaPath = argv[0];
  var hostArch = argv[1];
  var allowedPrefix = argv[2];

  var nsData = $.NSData.dataWithContentsOfFile(metaPath);
  if (!nsData) {
    throw new Error("Could not read release metadata file.");
  }
  var nsStr = $.NSString.alloc.initWithDataEncoding(nsData, $.NSUTF8StringEncoding);
  var rawText = ObjC.unwrap(nsStr);
  var data;
  try {
    data = JSON.parse(rawText);
  } catch (e) {
    throw new Error("Could not parse release metadata: " + e.message);
  }

  if (!data || typeof data !== "object" || Array.isArray(data)) {
    throw new Error("Invalid release metadata format.");
  }
  if (data.draft === true) {
    throw new Error("No published Canopy release exists yet (only a draft was returned).");
  }

  var tag = String(data.tag_name || "").trim();
  var assets = data.assets;
  if (!Array.isArray(assets) || assets.length === 0) {
    throw new Error("No downloadable release files were found in the latest Canopy release.");
  }

  var dmgCandidates = [];
  var checksumsAsset = null;
  for (var i = 0; i < assets.length; i++) {
    var asset = assets[i];
    if (!asset || typeof asset !== "object") continue;
    var name = String(asset.name || "");
    var url = String(asset.browser_download_url || "");
    if (!name || !url) continue;
    if (name.indexOf("/") !== -1 || name.indexOf("\\") !== -1 || name.indexOf("..") !== -1) {
      throw new Error("Refusing unsafe asset filename '" + name + "'.");
    }
    if (url.indexOf(allowedPrefix) !== 0) {
      throw new Error("Refusing download URL outside Canopy releases: " + url);
    }
    if (name === "SHA256SUMS") {
      checksumsAsset = { name: name, url: url };
    } else if (name.toLowerCase().endsWith(".dmg")) {
      dmgCandidates.push({ name: name, url: url });
    }
  }

  if (!checksumsAsset) {
    throw new Error("Release is missing SHA256SUMS. Refusing to install without checksum verification.");
  }

  var archMatches = [];
  for (var j = 0; j < dmgCandidates.length; j++) {
    if (dmgCandidates[j].name.toLowerCase().indexOf(hostArch) !== -1) {
      archMatches.push(dmgCandidates[j]);
    }
  }
  var selected = null;
  if (archMatches.length > 1) {
    throw new Error("Multiple Canopy DMGs matched " + hostArch + " in release '" + tag + "'. Refusing ambiguous download.");
  } else if (archMatches.length === 1) {
    selected = archMatches[0];
  } else {
    var universalMatches = [];
    for (var k = 0; k < dmgCandidates.length; k++) {
      if (dmgCandidates[k].name.toLowerCase().indexOf("universal") !== -1) {
        universalMatches.push(dmgCandidates[k]);
      }
    }
    if (universalMatches.length > 1) {
      throw new Error("Multiple universal Canopy DMGs matched in release '" + tag + "'. Refusing ambiguous download.");
    } else if (universalMatches.length === 1) {
      selected = universalMatches[0];
    }
  }
  if (!selected) {
    if (hostArch === "x86_64") {
      throw new Error("No Intel (x86_64) DMG was found in release '" + tag + "'. Prebuilt Canopy downloads are Apple silicon (arm64) only right now; Intel users should build from source (see docs/setup.md).");
    }
    throw new Error("No Canopy macOS DMG for " + hostArch + " was found in release '" + tag + "'.");
  }

  return [tag, selected.name, selected.url, checksumsAsset.name, checksumsAsset.url].join("\t");
}
JXA
then
    exit 1
fi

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

EXPECTED_SHA="$(awk -v target="$DMG_NAME" '
    {
        sub(/\r$/, "")
        if ($0 ~ /^[[:space:]]*$/) next
        line = $0
        if (line !~ /^[0-9a-fA-F]{64}[[:space:]]+\*?[^[:space:]].*$/) {
            print "Error: Malformed SHA256SUMS line." > "/dev/stderr"
            bad = 1
            exit 1
        }
        digest = tolower(substr(line, 1, 64))
        rest = substr(line, 65)
        sub(/^[[:space:]]+/, "", rest)
        sub(/^\*/, "", rest)
        sub(/[[:space:]]+$/, "", rest)
        if (rest == target) {
            count++
            match_digest = digest
        }
    }
    END {
        if (bad) exit 1
        if (count != 1) {
            printf "Error: Expected exactly one SHA-256 entry for \x27%s\x27 in SHA256SUMS (found %d).\n", target, count > "/dev/stderr"
            exit 1
        }
        print match_digest
    }
' "$SUM_PATH")"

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

SIGN_CLASS=""
SIGN_TEAM=""
SIGN_REQUIREMENT=""
VERIFIED_SIGN_CLASS=""
verify_install_identity "$MOUNT_DIR/Canopy.app"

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

if [[ "$VERIFIED_SIGN_CLASS" == "ad-hoc" ]]; then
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
