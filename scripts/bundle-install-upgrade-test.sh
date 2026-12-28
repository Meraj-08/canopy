#!/bin/bash
set -euo pipefail

# Repeatable isolated clean-install, upgrade, and environment-check suite.
# Runs strictly inside a private mktemp -d directory with separate HOME,
# separate Applications folder, and separate UserDefaults/history files.
# Never installs to /Applications, never opens Canopy.app, never touches
# host ~/Library or Keychain, and never calls the network.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
STAGE_SCRIPT="$SCRIPT_DIR/bundle-stage-runtime.sh"
BUNDLE_SCRIPT="$SCRIPT_DIR/bundle.sh"
DMG_SCRIPT="$SCRIPT_DIR/dmg.sh"
DOCTOR_SCRIPT="$SCRIPT_DIR/canopy-doctor.py"

WITH_SWIFT_TESTS=0
WITH_SWIFT_PROBE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-swift-tests) WITH_SWIFT_TESTS=1; WITH_SWIFT_PROBE=1; shift ;;
        --with-swift-probe) WITH_SWIFT_PROBE=1; shift ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/bundle-install-upgrade-test.sh [--with-swift-probe] [--with-swift-tests]

Runs repeatable offline checks in a private temporary folder for:
  1. Clean DMG install into a temporary Applications folder and isolated HOME
  2. Upgrade from an older build (settings, history, and permissions kept; onboarding not shown again)
  3. Isolated installed-brain readiness & doctor checks
  4. Clear error messages for missing bundled parts, wrong processor type, low disk, and offline mode

Options:
  --with-swift-probe   Run the compiled Swift persistence probe even when on battery power.
  --with-swift-tests   Run the Swift persistence probe and focused Swift tests (OnboardingStateTests,
                       ConversationStoreTests, BrainProcessReadinessTests) serially under the shared lock.
USAGE
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/canopy-install-upgrade.XXXXXX")"
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

PASS=0
FAIL=0

assert_ok() {
    local label="$1"
    shift
    local output
    if output="$("$@" 2>&1)"; then
        echo "[PASS] $label"
        PASS=$((PASS + 1))
    else
        echo "[FAIL] $label (expected exit 0)"
        printf '%s\n' "$output" >&2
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

swift_locked() {
    local cwd="$1"
    shift
    "$BRAIN_PY" - "$cwd" "$@" <<'PY'
import fcntl
import subprocess
import sys

cwd, command = sys.argv[1], sys.argv[2:]
commands = [[]]
for arg in command:
    if arg == "--canopy-next-command--":
        commands.append([])
    else:
        commands[-1].append(arg)
if any(not item for item in commands):
    raise SystemExit("empty command in locked Swift build")
with open("/tmp/canopy-wave-swift.lock", "a+b") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        for item in commands:
            result = subprocess.run(item, cwd=cwd)
            if result.returncode:
                raise SystemExit(result.returncode)
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
PY
}

find_python_with_deps() {
    local candidates=()
    if [[ -n "${CANOPY_TEST_BRAIN_PYTHON:-}" ]]; then
        candidates+=("$CANOPY_TEST_BRAIN_PYTHON")
    fi
    candidates+=("$REPO_ROOT/.venv/bin/python3")
    local common_git=""
    common_git="$(git -C "$REPO_ROOT" rev-parse --git-common-dir 2>/dev/null || true)"
    if [[ -n "$common_git" && "$common_git" != ".git" ]]; then
        candidates+=("$(cd "$REPO_ROOT" && cd "$common_git/.." && pwd)/.venv/bin/python3")
    fi
    local sys_py=""
    for sys_py in python3 python3.11 python3.12 python3.13; do
        if command -v "$sys_py" >/dev/null 2>&1; then
            candidates+=("$(command -v "$sys_py")")
        fi
    done
    local c=""
    for c in "${candidates[@]}"; do
        if [[ -x "$c" ]] && "$c" -c 'import httpx, websockets' >/dev/null 2>&1; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    return 1
}

BRAIN_PY="$(find_python_with_deps || true)"
if [[ -z "$BRAIN_PY" ]]; then
    echo "No Python 3.11+ interpreter with httpx and websockets found for isolated brain/doctor checks." >&2
    exit 1
fi

build_staged_bundle() {
    local out_dir="$1"
    local short_ver="$2"
    local build_ver="$3"
    local app="$out_dir/Canopy.app"
    rm -rf "$out_dir"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cat > "$app/Contents/MacOS/Canopy" <<'SH'
#!/bin/sh
exit 0
SH
    chmod +x "$app/Contents/MacOS/Canopy"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Canopy</string>
<key>CFBundleIdentifier</key><string>dev.canopy.Canopy</string>
<key>CFBundleName</key><string>Canopy</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build_ver</string>
<key>CFBundleShortVersionString</key><string>$short_ver</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>CFBundleIconFile</key><string>Canopy.icns</string>
<key>NSMicrophoneUsageDescription</key><string>Record a voice command when you start voice input.</string>
<key>NSScreenCaptureUsageDescription</key><string>Capture a selected window only when window sharing is on.</string>
<key>NSCameraUsageDescription</key><string>Optional camera check.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Transcribe speech using Apple Speech.</string>
</dict></plist>
PLIST
    cp "$REPO_ROOT/Resources/hindi.gbnf" "$app/Contents/Resources/hindi.gbnf"
    cp "$REPO_ROOT/Resources/ThirdPartyNotices.txt" "$app/Contents/Resources/ThirdPartyNotices.txt"
    printf 'icns' > "$app/Contents/Resources/Canopy.icns"

    # Provide a local Python 3.11+ wrapper inside a mock relocatable runtime for offline packaging checks.
    local mock_py="$TMP_ROOT/mock-python-$build_ver"
    rm -rf "$mock_py"
    mkdir -p "$mock_py/bin" "$mock_py/lib"
    cat > "$mock_py/bin/python3" <<PYWRAP
#!/bin/sh
exec "$BRAIN_PY" "\$@"
PYWRAP
    chmod +x "$mock_py/bin/python3"

    "$STAGE_SCRIPT" \
        --repo-root "$REPO_ROOT" \
        --dest "$app/Contents/Resources" \
        --python-runtime "$mock_py" \
        --bundle-version "$short_ver" \
        --allow-dev-paths \
        --json >/dev/null
    codesign --force --sign - "$app" >/dev/null 2>&1
}

install_from_dmg() {
    local dmg_path="$1"
    local dest_apps="$2"
    if [[ ! -s "$dmg_path" ]]; then
        echo "[FAIL] cannot install from missing or empty DMG: $dmg_path" >&2
        return 1
    fi
    local mnt="$TMP_ROOT/mnt-install"
    mkdir -p "$mnt" "$dest_apps"
    local attach_out=""
    if ! attach_out="$(/usr/bin/hdiutil attach "$dmg_path" -mountpoint "$mnt" -nobrowse -readonly -noverify 2>&1)"; then
        printf '[FAIL] hdiutil attach failed for %s: %s\n' "$dmg_path" "$attach_out" >&2
        rmdir "$mnt" 2>/dev/null || true
        return 1
    fi
    rm -rf "$dest_apps/Canopy.app"
    ditto "$mnt/Canopy.app" "$dest_apps/Canopy.app"
    local detach_out=""
    if ! detach_out="$(/usr/bin/hdiutil detach "$mnt" 2>&1)"; then
        printf '[FAIL] hdiutil detach failed for %s: %s\n' "$mnt" "$detach_out" >&2
        return 1
    fi
    rmdir "$mnt"
}

# 1. Clean install from DMG into isolated temp Applications + isolated HOME
TMP_HOME="$TMP_ROOT/clean-home"
TMP_APPS="$TMP_ROOT/Applications"
mkdir -p "$TMP_HOME" "$TMP_APPS"

BUILD_1="$TMP_ROOT/build-0.1.0"
build_staged_bundle "$BUILD_1" "0.1.0" "1"
DMG_1="$TMP_ROOT/Canopy-0.1.0-adhoc.dmg"
assert_ok "package v0.1.0 into ad-hoc DMG" \
    "$DMG_SCRIPT" --bundle-dir "$BUILD_1" --output "$DMG_1" --mode ad-hoc --allow-dev-paths --json
if [[ ! -s "$DMG_1" ]]; then
    echo "Install & upgrade offline tests: $PASS passed, $FAIL failed"
    exit 1
fi

install_from_dmg "$DMG_1" "$TMP_APPS"
assert_ok "clean install exists in temporary Applications folder" test -d "$TMP_APPS/Canopy.app"
assert_ok "installed v0.1.0 passes bundle verification" \
    "$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_APPS" \
    --verify-only --optional-fieldnotes --verify-manifest --check-notary --allow-dev-paths --json

READINESS_FILE="$TMP_HOME/Library/Application Support/Canopy/readiness.json"
CLEAN_DOC_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$TMP_APPS/Canopy.app" \
    --json || true)"
assert_ok "clean install doctor reports missing pre-launch readiness and healthy bundle/env" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["network_calls_made"] is False
assert d["credentials_accessed"] is False
assert d["app_status"] == "missing", d["app_status"]
env_by_id = {c["id"]: c["status"] for c in d["environment_checks"]}
assert env_by_id["bundled_parts"] == "ready", env_by_id
assert env_by_id["offline_mode"] == "ready", env_by_id
assert env_by_id["disk_space"] in ("ready", "warning"), env_by_id
' "$CLEAN_DOC_JSON"

PREFS_PLIST="$TMP_HOME/Library/Preferences/dev.canopy.Canopy.plist"
assert_ok "clean install has no prior onboarding preference or history on disk" \
    test ! -e "$PREFS_PLIST" -a ! -e "$TMP_HOME/Library/Application Support/Canopy/Conversations/history.json"

# 2. Isolated brain execution check using installed bundle resources + temp HOME
INSTALLED_BRAIN_SRC="$TMP_APPS/Canopy.app/Contents/Resources/brain/src"
BRAIN_DOC_JSON="$(HOME="$TMP_HOME" PYTHONPATH="$INSTALLED_BRAIN_SRC" PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1 \
    "$TMP_APPS/Canopy.app/Contents/Resources/python/bin/python3" -m canopy_brain.cli doctor --app-bundle "$TMP_APPS/Canopy.app" --json)"
assert_ok "installed staged brain runs in isolated HOME without touching host ~/Library" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["network_calls_made"] is False
assert d["credentials_accessed"] is False
by_id = {c["id"]: c["status"] for c in d["checks"]}
assert by_id["bundle_layout"] == "ready", by_id
assert by_id["dependencies"] == "ready", by_id
' "$BRAIN_DOC_JSON"

# 3. Seed older build settings, history, receipts, and permissions, then upgrade to v0.2.0
mkdir -p "$TMP_HOME/Library/Preferences"
mkdir -p -m 0700 \
    "$TMP_HOME/Library/Application Support/Canopy/Conversations" \
    "$TMP_HOME/Library/Application Support/Canopy/RunHistory"

"$BRAIN_PY" - "$PREFS_PLIST" "$READINESS_FILE" "$TMP_HOME" <<'PY'
import json, plistlib, sys
from datetime import datetime, timezone
from pathlib import Path

plist_path = Path(sys.argv[1])
readiness_path = Path(sys.argv[2])
home_dir = Path(sys.argv[3])

onboarding_payload = json.dumps({
    "version": 1,
    "state": {"step": 4, "ending": "finished", "returnsOnce": False},
}).encode("utf-8")

prefs = {
    "canopy.onboarding.v1": onboarding_payload,
    "canopy.setup.completed": True,
    "canopy.localOnly": True,
    "canopy.preferredPlannerModel": "ollama:qwen2.5",
    "canopy.permissionSignatures": {"accessibility": "granted"},
}
with plist_path.open("wb") as fh:
    plistlib.dump(prefs, fh)

history_path = home_dir / "Library/Application Support/Canopy/Conversations/history.json"
history_path.write_text(json.dumps({
    "version": 1,
    "conversations": [{
        "id": "11111111-1111-1111-1111-111111111111",
        "title": "First verified task",
        "createdAt": 1798000000.0,
        "updatedAt": 1798000010.0,
        "entries": [{
            "id": "22222222-2222-2222-2222-222222222222",
            "requestID": "33333333-3333-3333-3333-333333333333",
            "goal": "Open TextEdit, create a new blank document, and type Canopy test",
            "createdAt": 1798000000.0,
            "updatedAt": 1798000010.0,
            "reply": "Done.",
            "status": "completed",
            "target": "TextEdit",
            "mode": "act",
            "steps": [{"id": "s1", "summary": "Typed Canopy test", "verification": "verified", "timestamp": 1798000010.0}],
        }],
    }],
    "selectedID": "11111111-1111-1111-1111-111111111111",
}), encoding="utf-8")
history_path.chmod(0o600)

receipts_path = home_dir / "Library/Application Support/Canopy/RunHistory/receipts.json"
receipts_path.write_text(json.dumps({"version": 1, "records": []}), encoding="utf-8")
receipts_path.chmod(0o600)

now_iso = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
readiness_path.write_text(json.dumps({
    "schema_version": 1,
    "privacy": "allowlist_only",
    "source": "app",
    "updated_at": now_iso,
    "pid": 4242,
    "bundle_identifier": "dev.canopy.Canopy",
    "app_version": "0.1.0",
    "integration": "canopy_uses_planner",
    "mode": "background",
    "task_state": "idle",
    "connection": "connected",
    "planner_recipient": "local_runtime",
    "planner_fallback_recipient": None,
    "stt_recipient": "unavailable",
    "microphone_capture": "off",
    "window_capture": "off",
    "app_target": "unknown",
    "permissions": {
        "accessibility": True,
        "screen_recording": True,
        "microphone": False,
        "input_monitoring": False,
        "camera": False,
    },
    "local_only": True,
    "drive_consent": False,
    "shortcut": {"preferred": "controlSpace", "active": "controlSpace", "status": "active"},
    "unresolved_effects": 0,
    "issues": [],
}), encoding="utf-8")
readiness_path.chmod(0o600)
PY

HISTORY_FILE="$TMP_HOME/Library/Application Support/Canopy/Conversations/history.json"
RECEIPTS_FILE="$TMP_HOME/Library/Application Support/Canopy/RunHistory/receipts.json"
PREFS_SHA_BEFORE="$(shasum -a 256 "$PREFS_PLIST" | awk '{print $1}')"
HIST_SHA_BEFORE="$(shasum -a 256 "$HISTORY_FILE" | awk '{print $1}')"
RCPT_SHA_BEFORE="$(shasum -a 256 "$RECEIPTS_FILE" | awk '{print $1}')"

BUILD_2="$TMP_ROOT/build-0.2.0"
build_staged_bundle "$BUILD_2" "0.2.0" "2"
DMG_2="$TMP_ROOT/Canopy-0.2.0-adhoc.dmg"
assert_ok "package v0.2.0 into ad-hoc DMG" \
    "$DMG_SCRIPT" --bundle-dir "$BUILD_2" --output "$DMG_2" --mode ad-hoc --allow-dev-paths --json
if [[ ! -s "$DMG_2" ]]; then
    echo "Install & upgrade offline tests: $PASS passed, $FAIL failed"
    exit 1
fi
install_from_dmg "$DMG_2" "$TMP_APPS"

UPG_BUNDLE_JSON="$("$BUNDLE_SCRIPT" --repo-root "$REPO_ROOT" --bundle-dir "$TMP_APPS" \
    --verify-only --optional-fieldnotes --verify-manifest --check-notary --allow-dev-paths --json)"
assert_ok "upgraded v0.2.0 passes verification and reports ad-hoc TCC caveat honestly" \
    "$BRAIN_PY" -c '
import json, plistlib, sys
from pathlib import Path
d = json.loads(sys.argv[1])
assert d["counts"]["fail"] == 0, d
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["bundle_version_Canopy"]["status"] == "pass"
assert "0.2.0" in by_id["bundle_version_Canopy"]["message"]
assert by_id["signing_identity_Canopy"]["status"] == "warn"
assert "TCC" in by_id["signing_identity_Canopy"]["message"]
' "$UPG_BUNDLE_JSON"

PREFS_SHA_AFTER="$(shasum -a 256 "$PREFS_PLIST" | awk '{print $1}')"
HIST_SHA_AFTER="$(shasum -a 256 "$HISTORY_FILE" | awk '{print $1}')"
RCPT_SHA_AFTER="$(shasum -a 256 "$RECEIPTS_FILE" | awk '{print $1}')"

assert_ok "upgrade preserves settings plist and onboarding finished state" \
    "$BRAIN_PY" -c '
import json, plistlib, sys
from pathlib import Path
assert sys.argv[1] == sys.argv[2], "settings plist changed during bundle upgrade"
prefs = plistlib.loads(Path(sys.argv[3]).read_bytes())
ob = json.loads(prefs["canopy.onboarding.v1"].decode("utf-8"))
assert ob["state"]["ending"] == "finished", ob
assert prefs["canopy.localOnly"] is True
assert prefs["canopy.preferredPlannerModel"] == "ollama:qwen2.5"
' "$PREFS_SHA_BEFORE" "$PREFS_SHA_AFTER" "$PREFS_PLIST"

assert_ok "upgrade preserves history and receipts intact with 0600 permissions" \
    "$BRAIN_PY" -c '
import os, stat, sys
from pathlib import Path
assert sys.argv[1] == sys.argv[2], "history changed"
assert sys.argv[3] == sys.argv[4], "receipts changed"
for p in (Path(sys.argv[5]), Path(sys.argv[6])):
    assert (stat.S_IMODE(p.stat().st_mode)) == 0o600
' "$HIST_SHA_BEFORE" "$HIST_SHA_AFTER" "$RCPT_SHA_BEFORE" "$RCPT_SHA_AFTER" "$HISTORY_FILE" "$RECEIPTS_FILE"

UPG_DOC_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$TMP_APPS/Canopy.app" \
    --json)"
assert_ok "doctor parses seeded readiness snapshot permissions after upgrade (live TCC verified in clean-Mac checklist)" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["app_status"] == "ready", d
perms = d["app_readiness"]["permissions"]
assert perms["accessibility"] is True
assert perms["screen_recording"] is True
' "$UPG_DOC_JSON"

# 3b. Exercise the app'\''s actual Swift persistence, first-task, and launch-decision code.
RUN_SWIFT_PROBE=1
if pmset -g batt 2>/dev/null | grep -q "Battery Power" && [[ "$WITH_SWIFT_PROBE" -eq 0 ]]; then
    RUN_SWIFT_PROBE=0
    echo "[SKIP] Swift persistence probe paused on battery power (re-run on AC power or pass --with-swift-probe)."
fi
if [[ "$RUN_SWIFT_PROBE" -eq 1 ]] && command -v swiftc >/dev/null 2>&1; then
    PROBE_SRC="$TMP_ROOT/PersistenceProbe.swift"
    PROBE_BIN="$TMP_ROOT/canopy-persistence-probe"
    cat > "$PROBE_SRC" <<'SWIFT'
import CanopyBrainClient
import CanopyEngine
import Foundation

private final class ProbeDefaults: UserDefaults, @unchecked Sendable {
    var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { values[key] }
    override func dictionaryRepresentation() -> [String: Any] { values }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func double(forKey key: String) -> Double { values[key] as? Double ?? 0 }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }
}

@main
struct PersistenceProbe {
    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("PersistenceProbe failed: \(message)\n".utf8))
        exit(1)
    }

    static func loadPlistIntoVolatileDefaults(plistPath: String, suiteName: String) -> UserDefaults {
        guard let defaults = ProbeDefaults(suiteName: suiteName) else {
            fail("could not create isolated UserDefaults suite")
        }
        if FileManager.default.fileExists(atPath: plistPath) {
            guard let data = FileManager.default.contents(atPath: plistPath),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                fail("could not decode seeded plist at \(plistPath)")
            }
            defaults.values = dict
        }
        return defaults
    }

    @MainActor
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 4 else {
            fail("usage: canopy-persistence-probe <clean|upgraded> <plist-path> <history-path>")
        }
        let mode = args[1]
        let plistPath = args[2]
        let historyPath = args[3]
        let prefix = ProcessInfo.processInfo.environment["CANOPY_PROBE_SUITE_PREFIX"] ?? "canopy.install.upgrade.probe"
        let suiteName = "\(prefix).\(UUID().uuidString)"
        let defaults = loadPlistIntoVolatileDefaults(plistPath: plistPath, suiteName: suiteName)

        let unexpectedPlist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist").path
        guard !FileManager.default.fileExists(atPath: unexpectedPlist) else {
            fail("probe wrote unexpected persistent plist at \(unexpectedPlist)")
        }

        let historyURL = URL(fileURLWithPath: historyPath)
        let hasPriorData = FileManager.default.fileExists(atPath: historyURL.deletingLastPathComponent().deletingLastPathComponent().path)
        let preferences = Preferences(defaults: defaults, hasPriorData: hasPriorData)
        let onboardingStore = OnboardingStore(defaults: defaults)
        let shouldPresent = onboardingStore.placeAtLaunch(preferences: preferences) != nil
        let loadedOnboarding = onboardingStore.load()
        let cleanArchive = mode == "clean"
            ? ReceiptArchive(directory: historyURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("clean-run-history"))
            : nil
        let conversationStore = ConversationStore(fileURL: historyURL, archive: cleanArchive)

        switch mode {
        case "clean":
            guard shouldPresent else { fail("clean install should present onboarding") }
            guard loadedOnboarding == .nothing else { fail("clean install onboarding store should be empty") }
            guard OnboardingState().opensAtLaunch else { fail("fresh OnboardingState should open at launch") }
            guard conversationStore.storageError == nil, conversationStore.conversations.isEmpty else {
                fail("clean install history should be empty without errors (storageError=\(conversationStore.storageError ?? "nil"))")
            }
            guard let turn = ConversationTurn(store: conversationStore, requestID: UUID(),
                                               goal: "Create the first verified task",
                                               target: "TextEdit", mode: .background, typed: true) else {
                fail("clean install could not admit its first task")
            }
            turn.record(id: "first-task", kind: "set_value", verified: true, certainty: .observedEffect)
            turn.receiveReply("Done.")
            turn.finish(.completed, summary: "Done.")
            conversationStore.close()
            let reopened = ConversationStore(fileURL: historyURL, archive: cleanArchive)
            guard reopened.storageError == nil,
                  let first = reopened.conversations.first?.entries.first,
                  first.goal == "Create the first verified task",
                  reopened.selectedMemory.first?.entryID == first.id,
                  first.status == .completed,
                  first.reply == "Done.",
                  first.steps.first?.verification == .verified,
                  first.taskNote?.verifiedCount == 1 else {
                fail("clean install did not persist and reopen its first successful task")
            }
        case "upgraded":
            guard !shouldPresent else { fail("upgraded install must not reopen onboarding") }
            guard case .state(let state) = loadedOnboarding else {
                fail("upgraded install could not load OnboardingStore state")
            }
            guard state.ending == .finished, !state.opensAtLaunch else {
                fail("upgraded OnboardingState did not stay finished/closed at launch")
            }
            guard preferences.value.localOnly,
                  preferences.value.preferredPlannerModel == "ollama:qwen2.5" else {
                fail("upgraded preferences were not preserved")
            }
            guard conversationStore.storageError == nil else {
                fail("upgraded ConversationStore reported storageError: \(conversationStore.storageError ?? "")")
            }
            guard conversationStore.selectedMemory.isEmpty,
                  conversationStore.conversations.count == 1,
                  let entry = conversationStore.conversations.first?.entries.first,
                  entry.goal == "Open TextEdit, create a new blank document, and type Canopy test",
                  entry.status == .completed,
                  entry.steps.first?.verification == .verified,
                  entry.taskNote == nil else {
                fail("upgraded ConversationStore did not preserve seeded task history")
            }
        default:
            fail("unknown mode \(mode)")
        }
    }
}
SWIFT
    CLIENT_SRCS=()
    while IFS= read -r f; do
        CLIENT_SRCS+=("$f")
    done < <(find "$REPO_ROOT/Sources/CanopyBrainClient" -name '*.swift' | sort)
    assert_ok "compile serial Swift persistence and first-task probe" \
        swift_locked "$REPO_ROOT" swiftc -swift-version 6 -package-name Canopy -parse-as-library -whole-module-optimization \
        -emit-module -emit-object -module-name CanopyEngine \
        "$REPO_ROOT"/Sources/CanopyEngine/*.swift \
        -emit-module-path "$TMP_ROOT/CanopyEngine.swiftmodule" \
        -o "$TMP_ROOT/CanopyEngine.o" \
        --canopy-next-command-- \
        swiftc -swift-version 6 -package-name Canopy -parse-as-library -whole-module-optimization \
        -emit-module -emit-object -module-name CanopyBrainClient \
        "${CLIENT_SRCS[@]}" -emit-module-path "$TMP_ROOT/CanopyBrainClient.swiftmodule" \
        -o "$TMP_ROOT/CanopyBrainClient.o" \
        --canopy-next-command-- \
        swiftc -swift-version 6 -package-name Canopy -parse-as-library \
        -I "$TMP_ROOT" "$TMP_ROOT/CanopyEngine.o" "$TMP_ROOT/CanopyBrainClient.o" \
        "$REPO_ROOT/Sources/Canopy/Onboarding/OnboardingState.swift" \
        "$REPO_ROOT/Sources/Canopy/ConversationHistoryFile.swift" \
        "$REPO_ROOT/Sources/Canopy/TaskProgressNote.swift" \
        "$REPO_ROOT/Sources/Canopy/BrainHistory.swift" \
        "$REPO_ROOT/Sources/Canopy/ConversationStore.swift" \
        "$REPO_ROOT/Sources/Canopy/ConversationMemory.swift" \
        "$REPO_ROOT/Sources/Canopy/ConversationTurn.swift" \
        "$REPO_ROOT/Sources/Canopy/AnswerProvenance.swift" \
        "$PROBE_SRC" -o "$PROBE_BIN"
    PROBE_PREFIX="canopy.install.upgrade.probe.$$"
    assert_ok "clean install opens onboarding, starts empty, and persists its first verified task" \
        env HOME="$TMP_HOME" CANOPY_PROBE_SUITE_PREFIX="$PROBE_PREFIX" "$PROBE_BIN" clean "$TMP_ROOT/nonexistent.plist" "$TMP_ROOT/no-history/Conversations/history.json"
    assert_ok "app persistence code loads upgraded settings, keeps onboarding closed, and reads saved history" \
        env HOME="$TMP_HOME" CANOPY_PROBE_SUITE_PREFIX="$PROBE_PREFIX" "$PROBE_BIN" upgraded "$PREFS_PLIST" "$HISTORY_FILE"
    assert_ok "Swift persistence probe creates no persistent suite plist in host or temp Preferences" \
        test -z "$(find "$HOME/Library/Preferences" "$TMP_HOME/Library/Preferences" -maxdepth 1 -name "${PROBE_PREFIX}.*" 2>/dev/null)"
elif [[ "$RUN_SWIFT_PROBE" -eq 1 ]]; then
    echo "[SKIP] Swift persistence probe requires swiftc."
fi

# 4. Clear error messages in canopy-doctor.py for missing bundled parts (core & staged), wrong arch, low disk, offline
BROKEN_APP="$TMP_ROOT/broken-app/Canopy.app"
mkdir -p "$(dirname "$BROKEN_APP")"
cp -R "$TMP_APPS/Canopy.app" "$BROKEN_APP"
rm -f "$BROKEN_APP/Contents/Resources/ThirdPartyNotices.txt"
MISSING_PART_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$BROKEN_APP" \
    --json || true)"
assert_ok "doctor reports missing bundled part clearly" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "blocked", d["status"]
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["bundled_parts"]["status"] == "blocked"
assert "ThirdPartyNotices.txt" in by_id["bundled_parts"]["message"]
' "$MISSING_PART_JSON"

BROKEN_STAGED_PY="$TMP_ROOT/broken-staged-py/Canopy.app"
mkdir -p "$(dirname "$BROKEN_STAGED_PY")"
cp -R "$TMP_APPS/Canopy.app" "$BROKEN_STAGED_PY"
rm -rf "$BROKEN_STAGED_PY/Contents/Resources/python"
MISSING_PY_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$BROKEN_STAGED_PY" \
    --json || true)"
assert_ok "doctor reports missing bundled python3 when runtime-manifest declares bundled python" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "blocked", d["status"]
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["bundled_parts"]["status"] == "blocked"
assert "python/bin/python3" in by_id["bundled_parts"]["message"]
' "$MISSING_PY_JSON"

BROKEN_STAGED_SUMS="$TMP_ROOT/broken-staged-sums/Canopy.app"
mkdir -p "$(dirname "$BROKEN_STAGED_SUMS")"
cp -R "$TMP_APPS/Canopy.app" "$BROKEN_STAGED_SUMS"
rm -f "$BROKEN_STAGED_SUMS/Contents/Resources/SHA256SUMS"
MISSING_SUMS_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$BROKEN_STAGED_SUMS" \
    --json || true)"
assert_ok "doctor reports missing SHA256SUMS in staged runtime" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "blocked", d["status"]
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["bundled_parts"]["status"] == "blocked"
assert "SHA256SUMS" in by_id["bundled_parts"]["message"]
' "$MISSING_SUMS_JSON"

UNSTAGED_DEV="$TMP_ROOT/unstaged-dev/Canopy.app"
mkdir -p "$(dirname "$UNSTAGED_DEV")"
cp -R "$TMP_APPS/Canopy.app" "$UNSTAGED_DEV"
rm -rf "$UNSTAGED_DEV/Contents/Resources/python" \
       "$UNSTAGED_DEV/Contents/Resources/brain" \
       "$UNSTAGED_DEV/Contents/Resources/runtime-manifest.json" \
       "$UNSTAGED_DEV/Contents/Resources/SHA256SUMS"
codesign --force --sign - "$UNSTAGED_DEV" >/dev/null 2>&1
UNSTAGED_DEV_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$UNSTAGED_DEV" \
    --json)"
assert_ok "doctor preserves support for unstaged developer builds" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["bundled_parts"]["status"] == "ready", by_id
' "$UNSTAGED_DEV_JSON"

for bad_case in "array:[]" "bool_python:{\"python\": true}" "bad_json:{not json"; do
    case_name="${bad_case%%:*}"
    case_body="${bad_case#*:}"
    BAD_MANIFEST_APP="$TMP_ROOT/bad-manifest-$case_name/Canopy.app"
    mkdir -p "$(dirname "$BAD_MANIFEST_APP")"
    cp -R "$TMP_APPS/Canopy.app" "$BAD_MANIFEST_APP"
    printf '%s\n' "$case_body" > "$BAD_MANIFEST_APP/Contents/Resources/runtime-manifest.json"
    codesign --force --sign - "$BAD_MANIFEST_APP" >/dev/null 2>&1
    BAD_MANIFEST_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
        --readiness-path "$READINESS_FILE" \
        --app-bundle "$BAD_MANIFEST_APP" \
        --json || true)"
    assert_ok "doctor returns blocked JSON with remediation for malformed runtime-manifest ($case_name)" \
        "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "blocked", d
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["bundled_parts"]["status"] == "blocked", by_id
assert "Invalid runtime-manifest.json" in by_id["bundled_parts"]["message"], by_id
assert by_id["bundled_parts"].get("remediation"), by_id
' "$BAD_MANIFEST_JSON"
done

WRONG_ARCH_APP="$TMP_ROOT/wrong-arch-app/Canopy.app"
mkdir -p "$(dirname "$WRONG_ARCH_APP")"
cp -R "$TMP_APPS/Canopy.app" "$WRONG_ARCH_APP"
"$BRAIN_PY" - "$WRONG_ARCH_APP/Contents/MacOS/Canopy" <<'PY'
import struct, sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(struct.pack("<IiiIIII", 0xFEEDFACF, 0x01000007, 3, 2, 0, 0, 0))
PY
WRONG_ARCH_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$WRONG_ARCH_APP" \
    --target-arch arm64 \
    --json || true)"
assert_ok "doctor reports wrong processor type clearly" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "blocked", d["status"]
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["processor_type"]["status"] == "blocked"
assert "Wrong processor type" in by_id["processor_type"]["message"]
' "$WRONG_ARCH_JSON"

LOW_DISK_DOC_JSON="$(HOME="$TMP_HOME" "$BRAIN_PY" "$DOCTOR_SCRIPT" \
    --readiness-path "$READINESS_FILE" \
    --app-bundle "$TMP_APPS/Canopy.app" \
    --simulate-free-mb 128 \
    --json || true)"
assert_ok "doctor reports low disk clearly" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "blocked", d["status"]
by_id = {c["id"]: c for c in d["environment_checks"]}
assert by_id["disk_space"]["status"] == "blocked"
assert "Low disk space" in by_id["disk_space"]["message"]
' "$LOW_DISK_DOC_JSON"

assert_ok "doctor offline guidance message present with zero network calls" \
    "$BRAIN_PY" -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["network_calls_made"] is False
assert "Without internet" in d["offline_guidance"]
' "$UPG_DOC_JSON"

if [[ "$WITH_SWIFT_TESTS" -eq 1 ]]; then
    SWIFT_SCRATCH="$TMP_ROOT/swift-build"
    echo "Running focused Swift onboarding/history/readiness tests serially under the shared advisory lock..."
    swift_locked "$REPO_ROOT" swift test -j 1 --scratch-path "$SWIFT_SCRATCH" \
        --filter "OnboardingStateTests|ConversationStoreTests|BrainProcessReadinessTests"
fi

echo "Install & upgrade offline tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
