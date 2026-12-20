#!/usr/bin/env python3
"""Plan an opt-in local development signing identity.

This tool only checks a caller-supplied catalog. It does not sign, read or
write a keychain, create a certificate, change trust settings, or grant
permissions. A successful plan is not a promise that privacy prompts persist
across rebuilds.
"""

from __future__ import annotations

import argparse
import json
import os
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


def die(code: int, message: str) -> None:
    print(message, file=sys.stderr)
    raise SystemExit(code)


def pick(flag: str | None, env_name: str) -> str:
    env_value = os.environ.get(env_name)
    if flag is not None and env_value is not None and flag != env_value:
        die(2, f"{env_name} and the matching flag disagree")
    if flag is not None:
        return flag
    if env_value is not None:
        return env_value
    die(2, f"{env_name} is required")
    raise AssertionError(env_name)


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
    if folded in AD_HOC_NAMES or identity.startswith(PRODUCTION_PREFIXES):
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


def plan(identity: str, entries: list[str]) -> dict[str, object]:
    exact = sum(1 for line in entries if line == identity)
    longer = sum(1 for line in entries if line.startswith(identity) and line != identity)
    if exact == 1 and longer == 0:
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
    if exact == 0 and longer == 0:
        die(4, "local dev identity is missing from the catalog")
    die(3, "local dev identity is ambiguous")
    raise AssertionError("plan")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="local-dev-identity",
        description="Plan one explicitly chosen local development signing identity.",
    )
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--identity")
    parser.add_argument("--catalog")
    args = parser.parse_args(argv)
    if not args.plan:
        die(2, "--plan is required")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    identity = pick(args.identity, "CANOPY_LOCAL_DEV_IDENTITY")
    catalog_path = pick(args.catalog, "CANOPY_LOCAL_DEV_IDENTITIES_FILE")
    validate_identity(identity)
    entries = load_catalog(catalog_path)
    payload = plan(identity, entries)
    json.dump(payload, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BrokenPipeError:
        raise SystemExit(2)
