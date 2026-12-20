#!/bin/bash
set -euo pipefail

# Stage and verify a portable, self-contained Canopy Brain runtime into a target
# Contents/Resources directory (or private temp directory for offline testing).
# Never downloads code, never modifies system Python, and never writes outside --dest.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

REPO_ROOT="$DEFAULT_REPO_ROOT"
DEST_DIR=""
PYTHON_RUNTIME_DIR="${CANOPY_PYTHON_RUNTIME_DIR:-}"
SITE_PACKAGES_DIR="${CANOPY_SITE_PACKAGES_DIR:-}"
BUNDLE_VERSION="${CANOPY_BUNDLE_VERSION:-0.1}"
BUNDLE_ID="${CANOPY_BUNDLE_ID:-dev.canopy.Canopy}"
SIGNING_CLASS="${CANOPY_SIGNING_CLASS:-ad-hoc}"
SKIP_RUNTIME_COPY=0
VERIFY_ONLY=0
REFRESH_CHECKSUMS=0
ALLOW_DEV_PATHS=0
JSON_OUTPUT=0

usage() {
    cat <<'USAGE'
Usage: scripts/bundle-stage-runtime.sh --dest <resources-dir> [options]

Options:
  --dest <path>             Target Resources directory (e.g. Canopy.app/Contents/Resources).
  --repo-root <path>        Canopy repository root (default: parent of scripts/).
  --python-runtime <path>   Relocatable Python 3.11+ runtime directory containing bin/python3.
                            (env: CANOPY_PYTHON_RUNTIME_DIR)
  --site-packages <path>    Pre-populated offline site-packages directory to copy into the
                            staged Python runtime. (env: CANOPY_SITE_PACKAGES_DIR)
  --bundle-version <ver>    Bundle version recorded in runtime-manifest.json (default: 0.1).
  --bundle-id <id>          Bundle identifier recorded in runtime-manifest.json
                            (default: dev.canopy.Canopy).
  --signing-class <class>   Signing class label (default: ad-hoc).
  --skip-runtime-copy       Stage brain/ and manifest only (do not copy python runtime).
  --verify-manifest         Verify existing staged files, hygiene, runtime-manifest.json,
                            and SHA256SUMS without modifying --dest.
  --refresh-checksums       Recompute SHA256SUMS for existing staged brain/, python/, and
                            runtime-manifest.json (use after nested Mach-O code signing).
  --allow-dev-paths         Allow machine-specific absolute paths during hygiene audit
                            (local diagnostics only; never use for clean-Mac bundles).
  --json                    Emit structured JSON summary.
  -h, --help                Show this help message.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest)
            [[ $# -ge 2 ]] || { echo "Missing value for --dest" >&2; exit 2; }
            DEST_DIR="$2"; shift 2 ;;
        --repo-root)
            [[ $# -ge 2 ]] || { echo "Missing value for --repo-root" >&2; exit 2; }
            REPO_ROOT="$2"; shift 2 ;;
        --python-runtime)
            [[ $# -ge 2 ]] || { echo "Missing value for --python-runtime" >&2; exit 2; }
            PYTHON_RUNTIME_DIR="$2"; shift 2 ;;
        --site-packages)
            [[ $# -ge 2 ]] || { echo "Missing value for --site-packages" >&2; exit 2; }
            SITE_PACKAGES_DIR="$2"; shift 2 ;;
        --bundle-version)
            [[ $# -ge 2 ]] || { echo "Missing value for --bundle-version" >&2; exit 2; }
            BUNDLE_VERSION="$2"; shift 2 ;;
        --bundle-id)
            [[ $# -ge 2 ]] || { echo "Missing value for --bundle-id" >&2; exit 2; }
            BUNDLE_ID="$2"; shift 2 ;;
        --signing-class)
            [[ $# -ge 2 ]] || { echo "Missing value for --signing-class" >&2; exit 2; }
            SIGNING_CLASS="$2"; shift 2 ;;
        --skip-runtime-copy)
            SKIP_RUNTIME_COPY=1; shift ;;
        --verify-manifest)
            VERIFY_ONLY=1; shift ;;
        --refresh-checksums)
            REFRESH_CHECKSUMS=1; shift ;;
        --allow-dev-paths)
            ALLOW_DEV_PATHS=1; shift ;;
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

if [[ -z "$DEST_DIR" ]]; then
    echo "Missing required option: --dest <resources-dir>" >&2
    exit 2
fi

REPORT_FILE="$(mktemp "${TMPDIR:-/tmp}/canopy-stage-report.XXXXXX")"
trap 'rm -f "$REPORT_FILE"' EXIT
FAIL_COUNT=0
WARN_COUNT=0
PASS_COUNT=0
PYTHON_INCLUDED=0
PYTHON_VERSION=""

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

copy_brain_package() {
    local src_pyproject="$REPO_ROOT/brain/pyproject.toml"
    local src_pkg="$REPO_ROOT/brain/src/canopy_brain"
    if [[ ! -f "$src_pyproject" || ! -f "$src_pkg/__init__.py" || ! -f "$src_pkg/cli.py" ]]; then
        record_check "stage_brain_source" "fail" \
            "Missing canopy_brain source files under $REPO_ROOT/brain." \
            "Pass --repo-root pointing at a Canopy checkout containing brain/pyproject.toml and brain/src/canopy_brain/."
        return 1
    fi

    local dest_brain="$DEST_DIR/brain"
    rm -rf "$dest_brain"
    mkdir -p "$dest_brain/src"
    cp "$src_pyproject" "$dest_brain/pyproject.toml"
    cp -R "$src_pkg" "$dest_brain/src/canopy_brain"

    # Strip caches, bytecode, macOS metadata, tests, and any accidental local secret files.
    find "$dest_brain" \( \
        -name '__pycache__' -o -name 'tests' -o -name '.pytest_cache' \
    \) -type d -prune -exec rm -rf {} +
    find "$dest_brain" \( \
        -name '*.pyc' -o -name '*.pyo' -o -name '.DS_Store' -o -name 'benchmark_suite.py' \
    \) -type f -delete

    record_check "stage_brain_source" "pass" \
        "Staged canopy_brain package and pyproject.toml into Contents/Resources/brain."
}

copy_python_runtime() {
    if [[ "$SKIP_RUNTIME_COPY" -eq 1 || -z "$PYTHON_RUNTIME_DIR" ]]; then
        if [[ -x "$DEST_DIR/python/bin/python3" ]]; then
            PYTHON_INCLUDED=1
            PYTHON_VERSION="$("$DEST_DIR/python/bin/python3" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")' 2>/dev/null || true)"
            record_check "stage_python_runtime" "pass" \
                "Using existing staged Python runtime (version ${PYTHON_VERSION:-unknown})."
        else
            record_check "stage_python_runtime" "warn" \
                "No portable Python runtime staged; bundle still requires an external Python 3.11+ runtime on clean Macs." \
                "Pass --python-runtime <relocatable-python-dir> (or CANOPY_PYTHON_RUNTIME_DIR) for a self-contained clean-Mac build."
        fi
        return 0
    fi

    local src_py="$PYTHON_RUNTIME_DIR/bin/python3"
    if [[ ! -x "$src_py" ]]; then
        record_check "stage_python_runtime" "fail" \
            "Python runtime missing executable bin/python3 under '$PYTHON_RUNTIME_DIR'." \
            "Supply a relocatable Python 3.11+ runtime directory containing bin/python3."
        return 1
    fi

    local ver=""
    ver="$("$src_py" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")' 2>/dev/null || true)"
    if [[ -z "$ver" ]] || ! version_at_least "$ver" 3 11; then
        record_check "stage_python_runtime" "fail" \
            "Python runtime version '${ver:-unknown}' is below required 3.11+." \
            "Provide a relocatable Python 3.11 or newer runtime."
        return 1
    fi

    local dest_py="$DEST_DIR/python"
    rm -rf "$dest_py"
    mkdir -p "$dest_py"
    cp -a "$PYTHON_RUNTIME_DIR/." "$dest_py/"

    # Optionally overlay offline pre-populated site-packages.
    if [[ -n "$SITE_PACKAGES_DIR" ]]; then
        if [[ ! -d "$SITE_PACKAGES_DIR" ]]; then
            record_check "stage_site_packages" "fail" \
                "Site-packages directory not found: '$SITE_PACKAGES_DIR'." \
                "Pass a valid offline site-packages directory via --site-packages."
            return 1
        fi
        local maj_min="${ver%.*}"
        local dest_sp="$dest_py/lib/python${maj_min}/site-packages"
        mkdir -p "$dest_sp"
        cp -a "$SITE_PACKAGES_DIR/." "$dest_sp/"
        # Never carry editable checkout pointers into a clean-Mac runtime.
        find "$dest_sp" -maxdepth 1 -name '__editable__.*.pth' -delete
        find "$dest_sp" -maxdepth 1 -name 'canopy_brain-*.dist-info' -type d -exec rm -rf {} +
        record_check "stage_site_packages" "pass" \
            "Staged offline site-packages into python/lib/python${maj_min}/site-packages (editable checkout hooks stripped)."
    fi

    # Strip caches so code signatures stay clean and reproducible.
    find "$dest_py" -name '__pycache__' -type d -prune -exec rm -rf {} +
    find "$dest_py" \( -name '*.pyc' -o -name '*.pyo' -o -name '.DS_Store' \) -type f -delete

    PYTHON_INCLUDED=1
    PYTHON_VERSION="$ver"
    record_check "stage_python_runtime" "pass" \
        "Staged portable Python $ver runtime into Contents/Resources/python."
}

run_hygiene_audit() {
    local root="$1"
    local allow_dev="$2"
    local audit_json=""
    if ! audit_json="$(/usr/bin/python3 - "$root" "$allow_dev" <<'PY'
import json, os, re, sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
allow_dev = sys.argv[2] == "1"

forbidden_names = {
    ".env", "id_rsa", "id_ed25519", "credentials.json", "secrets.json",
}
forbidden_suffixes = (".pem", ".key", ".p12", ".pfx", ".mobileprovision")
abs_path_re = re.compile(r"(/Users/[^\s\"':;]+|/home/[^\s\"':;]+|/private/var/folders/[^\s\"':;]+)")
secret_patterns = [
    ("openai_key", re.compile(r"\bsk-[A-Za-z0-9_-]{20,}\b")),
    ("google_key", re.compile(r"\bAIza[0-9A-Za-z_-]{30,}\b")),
    ("github_pat", re.compile(r"\bghp_[A-Za-z0-9]{25,}\b")),
    ("aws_key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("private_key", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
]

secret_hits = []
path_hits = []
external_links = []

for dirpath, dirnames, filenames in os.walk(root):
    dp = Path(dirpath)
    for name in filenames:
        p = dp / name
        rel = p.relative_to(root).as_posix()
        # Skip scanning the manifest/checksum files generated alongside the payload for path checks
        if p.is_symlink():
            target = os.readlink(p)
            if os.path.isabs(target):
                if target.startswith(("/Users/", "/home/", "/private/var/folders/")):
                    external_links.append(f"{rel} -> {target}")
            else:
                resolved = (p.parent / target).resolve()
                try:
                    resolved.relative_to(root)
                except ValueError:
                    external_links.append(f"{rel} -> {target}")
            continue

        if name in forbidden_names or name.startswith(".env."):
            secret_hits.append(f"forbidden file: {rel}")
            continue
        if name.endswith(forbidden_suffixes):
            # Public TLS root CA bundles shipped by certifi are required by httpx.
            # They are still scanned below for any PRIVATE KEY marker.
            is_public_certifi_ca = name == "cacert.pem" and p.parent.name == "certifi"
            if not is_public_certifi_ca:
                secret_hits.append(f"forbidden file: {rel}")
                continue

        # Scan text configuration/script/source files for secrets & machine-specific absolute paths.
        should_scan_paths = (
            name in ("pyvenv.cfg", "runtime-manifest.json", "SHA256SUMS", "pyproject.toml")
            or name.endswith((".pth", ".egg-link", ".cfg", ".json", ".toml"))
            or (p.parent.name == "bin" and p.stat().st_size < 131072)
        )
        should_scan_secrets = should_scan_paths or name.endswith((".py", ".txt", ".plist", ".sh"))
        if not should_scan_secrets:
            continue
        try:
            raw = p.read_bytes()
        except OSError:
            continue
        if b"\x00" in raw[:4096]:
            continue
        text = raw.decode("utf-8", errors="ignore")
        if should_scan_secrets:
            for label, pat in secret_patterns:
                if pat.search(text):
                    secret_hits.append(f"{label} in {rel}")
        if should_scan_paths:
            match = abs_path_re.search(text)
            if match:
                path_hits.append(f"{rel}: {match.group(1)}")

print(json.dumps({
    "secret_hits": secret_hits[:10],
    "path_hits": path_hits[:10],
    "external_links": external_links[:10],
    "allow_dev": allow_dev,
}))
PY
)"; then
        record_check "hygiene_audit" "fail" "Hygiene audit script failed to execute."
        return 1
    fi

    local secret_count path_count link_count summary
    secret_count="$(/usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d["secret_hits"]))' "$audit_json")"
    path_count="$(/usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d["path_hits"]))' "$audit_json")"
    link_count="$(/usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d["external_links"]))' "$audit_json")"

    if [[ "$secret_count" -gt 0 ]]; then
        summary="$(/usr/bin/python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["secret_hits"]))' "$audit_json")"
        record_check "hygiene_secrets" "fail" \
            "Detected forbidden secret file or credential pattern in staged runtime: $summary" \
            "Remove all .env files, private keys, and credentials before packaging."
    else
        record_check "hygiene_secrets" "pass" "No forbidden secret files or key patterns found in staged runtime."
    fi

    if [[ "$path_count" -gt 0 ]]; then
        summary="$(/usr/bin/python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["path_hits"]))' "$audit_json")"
        if [[ "$allow_dev" -eq 1 ]]; then
            record_check "hygiene_absolute_paths" "warn" \
                "Machine-specific absolute paths present (--allow-dev-paths): $summary" \
                "Remove hardcoded user/machine paths before clean-Mac distribution."
        else
            record_check "hygiene_absolute_paths" "fail" \
                "Found machine-specific absolute paths in staged runtime: $summary" \
                "Use a relocatable Python runtime (no pyvenv.cfg home=/Users/... or user shebangs)."
        fi
    else
        record_check "hygiene_absolute_paths" "pass" "No machine-specific absolute paths found in staged runtime configs."
    fi

    if [[ "$link_count" -gt 0 ]]; then
        summary="$(/usr/bin/python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["external_links"]))' "$audit_json")"
        if [[ "$allow_dev" -eq 1 ]]; then
            record_check "hygiene_symlinks" "warn" \
                "External symlinks detected (--allow-dev-paths): $summary" \
                "Replace external symlinks with bundled files or internal relative links for clean Macs."
        else
            record_check "hygiene_symlinks" "fail" \
                "Found symlinks escaping the staged runtime root: $summary" \
                "Copy referenced runtime libraries into Contents/Resources/python so no link escapes the app bundle."
        fi
    else
        record_check "hygiene_symlinks" "pass" "No symlinks escape the staged runtime root."
    fi
}

write_manifest_and_checksums() {
    local arch
    arch="$(uname -m)"
    /usr/bin/python3 - "$DEST_DIR" "$BUNDLE_ID" "$BUNDLE_VERSION" "$arch" "$PYTHON_INCLUDED" "$PYTHON_VERSION" "$SIGNING_CLASS" <<'PY'
import hashlib, json, os, re, sys
from pathlib import Path

dest = Path(sys.argv[1]).resolve()
bundle_id, bundle_version, arch, py_inc_raw, py_ver, signing_class = sys.argv[2:8]
py_included = py_inc_raw == "1"

brain_version = "unknown"
deps = []
pyproject = dest / "brain" / "pyproject.toml"
if pyproject.is_file():
    text = pyproject.read_text(encoding="utf-8", errors="ignore")
    m = re.search(r'^\s*version\s*=\s*"([^"]+)"', text, re.M)
    if m:
        brain_version = m.group(1)
    dm = re.search(r'dependencies\s*=\s*\[(.*?)\]', text, re.S)
    if dm:
        deps = re.findall(r'"([^"]+)"', dm.group(1))

def iter_payload_files():
    rels = []
    for sub in ("brain", "python"):
        base = dest / sub
        if not base.exists():
            continue
        for dirpath, _, filenames in os.walk(base):
            dp = Path(dirpath)
            for name in filenames:
                p = dp / name
                if p.is_symlink() or not p.is_file():
                    continue
                rels.append(p.relative_to(dest).as_posix())
    return sorted(rels)

payload_files = iter_payload_files()

manifest = {
    "schema_version": 1,
    "bundle_id": bundle_id,
    "bundle_version": bundle_version,
    "min_macos": "14.0",
    "architecture": arch,
    "signing_class": signing_class,
    "brain": {
        "package": "canopy-brain",
        "version": brain_version,
        "entrypoint": "brain/src/canopy_brain/cli.py",
        "required_dependencies": deps,
    },
    "python": {
        "bundled": py_included,
        "version": py_ver if py_included and py_ver else None,
        "path": "python/bin/python3" if py_included else None,
        "isolated_env": ["PYTHONNOUSERSITE=1", "PYTHONDONTWRITEBYTECODE=1"],
    },
    "payload_file_count": len(payload_files),
    "clean_mac_human_gates": [
        "Developer ID Application signing certificate & hardened runtime verification",
        "Apple notarization submission and stapled ticket validation (xcrun stapler validate)",
        "Gatekeeper assessment on clean macOS 14+ without Xcode or developer Python",
        "Fresh TCC permission prompts (Accessibility, Screen Recording, Microphone, Camera) and upgrade persistence",
        "Optional offline Whisper model download/hash check if voice STT is enabled",
    ],
}

manifest_path = dest / "runtime-manifest.json"
manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

checksum_files = sorted(payload_files + ["runtime-manifest.json"])
lines = []
for rel in checksum_files:
    h = hashlib.sha256()
    with (dest / rel).open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    lines.append(f"{h.hexdigest()}  {rel}")

(dest / "SHA256SUMS").write_text("\n".join(lines) + "\n", encoding="utf-8")
PY

    record_check "manifest_generated" "pass" \
        "Generated deterministic runtime-manifest.json and SHA256SUMS under $DEST_DIR."
}

refresh_checksums_only() {
    local manifest_path="$DEST_DIR/runtime-manifest.json"
    if [[ ! -f "$manifest_path" ]]; then
        record_check "checksums_refresh" "fail" \
            "Cannot refresh SHA256SUMS: missing $manifest_path." \
            "Stage the runtime with scripts/bundle-stage-runtime.sh first."
        return 1
    fi
    /usr/bin/python3 - "$DEST_DIR" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

dest = Path(sys.argv[1]).resolve()
payload_files = []
for sub in ("brain", "python"):
    base = dest / sub
    if not base.exists():
        continue
    for dirpath, _, filenames in os.walk(base):
        dp = Path(dirpath)
        for name in filenames:
            p = dp / name
            if p.is_symlink() or not p.is_file():
                continue
            payload_files.append(p.relative_to(dest).as_posix())
payload_files.sort()

manifest_path = dest / "runtime-manifest.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
manifest["payload_file_count"] = len(payload_files)
manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

checksum_files = sorted(payload_files + ["runtime-manifest.json"])
lines = []
for rel in checksum_files:
    h = hashlib.sha256()
    with (dest / rel).open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    lines.append(f"{h.hexdigest()}  {rel}")
(dest / "SHA256SUMS").write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
    record_check "checksums_refresh" "pass" \
        "Refreshed SHA256SUMS and payload_file_count under $DEST_DIR after nested signing."
}

verify_manifest_and_checksums() {
    local manifest_path="$DEST_DIR/runtime-manifest.json"
    local sums_path="$DEST_DIR/SHA256SUMS"
    if [[ ! -f "$manifest_path" ]]; then
        record_check "manifest_exists" "fail" \
            "Missing runtime-manifest.json at $manifest_path." \
            "Stage the runtime with scripts/bundle-stage-runtime.sh."
        return 1
    fi
    if [[ ! -f "$sums_path" ]]; then
        record_check "checksums_exists" "fail" \
            "Missing SHA256SUMS at $sums_path." \
            "Stage the runtime with scripts/bundle-stage-runtime.sh."
        return 1
    fi

    local result=""
    result="$(/usr/bin/python3 - "$DEST_DIR" <<'PY'
import hashlib, json, sys
from pathlib import Path

dest = Path(sys.argv[1]).resolve()
manifest_path = dest / "runtime-manifest.json"
sums_path = dest / "SHA256SUMS"

try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"FAIL\tInvalid runtime-manifest.json: {exc}")
    sys.exit(0)

if manifest.get("schema_version") != 1:
    print(f"FAIL\tUnsupported runtime-manifest schema_version: {manifest.get('schema_version')}")
    sys.exit(0)

checked = 0
errors = []
for lineno, line in enumerate(sums_path.read_text(encoding="utf-8").splitlines(), 1):
    if not line.strip():
        continue
    if "  " not in line:
        errors.append(f"line {lineno}: malformed entry")
        continue
    expected, rel = line.split("  ", 1)
    if len(expected) != 64 or any(c not in "0123456789abcdef" for c in expected):
        errors.append(f"line {lineno}: invalid sha256 digest")
        continue
    if rel.startswith("/") or ".." in Path(rel).parts:
        errors.append(f"line {lineno}: unsafe path '{rel}'")
        continue
    target = (dest / rel).resolve()
    try:
        target.relative_to(dest)
    except ValueError:
        errors.append(f"line {lineno}: path escapes root '{rel}'")
        continue
    if not target.is_file():
        errors.append(f"missing file: {rel}")
        continue
    h = hashlib.sha256()
    with target.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    actual = h.hexdigest()
    if actual != expected:
        errors.append(f"checksum mismatch: {rel}")
    checked += 1

if errors:
    print("FAIL\t" + "; ".join(errors[:8]))
elif checked == 0:
    print("FAIL\tSHA256SUMS contained no entries")
else:
    print(f"PASS\tVerified {checked} SHA-256 entries against runtime-manifest.json (schema v1).")
PY
)"
    local status="${result%%$'\t'*}"
    local msg="${result#*$'\t'}"
    if [[ "$status" == "PASS" ]]; then
        record_check "manifest_verify" "pass" "$msg"
    else
        record_check "manifest_verify" "fail" "$msg" \
            "Re-stage the runtime cleanly with scripts/bundle-stage-runtime.sh before shipping."
    fi
}

emit_report() {
    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        /usr/bin/python3 - "$REPORT_FILE" "$DEST_DIR" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$PYTHON_INCLUDED" "$PYTHON_VERSION" <<'PY'
import json, sys
report_file, dest, p, w, f, py_inc, py_ver = sys.argv[1:]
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
    "status": overall,
    "dest": dest,
    "python_bundled": py_inc == "1",
    "python_version": py_ver or None,
    "counts": {"pass": int(p), "warn": int(w), "fail": int(f)},
    "checks": checks,
}, indent=2))
PY
    else
        echo "Canopy runtime staging report (dest=$DEST_DIR)"
        while IFS=$'\t' read -r cid status msg rem; do
            [[ -n "${cid:-}" ]] || continue
            local upper
            upper="$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')"
            echo "  [$upper] $cid: $msg"
            [[ -z "${rem:-}" ]] || echo "          fix: $rem"
        done < "$REPORT_FILE"
        echo "Summary: $PASS_COUNT pass, $WARN_COUNT warn, $FAIL_COUNT fail"
    fi
}

if [[ "$REFRESH_CHECKSUMS" -eq 1 ]]; then
    run_hygiene_audit "$DEST_DIR" "$ALLOW_DEV_PATHS" || true
    if [[ "$FAIL_COUNT" -eq 0 ]]; then
        refresh_checksums_only || true
        verify_manifest_and_checksums || true
    fi
    emit_report
    [[ "$FAIL_COUNT" -eq 0 ]] || exit 1
    exit 0
fi

if [[ "$VERIFY_ONLY" -eq 1 ]]; then
    verify_manifest_and_checksums || true
    if [[ -d "$DEST_DIR" ]]; then
        run_hygiene_audit "$DEST_DIR" "$ALLOW_DEV_PATHS" || true
    fi
    emit_report
    [[ "$FAIL_COUNT" -eq 0 ]] || exit 1
    exit 0
fi

mkdir -p "$DEST_DIR"
copy_brain_package || true
copy_python_runtime || true
run_hygiene_audit "$DEST_DIR" "$ALLOW_DEV_PATHS" || true
if [[ "$FAIL_COUNT" -eq 0 ]]; then
    write_manifest_and_checksums || true
    verify_manifest_and_checksums || true
fi
emit_report
[[ "$FAIL_COUNT" -eq 0 ]] || exit 1
