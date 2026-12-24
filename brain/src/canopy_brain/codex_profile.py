"""One private app-server home for the local Canopy plan test."""
from __future__ import annotations

import hashlib
import json
import os
import platform
import shutil
import stat
import subprocess
import sys
from pathlib import Path

from .subscription import SubscriptionError, tools_unverified

# These are the exact bits exercised by the local sandbox and loopback tests.
_DIGEST = "d8990e3ee7acfbc26f91265b12a1a83f0fee40d0e0f8f1f40a37d4ec21f499cf"


def checked_binary(binary: str | None) -> bool:
    if not binary or not os.path.isfile(binary) or sys.platform != "darwin" or platform.mac_ver()[0] != "27.3":
        return False
    try:
        if subprocess.check_output(["/usr/sbin/sysctl", "-n", "kern.osversion"],
                                   timeout=2, stderr=subprocess.DEVNULL).strip() != b"26C62":
            return False
        with open(binary, "rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest() == _DIGEST
    except (OSError, subprocess.SubprocessError):
        return False


def root() -> Path:
    return Path.home() / "Library/Application Support/Canopy Plan Test"


def private(path: Path) -> None:
    path.mkdir(mode=0o700, exist_ok=True)
    st = path.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
        raise tools_unverified("codex-app-server")


class Profile:
    def __init__(self):
        import fcntl
        base = root()
        private(base)
        self.name = str(base / "Codex")
        self.fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            private(Path(self.name))
            self.locked = True
        except OSError:
            self.cleanup()
            raise SubscriptionError("busy", "Close the other Codex check and try again.") from None
        except BaseException:
            self.cleanup()
            raise

    @property
    def catalog(self):
        return Path(self.name) / "models.json"

    def clear_transient(self):
        # Keep only Codex's own file sign-in. Never open or copy its contents.
        directory = Path(self.name)
        for keep in ("home", ".codex", "auth.json"):
            private(directory)
            for child in directory.iterdir():
                if child.name == keep:
                    continue
                if child.is_symlink() or not child.is_dir():
                    child.unlink()
                else:
                    shutil.rmtree(child)
            directory /= keep
            if keep != "auth.json" and directory.is_symlink():
                directory.unlink()
        if os.path.lexists(directory):
            st = directory.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != os.getuid():
                raise tools_unverified("codex-app-server")

    def prepare(self, catalog: bytes) -> None:
        from .codex_inventory import LIVE_ENDPOINT
        self.clear_transient()
        with self.catalog.open("xb") as file:
            file.write(catalog)
        config = Path(self.name) / "home/.codex/config.toml"
        with config.open("x") as file:
            file.write(f'openai_base_url = "{LIVE_ENDPOINT}"\n')
            file.write(f'model_catalog_json = {json.dumps(str(self.catalog))}\n')

    def erase(self) -> None:
        shutil.rmtree(self.name)
        if os.path.lexists(self.name):
            raise SubscriptionError("cleanup_failed", "Canopy could not remove the Codex folder.")

    def cleanup(self) -> None:
        if self.fd is not None:
            try:
                if getattr(self, "locked", False) and os.path.lexists(self.name):
                    self.clear_transient()
            finally:
                os.close(self.fd)
                self.fd = None
