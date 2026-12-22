#!/usr/bin/env python3
"""Keep one self-signed identity for local Canopy builds, in its own keychain.

  create   Make the identity, or confirm the existing one. Never replaces it.
  status   Check it without changing anything but the keychain's lock.
  build    Check it, then build through local-dev-identity.py. Never creates it.

An ad-hoc signature changes with every build, so macOS treats each build as a new
app and drops its permissions. This certificate stays the same between builds.

It is only for this Mac. The certificate is never trusted, nothing goes in the login
keychain, and no sudo is used. codesign may use the key without asking. The keychain
password is in a file only this user account can read, so programs running as this
user can read it too. DMG and release checks refuse apps signed with it.
"""

from __future__ import annotations

import argparse
import os
import re
import secrets
import signal
import stat
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

NAME = "Canopy Local Dev"
SECURITY = "/usr/bin/security"
CODESIGN = "/usr/bin/codesign"
OPENSSL = "/usr/bin/openssl"
PROMPT_TIMEOUT = 30
CERTIFICATE = f"""[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN={NAME}
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
"""


class Problem(Exception):
    pass


def location(variable: str, default: Path) -> Path:
    """Tests point these at a temporary folder."""
    path = Path(os.environ.get(variable) or default)
    if not path.is_absolute() or re.search(r'["\\\r\n]', str(path)):
        raise Problem(f"{variable} must be a plain absolute path")
    return path


class Store:
    def __init__(self) -> None:
        home = Path.home()
        self.keychain = location("CANOPY_SIGNING_KEYCHAIN", home / "Library/Keychains/canopy-signing.keychain-db")
        folder = location("CANOPY_SIGNING_STATE_DIR", home / "Library/Application Support/Canopy")
        self.password = folder / "signing-keychain.password"
        self.fingerprint = folder / "signing-identity.sha1"

    @property
    def files(self) -> tuple[Path, ...]:
        return self.keychain, self.password, self.fingerprint


def run(argv: list[str], what: str, **options) -> str:
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=PROMPT_TIMEOUT, check=False, **options)
    except subprocess.TimeoutExpired:
        raise Problem(f"{what} did not finish. macOS may be showing a prompt: do not approve it.") from None
    if done.returncode:
        raise Problem(f"{what} failed")
    return done.stdout


def security(what: str, *words: str) -> None:
    """Runs one command through stdin, so passwords never appear in the process list."""
    line = " ".join(f'"{word}"' for word in words)
    run([SECURITY, "-i"], what, input=line + "\n")


def search_list() -> list[str]:
    text = run([SECURITY, "list-keychains", "-d", "user"], "Reading the keychain search list")
    return [line.strip().removeprefix('"').removesuffix('"') for line in text.splitlines() if line.strip()]


HANDLED = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


@contextmanager
def uninterrupted():
    """Holds signals back. One that arrives meanwhile is delivered at the end."""
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, HANDLED)
    try:
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)


@contextmanager
def search_list_kept(store: Store):
    """Signing names its keychain directly, so the search list is not needed. If macOS
    adds our keychain anyway, put the list back exactly, even after an interruption."""

    def stop(number, _frame):
        raise Problem(f"Interrupted by signal {number}")

    before = search_list()
    previous = {number: signal.signal(number, stop) for number in HANDLED}
    try:
        yield
    finally:
        for number in HANDLED:
            signal.signal(number, signal.SIG_IGN)
        ours = os.path.realpath(store.keychain)
        now = search_list()
        if now != before and any(os.path.realpath(path) == ours for path in now):
            run([SECURITY, "list-keychains", "-d", "user", "-s", *before], "Restoring the keychain search list")
            if search_list() != before:
                raise Problem("The keychain search list could not be restored")
        for number, handler in previous.items():
            signal.signal(number, handler)


def read_private(path: Path, pattern: str) -> str:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
        raise Problem(f"{path} must be your own regular file with mode 600")
    text = path.read_text(encoding="ascii", errors="replace").strip()
    if not re.fullmatch(pattern, text):
        raise Problem(f"{path} is damaged")
    return text


def write_private(path: Path, text: str) -> None:
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="ascii") as target:
        target.write(text + "\n")


def certificates(store: Store) -> list[str]:
    text = run([SECURITY, "find-certificate", "-a", "-Z", str(store.keychain)], "Reading the signing certificate")
    return re.findall(r"^SHA-1 hash: ([0-9A-F]{40})$", text, re.MULTILINE)


def check(store: Store) -> str:
    """Unlock, compare with the recorded certificate, and sign a scratch file."""
    expected = read_private(store.fingerprint, r"[0-9A-F]{40}")
    password = read_private(store.password, r"[0-9a-f]{64}")
    if store.keychain.is_symlink() or not store.keychain.is_file():
        raise Problem(f"{store.keychain} is not a regular file")
    security("Unlocking the signing keychain", "unlock-keychain", "-p", password, str(store.keychain))
    if certificates(store) != [expected]:
        raise Problem("The signing certificate is not the recorded one")
    with tempfile.TemporaryDirectory() as folder:
        probe = Path(folder) / "probe"
        probe.write_bytes(Path("/usr/bin/true").read_bytes())
        probe.chmod(0o700)
        run([CODESIGN, "--force", "--keychain", str(store.keychain), "--sign", expected,
             "--identifier", "dev.canopy.signing-probe", str(probe)], "A test signature")
        run([CODESIGN, "--verify", "--strict", str(probe)], "Checking the test signature")
    return expected


def generate(store: Store) -> None:
    store.password.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    made: list[Path] = []
    try:
        password = secrets.token_hex(32)
        # This file must not exist yet, so it also stops two runs from racing.
        with uninterrupted():
            write_private(store.password, password)
            made.append(store.password)
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder)
            config, key, certificate, bundle = (work / name for name in ("config", "key", "certificate", "bundle"))
            config.write_text(CERTIFICATE, encoding="ascii")
            transfer = secrets.token_hex(32)
            run([OPENSSL, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "3650", "-config",
                 str(config), "-keyout", str(key), "-out", str(certificate)], "Making the certificate")
            run([OPENSSL, "pkcs12", "-export", "-inkey", str(key), "-in", str(certificate), "-name", NAME,
                 "-out", str(bundle), "-passout", "env:TRANSFER"], "Packing the certificate",
                env={**os.environ, "TRANSFER": transfer})
            made.append(store.keychain)
            security("Creating the signing keychain", "create-keychain", "-p", password, str(store.keychain))
            security("Turning off auto-lock", "set-keychain-settings", str(store.keychain))
            security("Unlocking the signing keychain", "unlock-keychain", "-p", password, str(store.keychain))
            security("Importing the certificate", "import", str(bundle), "-f", "pkcs12", "-k",
                     str(store.keychain), "-x", "-P", transfer, "-T", CODESIGN)
            security("Allowing codesign to use the key", "set-key-partition-list", "-S", "apple-tool:,apple:",
                     "-s", "-k", password, str(store.keychain))
        found = certificates(store)
        if len(found) != 1:
            raise Problem("The new keychain does not hold exactly one certificate")
        made.append(store.fingerprint)
        write_private(store.fingerprint, found[0])
        check(store)
    except BaseException:
        # Remove only what this run made. Nothing was signed with it yet.
        with uninterrupted():
            for path in made:
                path.unlink(missing_ok=True)
        raise


def create(store: Store) -> str:
    present = [path for path in store.files if os.path.lexists(path)]
    if not present:
        generate(store)
        print(f'Created "{NAME}" in {store.keychain}', file=sys.stderr)
    elif len(present) != len(store.files):
        raise Problem("Only part of the local signing identity exists. It was left alone. "
                      "Replacing it drops Canopy's macOS permissions. See docs/packaging.md.")
    return check(store)


def existing(store: Store) -> str:
    if not all(os.path.lexists(path) for path in store.files):
        raise Problem("There is no complete local signing identity. Run: scripts/local-signing.py create")
    return check(store)


def build(store: Store) -> int:
    fingerprint = existing(store)
    wrapper = Path(__file__).resolve().with_name("local-dev-identity.py")
    child = subprocess.Popen([sys.executable, str(wrapper), "--build", "--identity", NAME,
                              "--keychain", str(store.keychain), "--fingerprint", fingerprint])
    try:
        return child.wait()
    except BaseException:
        child.terminate()
        child.wait()
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("create", "status", "build"))
    command = parser.parse_args().command
    os.umask(0o077) if command != "build" else None
    try:
        store = Store()
        with search_list_kept(store):
            if command == "build":
                return build(store)
            print((create if command == "create" else existing)(store))
    except (Problem, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
