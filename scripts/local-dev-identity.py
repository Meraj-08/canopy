#!/usr/bin/env python3
"""Choose one local development signing identity, then optionally build.

--plan only checks a caller-supplied catalog. --build is the explicit local
app build: it reads the existing identities with a fixed read-only listing,
requires one unambiguous match, and then runs scripts/bundle.sh. It never
substitutes an ad-hoc identity. Neither mode creates a certificate or changes
trust settings, and neither promises that privacy prompts survive a rebuild.

--keychain and --fingerprint are for scripts/local-signing.py. Its certificate is
never trusted, so the usual listing hides it. This mode reads that one keychain and
needs it to hold a single identity with the given name and SHA-1.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

MAX_CATALOG_BYTES = 64 * 1024
MAX_IDENTITY_LINES = 256
MAX_LINE_LENGTH = 512
MAX_IDENTITY_LENGTH = 256

AD_HOC_NAMES = {"-", "adhoc", "ad-hoc", "ad hoc"}
PRODUCTION_PREFIXES = (
    "Developer ID Application:",
    "Developer ID Installer:",
)
DEFAULT_ENUMERATOR = ["security", "find-identity", "-p", "codesigning", "-v"]
ENUMERATOR_ARGS = ["find-identity", "-p", "codesigning", "-v"]
IDENTITY_LINE = re.compile(r'\s*\d+\)\s+[0-9A-Fa-f]+\s+"([^"\r\n]*)"\s*')
KEYCHAIN_LINE = re.compile(r'\s*\d+\)\s+([0-9A-F]{40})\s+"([^"\r\n]+)"(?:\s+\((\w+)\))?\s*')
UNTRUSTED = "CSSMERR_TP_NOT_TRUSTED"
FINGERPRINT = re.compile(r"[0-9A-F]{40}")
SUMMARY_LINE = re.compile(r"\s*\d+ valid identities found\s*")


def die(code: int, message: str) -> None:
    print(message, file=sys.stderr)
    raise SystemExit(code)


def pick(flag: str | None, env_name: str, *, required: bool) -> str | None:
    env_value = os.environ.get(env_name)
    if flag is not None and env_value is not None and flag != env_value:
        die(2, f"{env_name} and the matching flag disagree")
    if flag is not None:
        return flag
    if env_value is not None:
        return env_value
    if required:
        die(2, f"{env_name} is required")
    return None


def validate_identity(identity: str) -> None:
    if (
        identity == ""
        or identity.strip() == ""
        or identity != identity.strip()
        or "\n" in identity
        or "\r" in identity
        or "\0" in identity
        or len(identity) > MAX_IDENTITY_LENGTH
    ):
        die(2, "local dev identity is empty, too long, or has surrounding whitespace")
    folded = identity.casefold()
    if folded in AD_HOC_NAMES or identity.startswith("-") or identity.startswith(PRODUCTION_PREFIXES):
        die(5, "local dev identity is rejected")


def load_catalog(path_text: str) -> list[str]:
    if path_text.strip() == "" or path_text != path_text.strip():
        die(6, "local dev identity catalog is invalid")
    path = Path(path_text)
    try:
        if path.is_symlink() or not path.is_file():
            die(6, "local dev identity catalog is invalid")
        if path.stat().st_size > MAX_CATALOG_BYTES:
            die(6, "local dev identity catalog is invalid")
        data = path.read_bytes()
    except OSError:
        die(6, "local dev identity catalog is invalid")
    if b"\0" in data:
        die(6, "local dev identity catalog is invalid")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        die(6, "local dev identity catalog is invalid")
    if text.endswith("\n"):
        text = text[:-1]
    if text == "":
        return []
    identities: list[str] = []
    for raw in text.split("\n"):
        if raw.endswith("\r"):
            raw = raw[:-1]
        if len(raw) > MAX_LINE_LENGTH:
            die(6, "local dev identity catalog is invalid")
        if raw == "" or raw.lstrip().startswith("#"):
            continue
        identities.append(raw)
        if len(identities) > MAX_IDENTITY_LINES:
            die(6, "local dev identity catalog is invalid")
    return identities


def classify(identity: str, entries: list[str]) -> str:
    exact = sum(1 for line in entries if line == identity)
    longer = sum(1 for line in entries if line.startswith(identity) and line != identity)
    if exact == 1 and longer == 0:
        return "ok"
    if exact == 0 and longer == 0:
        return "missing"
    return "ambiguous"


def require_unique(identity: str, entries: list[str], source: str) -> None:
    state = classify(identity, entries)
    if state == "missing":
        die(4, f"local dev identity is missing from the {source}")
    if state == "ambiguous":
        die(3, "local dev identity is ambiguous")


def plan_payload(identity: str, entries: list[str]) -> dict[str, object]:
    require_unique(identity, entries, "catalog")
    return {
        "mode": "plan-only",
        "identity": identity,
        "catalog_entries": len(entries),
        "sign_arguments": ["--force", "--sign", identity],
        "executed": False,
        "keychain_accessed": False,
        "certificate_created": False,
        "trust_settings_changed": False,
        "ad_hoc_fallback": False,
        "production_notary": False,
        "tcc_permissions_granted": False,
        "tcc_persistence_promised": False,
    }


def executable_file(path_text: str, label: str) -> Path:
    if (
        path_text == ""
        or path_text.strip() == ""
        or path_text != path_text.strip()
        or "\n" in path_text
        or "\r" in path_text
        or "\0" in path_text
    ):
        die(6, f"local dev {label} is invalid")
    path = Path(path_text)
    try:
        if path.is_symlink() or not path.is_file() or not os.access(path, os.X_OK):
            die(6, f"local dev {label} is invalid")
    except OSError:
        die(6, f"local dev {label} is invalid")
    return path.absolute()


def enumerator_argv() -> list[str]:
    override = os.environ.get("CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR")
    if override is None:
        return list(DEFAULT_ENUMERATOR)
    program = executable_file(override, "identity enumerator")
    return [str(program), *ENUMERATOR_ARGS]


def parse_enumerated(text: str) -> list[str]:
    identities: list[str] = []
    for line in text.splitlines():
        if line.strip() == "":
            continue
        matched = IDENTITY_LINE.fullmatch(line)
        if matched:
            name = matched.group(1)
            if name == "":
                die(6, "local dev identity enumeration failed")
            identities.append(name)
            continue
        if SUMMARY_LINE.fullmatch(line):
            continue
        die(6, "local dev identity enumeration failed")
    return identities


def run_enumerator(argv: list[str]) -> str:
    try:
        result = subprocess.run(argv, capture_output=True, check=False)
    except OSError:
        die(6, "local dev identity enumeration failed")
    if result.returncode != 0:
        die(6, "local dev identity enumeration failed")
    try:
        return result.stdout.decode("utf-8")
    except UnicodeDecodeError:
        die(6, "local dev identity enumeration failed")


def enumerate_identities() -> list[str]:
    return parse_enumerated(run_enumerator(enumerator_argv()))


def require_keychain_identity(identity: str, keychain_text: str, fingerprint: str) -> Path:
    """The dedicated keychain must hold exactly the recorded identity and nothing else."""
    keychain = Path(keychain_text)
    if not keychain.is_absolute() or keychain.is_symlink() or not keychain.is_file():
        die(6, "local dev keychain is invalid")
    if not FINGERPRINT.fullmatch(fingerprint):
        die(6, "local dev fingerprint is invalid")
    program = enumerator_argv()[0]
    lines = run_enumerator([program, "find-identity", "-p", "codesigning", str(keychain)]).splitlines()
    found: list[tuple[str, str, str | None]] = []
    section = ""
    for line in lines:
        text = line.strip()
        if text in {"", "Policy: Code Signing"} or re.fullmatch(r"\d+ (valid )?identities found", text):
            continue
        if text in {"Matching identities", "Valid identities only"}:
            section = text
            continue
        matched = KEYCHAIN_LINE.fullmatch(line)
        if not matched or not section:
            die(6, "local dev identity enumeration failed")
        if section == "Matching identities":
            found.append((matched.group(1), matched.group(2), matched.group(3)))
    if not found:
        die(4, "local dev identity is missing from its keychain")
    if len(found) != 1:
        die(3, "local dev identity is ambiguous")
    sha, name, note = found[0]
    if name != identity or sha != fingerprint:
        die(4, "local dev identity is not the recorded one")
    # Untrusted is expected. Expired, revoked and anything else is not.
    if note not in {None, UNTRUSTED}:
        die(5, "local dev identity is rejected")
    return keychain


def default_bundle_script() -> Path:
    return Path(__file__).resolve().parent / "bundle.sh"


def bundle_script() -> Path:
    override = os.environ.get("CANOPY_LOCAL_DEV_BUNDLE_SCRIPT")
    if override is None:
        path = default_bundle_script()
        if path.is_symlink() or not path.is_file() or not os.access(path, os.X_OK):
            die(6, "local dev bundle path is invalid")
        return path
    return executable_file(override, "bundle path")


def run_verified_build(identity: str, keychain_text: str | None = None, fingerprint: str | None = None) -> None:
    keychain = None
    if keychain_text is None:
        require_unique(identity, enumerate_identities(), "listed identities")
    else:
        keychain = require_keychain_identity(identity, keychain_text, fingerprint or "")
    catalog_path = pick(None, "CANOPY_LOCAL_DEV_IDENTITIES_FILE", required=False)
    if catalog_path is not None:
        require_unique(identity, load_catalog(catalog_path), "catalog")
    script = bundle_script()
    if identity.casefold() in AD_HOC_NAMES or identity.startswith(PRODUCTION_PREFIXES):
        die(5, "local dev identity is rejected")
    env = os.environ.copy()
    env["CANOPY_SIGN_IDENTITY"] = identity
    env.pop("CANOPY_SIGN_KEYCHAIN", None)
    if keychain is not None:
        env.update(CANOPY_SIGN_IDENTITY=fingerprint or "", CANOPY_SIGN_KEYCHAIN=str(keychain))
    print("local dev identity verified", file=sys.stderr)
    try:
        result = subprocess.run([str(script)], env=env, check=False)
    except OSError:
        die(6, "local dev bundle path failed")
    code = result.returncode
    if code < 0:
        die(6, "local dev bundle path failed")
    raise SystemExit(code)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="local-dev-identity",
        description="Verify one local development signing identity.",
    )
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--build", action="store_true")
    parser.add_argument("--identity")
    parser.add_argument("--catalog")
    parser.add_argument("--keychain")
    parser.add_argument("--fingerprint")
    args = parser.parse_args(argv)
    if args.plan == args.build:
        die(2, "choose exactly one of --plan or --build")
    if (args.keychain is None) != (args.fingerprint is None) or (args.plan and args.keychain is not None):
        die(2, "--keychain and --fingerprint go together, with --build")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    identity = pick(args.identity, "CANOPY_LOCAL_DEV_IDENTITY", required=True)
    assert identity is not None
    validate_identity(identity)
    if args.plan:
        catalog_path = pick(args.catalog, "CANOPY_LOCAL_DEV_IDENTITIES_FILE", required=True)
        assert catalog_path is not None
        payload = plan_payload(identity, load_catalog(catalog_path))
        json.dump(payload, sys.stdout, indent=2)
        sys.stdout.write("\n")
        return 0
    if args.catalog is not None:
        current = os.environ.get("CANOPY_LOCAL_DEV_IDENTITIES_FILE")
        if current is not None and current != args.catalog:
            die(2, "CANOPY_LOCAL_DEV_IDENTITIES_FILE and the matching flag disagree")
        os.environ["CANOPY_LOCAL_DEV_IDENTITIES_FILE"] = args.catalog
    run_verified_build(identity, args.keychain, args.fingerprint)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BrokenPipeError:
        raise SystemExit(2)
