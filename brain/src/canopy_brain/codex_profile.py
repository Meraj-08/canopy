"""One private app-server home for the local Canopy plan test."""
from __future__ import annotations

import asyncio
import errno
import hashlib
import json
import math
import os
import platform
import stat
import subprocess
import sys
import time
from pathlib import Path

from .subscription import SubscriptionError, tools_unverified
from .subscription_isolation import default_app_support_root

# These are the exact bits exercised by the local sandbox and loopback tests.
_DIGEST = "d8990e3ee7acfbc26f91265b12a1a83f0fee40d0e0f8f1f40a37d4ec21f499cf"

DEFAULT_LOCK_TIMEOUT_S = 0.25
MAX_LOCK_TIMEOUT_S = 30.0
_LOCK_POLL_S = 0.02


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
    return default_app_support_root()


def private(path: Path) -> None:
    path.mkdir(mode=0o700, exist_ok=True)
    st = path.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
        raise tools_unverified("codex-app-server")


def profile_is_private() -> bool:
    """Whether the profile is absent or safe to open. Reads no sign-in and creates nothing."""
    folder = root() / "Codex"
    for path in (folder, folder / "home", folder / "home/.codex"):
        try:
            st = path.lstat()
        except FileNotFoundError:
            return True
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
            return False
    return True


def _wipe_dir_fd(dir_fd: int) -> None:
    st = os.fstat(dir_fd)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        raise tools_unverified("codex-app-server")
    for entry in os.listdir(dir_fd):
        entry_st = os.lstat(entry, dir_fd=dir_fd)
        if stat.S_ISLNK(entry_st.st_mode):
            os.unlink(entry, dir_fd=dir_fd)
        elif stat.S_ISDIR(entry_st.st_mode):
            if entry_st.st_uid != os.getuid():
                raise tools_unverified("codex-app-server")
            child_fd = os.open(entry, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dir_fd)
            try:
                _wipe_dir_fd(child_fd)
            finally:
                os.close(child_fd)
            os.rmdir(entry, dir_fd=dir_fd)
        else:
            if entry_st.st_uid != os.getuid():
                raise tools_unverified("codex-app-server")
            os.unlink(entry, dir_fd=dir_fd)


def safe_wipe_tree(path: Path) -> None:
    """Recursively remove ``path`` using O_NOFOLLOW without ever following symlinks."""
    if not os.path.lexists(path):
        return
    parent_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            target_st = os.lstat(path.name, dir_fd=parent_fd)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(target_st.st_mode):
            os.unlink(path.name, dir_fd=parent_fd)
            return
        if not stat.S_ISDIR(target_st.st_mode):
            if target_st.st_uid != os.getuid():
                raise tools_unverified("codex-app-server")
            os.unlink(path.name, dir_fd=parent_fd)
            return
        if target_st.st_uid != os.getuid():
            raise tools_unverified("codex-app-server")
        dir_fd = os.open(path.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        try:
            _wipe_dir_fd(dir_fd)
        finally:
            os.close(dir_fd)
        os.rmdir(path.name, dir_fd=parent_fd)
    finally:
        os.close(parent_fd)


def _write_private_file(path: Path, data: bytes) -> None:
    parent_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(path.name, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600, dir_fd=parent_fd)
    finally:
        os.close(parent_fd)
    with os.fdopen(fd, "wb") as handle:
        handle.write(data)


class Profile:
    def __init__(self, *, lock_timeout_s: float = DEFAULT_LOCK_TIMEOUT_S):
        if isinstance(lock_timeout_s, bool) or not isinstance(lock_timeout_s, (int, float)) or not math.isfinite(lock_timeout_s) or lock_timeout_s < 0:
            raise SubscriptionError("busy", "Invalid Codex lock timeout.")
        timeout = min(float(lock_timeout_s), MAX_LOCK_TIMEOUT_S)

        self.fd: int | None = None
        self.locked = False
        base = root()
        # Canopy's shared folder may be 0755. Everything from Codex/ down must be private.
        base.mkdir(mode=0o700, parents=True, exist_ok=True)
        st = base.lstat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o022:
            raise tools_unverified("codex-app-server")
        codex_dir = base / "Codex"
        deadline = time.monotonic() + timeout
        try:
            while not self._try_lock(codex_dir):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise SubscriptionError("busy", "Close the other Codex check and try again.")
                time.sleep(min(_LOCK_POLL_S, remaining))
        except OSError:
            self.cleanup()
            raise SubscriptionError("busy", "Close the other Codex check and try again.") from None
        except BaseException:
            self.cleanup()
            raise

    @classmethod
    async def acquire(cls, *, lock_timeout_s: float) -> "Profile":
        """Wait for the lock without a thread, so a cancelled wait can never keep it."""
        deadline = time.monotonic() + min(lock_timeout_s, MAX_LOCK_TIMEOUT_S)
        while True:
            try:
                return cls(lock_timeout_s=0)
            except SubscriptionError as error:
                remaining = deadline - time.monotonic()
                if error.code != "busy" or remaining <= 0:
                    raise
            await asyncio.sleep(min(_LOCK_POLL_S, remaining))

    def _try_lock(self, codex_dir: Path) -> bool:
        import fcntl

        private(codex_dir)
        self.name = os.path.realpath(codex_dir)
        try:
            dir_fd = os.open(self.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        except FileNotFoundError:
            return False
        try:
            self.fd = os.open(".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600, dir_fd=dir_fd)
        except FileNotFoundError:
            return False  # Sign-out removed the folder between the two opens.
        except OSError:
            raise tools_unverified("codex-app-server") from None
        finally:
            os.close(dir_fd)
        st = os.fstat(self.fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            raise tools_unverified("codex-app-server")
        os.fchmod(self.fd, 0o600)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            # Sign-out unlinks .lock last. A lock on that old inode protects nothing.
            live = os.lstat(self.lock_path)
            self.locked = (live.st_dev, live.st_ino) == (st.st_dev, st.st_ino)
        except (BlockingIOError, FileNotFoundError):
            pass
        if not self.locked:
            os.close(self.fd)
            self.fd = None
        return self.locked

    @property
    def lock_path(self) -> Path:
        return Path(self.name) / ".lock"

    @property
    def codex_home(self) -> Path:
        return Path(os.path.realpath(str(Path(self.name) / "home" / ".codex")))

    @property
    def catalog(self) -> Path:
        return Path(self.name) / "models.json"

    def clear_transient(self) -> None:
        # Keep only Codex's own file sign-in and the provider lock. Never open or copy auth.json.
        directory = Path(self.name)
        for keep in ("home", ".codex", "auth.json"):
            private(directory)
            for child in list(directory.iterdir()):
                if child.name != keep and child != self.lock_path:
                    safe_wipe_tree(child)
            directory /= keep
            if keep != "auth.json" and directory.is_symlink():
                directory.unlink()

        auth = Path(self.name) / "home" / ".codex" / "auth.json"
        if os.path.lexists(auth):
            st = auth.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != os.getuid():
                raise tools_unverified("codex-app-server")

    def prepare(self, catalog: bytes) -> None:
        from .codex_inventory import LIVE_ENDPOINT
        self.clear_transient()
        _write_private_file(self.catalog, catalog)
        config = Path(self.name) / "home/.codex/config.toml"
        body = (
            f'openai_base_url = "{LIVE_ENDPOINT}"\n'
            f'model_catalog_json = {json.dumps(str(self.catalog))}\n'
        ).encode("utf-8")
        _write_private_file(config, body)

    def erase(self) -> None:
        # Unlink .lock last, so nobody else can enter while the sign-in still exists.
        folder = Path(self.name)
        try:
            for child in list(folder.iterdir()):
                if child.name != ".lock":
                    safe_wipe_tree(child)
            self.lock_path.unlink(missing_ok=True)
            try:
                folder.rmdir()
            except OSError as error:
                # Another check may already have started a new, empty profile here.
                if error.errno != errno.ENOTEMPTY or not os.path.lexists(self.lock_path):
                    raise
        except OSError:
            raise SubscriptionError("cleanup_failed", "Canopy could not remove the Codex folder.") from None
        self.locked = False  # cleanup() must not touch a folder this owner gave up.

    def cleanup(self) -> None:
        if self.fd is not None:
            try:
                if getattr(self, "locked", False) and os.path.lexists(self.name):
                    self.clear_transient()
            finally:
                os.close(self.fd)
                self.fd = None
                self.locked = False
