#!/bin/bash
set -euo pipefail

# Canopy installer for macOS.
# Downloads only from https://github.com/Meraj-08/canopy/releases,
# verifies SHA256SUMS plus app/signing identity before installing, requires no sudo,
# refuses to replace a running Canopy app, and preserves all user settings.

umask 022
REPO="Meraj-08/canopy"
EXPECTED_BUNDLE_ID="dev.canopy.Canopy"
API_BASE="https://api.github.com/repos/${REPO}/releases"
DOWNLOAD_PREFIX="https://github.com/${REPO}/releases/download/"

INSTALL_DIR="${HOME}/Applications"
TARGET_VERSION="latest"
DRY_RUN=0
EXPECTED_TEAM=""
QUIT_PID=""
SPCTL_BIN=/usr/sbin/spctl

# Offline test hook: strictly restricted to loopback http://127.0.0.1:<port> or http://localhost:<port>.
TEST_BASE_URL="${CANOPY_INSTALL_TEST_BASE_URL:-}"
TEST_ARCH=""
HDIUTIL_BIN=/usr/bin/hdiutil
PGREP_BIN=/usr/bin/pgrep
CURL_BIN=/usr/bin/curl
SYSCTL_BIN=/usr/sbin/sysctl
CODESIGN_BIN=/usr/bin/codesign
PROTO_ARGS=(--proto '=https' --proto-redir '=https')

usage() {
    cat <<'USAGE'
Usage: install.sh [options]

Downloads and installs Canopy.app from https://github.com/Meraj-08/canopy/releases.

Options:
  --version <tag>       Install a specific release tag (e.g. v0.1.0). Default: latest.
  --install-dir <dir>   Writable destination folder (default: ~/Applications). No sudo is used.
  --team-id <id>        Trusted public Canopy Developer ID team (required on first install).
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
        --team-id)
            [[ "${2:-}" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid Developer ID team." >&2; exit 2; }
            EXPECTED_TEAM="$2"
            shift 2
            ;;
        --after-quit)
            [[ "${2:-}" =~ ^[1-9][0-9]{0,9}$ ]] || exit 2
            QUIT_PID="$2"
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

if [[ -z "$TEST_BASE_URL" ]]; then
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Canopy installer supports macOS only." >&2
    exit 1
fi

# Validate optional offline test base URL: strictly loopback HTTP only.
if [[ -n "$TEST_BASE_URL" ]]; then
    case "$TEST_BASE_URL" in
        http://127.0.0.1:*|http://localhost:*)
            [[ "$TEST_BASE_URL" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/?$ ]] || exit 2
            TEST_ARCH="${CANOPY_INSTALL_TEST_ARCH:-}"
            HDIUTIL_BIN="${CANOPY_INSTALL_TEST_HDIUTIL:-$HDIUTIL_BIN}"
            PGREP_BIN="${CANOPY_INSTALL_TEST_PGREP:-$PGREP_BIN}"
            CURL_BIN="${CANOPY_INSTALL_TEST_CURL:-$CURL_BIN}"
            SYSCTL_BIN="${CANOPY_INSTALL_TEST_SYSCTL:-$SYSCTL_BIN}"
            validate_tool_override "CANOPY_INSTALL_TEST_HDIUTIL" "$HDIUTIL_BIN"
            validate_tool_override "CANOPY_INSTALL_TEST_PGREP" "$PGREP_BIN"
            validate_tool_override "CANOPY_INSTALL_TEST_CURL" "$CURL_BIN"
            validate_tool_override "CANOPY_INSTALL_TEST_SYSCTL" "$SYSCTL_BIN"
            CODESIGN_BIN="${CANOPY_INSTALL_TEST_CODESIGN:-/usr/bin/codesign}"
            SPCTL_BIN="${CANOPY_INSTALL_TEST_SPCTL:-/usr/sbin/spctl}"
            validate_tool_override "CANOPY_INSTALL_TEST_SPCTL" "$SPCTL_BIN"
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
    elif [[ $? != 1 ]]; then
        echo "Cannot verify that Canopy has quit." >&2
        exit 1
    fi
    # The sealed script itself can appear in bash -c's command line.
    if "$PGREP_BIN" -f '[c]anopy_brain' >/dev/null 2>&1; then
        echo "Canopy's background helper is still running. Quit Canopy first, then run this installer again." >&2
        exit 1
    elif [[ $? != 1 ]]; then
        echo "Cannot verify that the helper has quit." >&2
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

# A checksum from the same feed is only corruption detection. Verify the Apple
# Developer ID chain and the independently trusted team on the *image* before
# mounting, then on the staged and installed code (including nested binaries).
verify_signature() {
    local path="$1" identifier="$2"
    local policy="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
    policy+=" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    policy+=" and certificate leaf[subject.OU] = \"$EXPECTED_TEAM\" and identifier \"$identifier\""
    "$CODESIGN_BIN" --verify --deep --strict -R "=$policy" "$path" >/dev/null 2>&1 || {
        echo "Error: $path lacks a valid strict code signature from the expected Developer ID team." >&2
        return 1
    }
}

inspect_app() {
    local app="$1" plist="$1/Contents/Info.plist" requirement
    if [[ ! -d "$app" || -L "$app" || -L "$app/Contents" || -L "$plist" || ! -f "$plist" ||
          -L "$app/Contents/MacOS" || ! -f "$app/Contents/MacOS/Canopy" || ! -x "$app/Contents/MacOS/Canopy" || -L "$app/Contents/MacOS/Canopy" ||
          "$(/usr/bin/plutil -extract CFBundleExecutable raw -o - "$plist")" != Canopy ||
          "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$plist")" != "$EXPECTED_BUNDLE_ID" ]]; then
        echo "Error: Unexpected Canopy bundle identifier, executable or layout." >&2
        return 1
    fi
    verify_signature "$app" "$EXPECTED_BUNDLE_ID" || return 1
    requirement="$("$CODESIGN_BIN" -dr - "$app" 2>&1)" || return 1
    SIGN_REQUIREMENT="$(sed -n 's/^designated => //p' <<< "$requirement")"
    [[ -n "$SIGN_REQUIREMENT" ]] || { echo "Missing designated requirement." >&2; return 1; }
    VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$plist")" || return 1
    BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$plist")" || return 1
    [[ "$BUILD" =~ ^[1-9][0-9]{0,14}$ ]] || { echo "Invalid bundle build number." >&2; return 1; }
}

check_compatibility() {
    local app="$1" minimum host
    # file is part of macOS. lipo would require developer tools.
    if ! file -b "$app/Contents/MacOS/Canopy" | grep -Eq "Mach-O .*executable .*$HOST_ARCH([ ,]|$)"; then
        echo "The Canopy executable does not support $HOST_ARCH." >&2
        exit 1
    fi
    minimum="$(/usr/bin/plutil -extract LSMinimumSystemVersion raw -o - "$app/Contents/Info.plist")"
    host="$(sw_vers -productVersion)"
    if [[ ! "$minimum" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] ||
        ! awk -v host="$host" -v minimum="$minimum" 'BEGIN {
            split(host, h, /[.]/); split(minimum, m, /[.]/)
            for (i=1; i<=3; i++) {
                if (h[i]+0 > m[i]+0) exit 0
                if (h[i]+0 < m[i]+0) exit 1
            }
        }'; then
        echo "This release requires macOS $minimum." >&2
        exit 1
    fi
}

# Compare decimal components without octal interpretation or floating point rounding.
check_version() {
    /usr/bin/osascript -l JavaScript - "$1" "$2" <<'JXA'
function run(argv) {
  function parse(v) {
    var m = /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\.(0|[1-9][0-9]*))?(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(v);
    if (!m) throw Error("Invalid bundle version.");
    var pre = m[4] ? m[4].split(".") : [];
    if (pre.some(function(p) { return /^0[0-9]+$/.test(p); })) throw Error("Invalid prerelease.");
    return [m[1], m[2], m[3] || "0"].concat(pre);
  }
  var next = parse(argv[0]);
  if (!argv[1]) return;
  var old = parse(argv[1]);
  for (var i = 0; i < Math.max(next.length, old.length); ++i) {
    var a = next[i], b = old[i];
    if (a === b) continue;
    if (!a || !b) {
      if (i === 3 ? !a : !b) return;
    } else {
      var n = /^[0-9]+$/.test(a), o = /^[0-9]+$/.test(b);
      if (n !== o ? o : n && a.length !== b.length ? a.length > b.length : a > b) return;
    }
    break;
  }
  throw Error("Refusing downgrade or same version.");
}
JXA
}

# Atomic same-volume swap (RENAME_SWAP) keeps a complete old bundle until
# post-install verification passes. RENAME_EXCL never clobbers a racing install.
rename_bundle() {
    /usr/bin/osascript -l JavaScript - "$1" "$2" "$3" <<'JXA'
ObjC.import("Foundation");
ObjC.bindFunction("renamex_np", ["int", ["char *", "char *", "unsigned int"]]);
function run(argv) {
  if ($.renamex_np(argv[0], argv[1], Number(argv[2])) !== 0) throw Error("Atomic rename failed.");
}
JXA
}

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/canopy-install.XXXXXX")"
ATTACHED_MNT=""
STAGE=""
DEST="$INSTALL_DIR/Canopy.app"
OLD_VERSION=""
OLD_BUILD=""
OLD_REQUIREMENT=""
LOCK=""
SWAPPED=0
cleanup() {
    local exit_code=$?
    trap - EXIT
    trap '' INT TERM HUP
    if [[ "$SWAPPED" == 1 ]]; then
        if [[ -n "$OLD_VERSION" ]]; then
            rename_bundle "$STAGE/Canopy.app" "$DEST" 2 || {
                echo "Rollback failed. Recover the previous app from $STAGE/Canopy.app." >&2
                STAGE=""
            }
        else
            rename_bundle "$DEST" "$STAGE/Canopy.app" 4 || STAGE=""
        fi
    fi
    if [[ -n "$ATTACHED_MNT" ]]; then
        "$HDIUTIL_BIN" detach "$ATTACHED_MNT" -quiet >/dev/null 2>&1 ||
            "$HDIUTIL_BIN" detach "$ATTACHED_MNT" -force -quiet >/dev/null 2>&1 ||
            { echo "Could not detach $ATTACHED_MNT." >&2; TMP_WORK=""; }
    fi
    if [[ -n "$STAGE" ]]; then rm -rf "$STAGE"; fi
    if [[ -n "$LOCK" ]]; then rmdir "$LOCK"; fi
    if [[ -n "$TMP_WORK" ]]; then rm -rf "$TMP_WORK"; fi
    exit "$exit_code"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

if [[ "$DRY_RUN" -eq 0 ]]; then
    if [[ -n "$QUIT_PID" ]]; then
        [[ "$TARGET_VERSION" != latest && -d "$DEST" && -n "$EXPECTED_TEAM" ]] || exit 1
        for ((i=0; i<60; i++)); do
            kill -0 "$QUIT_PID" 2>/dev/null || break
            sleep 0.5
        done
        if kill -0 "$QUIT_PID" 2>/dev/null; then echo "Canopy did not quit." >&2; exit 1; fi
    fi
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
HTTP_CODE="$("$CURL_BIN" -q -sS -g "${PROTO_ARGS[@]}" --max-filesize 1048576 --connect-timeout 15 --max-time 60 \
    -H "Accept: application/vnd.github+json" \
    -o "$META_FILE" -w '%{http_code}' "$RELEASE_API_URL" || echo failed)"

if [[ "$HTTP_CODE" == "404" ]]; then
    if [[ "$TARGET_VERSION" == "latest" ]]; then
        echo "No published Canopy release exists yet at https://github.com/${REPO}/releases." >&2
    else
        echo "Release '${TARGET_VERSION}' was not found at https://github.com/${REPO}/releases." >&2
    fi
    echo "To build from source instead, follow docs/setup.md." >&2
    exit 1
fi

if [[ "$HTTP_CODE" != 200 ]]; then
    echo "Failed to check Canopy releases (HTTP ${HTTP_CODE:-error}). Check your internet connection and try again." >&2
    exit 1
fi

# Parse release metadata using built-in macOS JXA (no Xcode/CLT python3 stub required).
PARSED_FILE="$TMP_WORK/parsed.tsv"
if ! /usr/bin/osascript -l JavaScript - "$META_FILE" "$HOST_ARCH" "$DOWNLOAD_PREFIX" "$TARGET_VERSION" "$QUIT_PID" > "$PARSED_FILE" <<'JXA'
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
  var tag = data.tag_name, target = argv[3];
  var stableOnly = target === "latest" || !!argv[4];
  if (data.draft !== false || typeof data.prerelease !== "boolean" ||
      typeof tag !== "string" || !/^v[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$/.test(tag) ||
      (target !== "latest" && tag !== target) ||
      (stableOnly && (data.prerelease || tag.split("+")[0].indexOf("-") !== -1))) {
    throw Error("Invalid, unpublished, prerelease or mismatched release tag.");
  }
  if (!Array.isArray(data.assets)) throw Error("Missing release assets.");
  var matches = {}, checksumsAsset, stem = "Canopy-" + tag.slice(1) + "-";
  data.assets.forEach(function(asset) {
    var name = asset.name;
    if (typeof name !== "string" || !/^[a-zA-Z0-9_.+-]+$/.test(name)) throw Error("Unsafe asset name.");
    var url = allowedPrefix + tag + "/" + name;
    if (asset.browser_download_url !== url && asset.browser_download_url !== url.replace(/\+/g,"%2B")) {
      throw Error("Refusing download URL outside Canopy releases or mismatched tag.");
    }
    if (name === "SHA256SUMS") {
      if (checksumsAsset) throw Error("Duplicate SHA256SUMS.");
      checksumsAsset = { name: name, url: url };
    }
    [hostArch, "universal"].forEach(function(arch) {
      if (name !== stem + arch + ".dmg") return;
      if (matches[arch]) throw Error("Multiple Canopy DMGs matched " + arch);
      matches[arch] = { name: name, url: url };
    });
  });
  if (!checksumsAsset) throw Error("Missing SHA256SUMS.");
  var selected = matches[hostArch] || matches.universal;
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

if [[ -L "$DEST" ]]; then echo "Refusing a symlink destination." >&2; exit 1; fi
if [[ -e "$DEST" ]]; then
    if [[ -z "$EXPECTED_TEAM" ]]; then
        info="$("$CODESIGN_BIN" -dv --verbose=4 "$DEST" 2>&1)"
        EXPECTED_TEAM="$(sed -n 's/^TeamIdentifier=//p' <<< "$info")"
    fi
    [[ "$EXPECTED_TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "Missing trusted Developer ID installation." >&2; exit 1; }
    inspect_app "$DEST"
    OLD_VERSION="$VERSION"
    OLD_BUILD="$BUILD"
    OLD_REQUIREMENT="$SIGN_REQUIREMENT"
elif [[ -z "$EXPECTED_TEAM" || -n "$QUIT_PID" ]]; then
    echo "First install needs --team-id from a trusted source independent of this release." >&2
    exit 1
fi
check_version "${TAG#v}" "$OLD_VERSION"

# No .curlrc, cookies or credentials. Check a GitHub asset redirect before
# following it and never follow redirects from the loopback fixture.
download() {
    local url="$1" dest="$2" limit="$3" reply redirect
    reply="$("$CURL_BIN" -q -gsS "${PROTO_ARGS[@]}" --max-filesize "$limit" --connect-timeout 15 --max-time 600 \
        -o "$dest" -w '%{http_code} %{redirect_url}' "$url")" || return 1
    if [[ "$reply" == "200 " ]]; then return 0; fi
    redirect="${reply#* }"
    [[ -z "$TEST_BASE_URL" && "$reply" == 3??\ * && "$redirect" == https://release-assets.githubusercontent.com/* ]] || return 1
    reply="$("$CURL_BIN" -q -gsS "${PROTO_ARGS[@]}" --max-filesize "$limit" --connect-timeout 15 --max-time 600 \
        -o "$dest" -w '%{http_code}' "$redirect")" || return 1
    [[ "$reply" == 200 ]]
}

echo "Found Canopy ${TAG} (${DMG_NAME})."
echo "Downloading checksum file ${SUM_NAME}..."
SUM_PATH="$TMP_WORK/$SUM_NAME"
if ! download "$SUM_URL" "$SUM_PATH" 1048576; then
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
if ! download "$DMG_URL" "$DMG_PATH" 2147483648; then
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

verify_signature "$DMG_PATH" "$EXPECTED_BUNDLE_ID.dmg"
MOUNT_DIR="$TMP_WORK/mnt"
mkdir "$MOUNT_DIR"
"$HDIUTIL_BIN" attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_DIR" -quiet
ATTACHED_MNT="$MOUNT_DIR"
if [[ ! -d "$MOUNT_DIR/Canopy.app" || -L "$MOUNT_DIR/Canopy.app" ]]; then
    echo "Missing Canopy.app in disk image." >&2
    exit 1
fi

mkdir -p "$INSTALL_DIR"
if ! mkdir "$INSTALL_DIR/.canopy-install.lock"; then
    echo "Another installer may be active. Check .canopy-install.lock." >&2
    exit 1
fi
LOCK="$INSTALL_DIR/.canopy-install.lock"
STAGE="$(mktemp -d "$INSTALL_DIR/.canopy-stage.XXXXXX")"
cp -R "$MOUNT_DIR/Canopy.app" "$STAGE/Canopy.app"
inspect_app "$STAGE/Canopy.app"
check_compatibility "$STAGE/Canopy.app"
if [[ "$VERSION" != "${TAG#v}" ]]; then echo "Signed bundle version does not match release tag." >&2; exit 1; fi
NEW_BUILD="$BUILD"
NEW_REQUIREMENT="$SIGN_REQUIREMENT"
if ! "$SPCTL_BIN" --assess --type execute "$STAGE/Canopy.app"; then
    echo "macOS did not accept this release." >&2
    exit 1
fi
mode=4
if [[ -n "$OLD_VERSION" ]]; then
    inspect_app "$DEST"
    if [[ "$OLD_VERSION" != "$VERSION" || "$OLD_BUILD" != "$BUILD" || "$OLD_REQUIREMENT" != "$SIGN_REQUIREMENT" ]]; then
        echo "Installation changed during download." >&2
        exit 1
    fi
    if [[ "$NEW_REQUIREMENT" != "$OLD_REQUIREMENT" ]]; then
        echo "Refusing a different Developer ID designated requirement to preserve permission grants." >&2
        exit 1
    fi
    if (( NEW_BUILD <= OLD_BUILD )); then echo "Refusing build number downgrade or replay." >&2; exit 1; fi
    echo "Upgrade identity verified (Developer ID team $EXPECTED_TEAM)."
    mode=2
fi

check_not_running
# Do not interrupt between the kernel operation and recording its outcome.
trap '' INT TERM HUP
rename_bundle "$STAGE/Canopy.app" "$DEST" "$mode"
SWAPPED=1
trap 'exit 1' INT TERM HUP
inspect_app "$DEST"
if [[ "$VERSION" != "${TAG#v}" || "$BUILD" != "$NEW_BUILD" || "$SIGN_REQUIREMENT" != "$NEW_REQUIREMENT" ]]; then
    echo "Installed copy changed. Rolling back." >&2
    exit 1
fi
SWAPPED=0
echo "Installed Canopy ${TAG} at ${DEST}"
echo "Your settings, history, and login Keychain items were kept."
