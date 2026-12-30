"""Shared BYOS provider isolation primitives for macOS.

Implements the Phase 0 foundation from ``docs/architecture/byo-subscriptions.md``:
- Safe Canopy-managed provider profile directories under
  ``~/Library/Application Support/Canopy/<Provider>/`` verified with ``0o700``,
  ``O_NOFOLLOW``, ``st_uid == geteuid()``, and canonicalized ``os.path.realpath()``.
- Per-provider exclusive ``flock`` (``Canopy/<Provider>/.lock``) with bounded
  timeout to serialize OAuth login, refresh-token rotation, discovery, and turns.
- Centralized macOS ``sandbox-exec`` deny-default Seatbelt profile generator
  with ``allow_agy_keyring: bool = False`` (default ``False``; strictly reserved
  for Antigravity ``agy 1.6.2``'s ``zalando/go-keyring`` lookup).
- Startup self-test proving kernel ``EPERM`` on a sentinel file outside allowed
  paths before any route may report ``plan_isolation_verified(route_id) == True``.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Iterator, Sequence
from contextlib import asynccontextmanager, contextmanager, nullcontext
from dataclasses import dataclass
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

try:
    import fcntl
except ImportError:  # Windows: the brain still imports, and every lock fails closed.
    fcntl = None  # type: ignore[assignment]


SANDBOX_EXEC_PATH = "/usr/bin/sandbox-exec"
SECURITY_BIN_PATH = "/usr/bin/security"
SELF_TEST_BINARY = "/bin/cat"

CANONICAL_ROUTE_ALIASES: dict[str, str] = {
    "codex-acp": "codex-app-server",
}

PROVIDER_DIR_NAMES: dict[str, str] = {
    "codex-app-server": "Codex",
    "codex-acp": "Codex",
    "antigravity-acp": "Antigravity",
    "grok-acp": "Grok",
    "claude-sdk": "ClaudeSDK",
}

_FORBIDDEN_SBPL_CHARS = ('"', "\\", "\n", "\r", "\0")
_DATA_ROOT_NAMES = frozenset({"Canopy", "Canopy Plan Test", "Canopy Typing Test"})
_MACH_NAME = re.compile(r"[A-Za-z0-9_.-]+")
# Reaching any of these would hand a sandboxed CLI Keychain items or the desktop.
_FORBIDDEN_MACH = ("com.apple.securityserver", "com.apple.securityd", "com.apple.secd", "com.apple.windowserver",
                   "com.apple.pasteboard", "com.apple.pboard", "com.apple.tccd", "com.apple.coreservices",
                   "com.apple.axserver")
_SELF_TEST_PASSED = False


class SubscriptionIsolationError(PermissionError):
    """Raised when provider directory hygiene or sandbox preconditions fail."""


class SubscriptionLockTimeoutError(TimeoutError):
    """Raised when the per-provider exclusive lock cannot be acquired in time."""


@dataclass(frozen=True, slots=True)
class ProviderProfile:
    """Canonicalized, ownership-verified Canopy provider isolation layout."""

    route_id: str
    provider_dir_name: str
    root: Path
    lock_path: Path

    @property
    def codex_home(self) -> Path:
        return self.root / "home" / ".codex"

    @property
    def agy_gemini_dir(self) -> Path:
        return self.root / "gemini"

    @property
    def agy_app_data_dir(self) -> Path:
        # agy takes this as a name relative to --gemini-dir and refuses an absolute path.
        return self.agy_gemini_dir / "app-data"

    @property
    def grok_home(self) -> Path:
        return self.root / "home"

    @property
    def grok_dir(self) -> Path:
        return self.root / "home" / ".grok"


def canonical_route_id(route_id: str) -> str:
    """Normalize supported Codex aliases to the canonical ``codex-app-server`` ID."""
    cleaned = route_id.strip().lower()
    return CANONICAL_ROUTE_ALIASES.get(cleaned, cleaned)


def provider_dir_name(route_id: str) -> str:
    """Return the Canopy Application Support subdirectory name for a subscription route."""
    name = PROVIDER_DIR_NAMES.get(canonical_route_id(route_id))
    if name is None:
        raise SubscriptionIsolationError(f"Unsupported subscription isolation route: {route_id!r}")
    return name


def default_app_support_root(*, home: Path | None = None) -> Path:
    """Return this build's Application Support root. Test builds select theirs by name."""
    name = os.environ.get("CANOPY_DATA_ROOT_NAME", "Canopy")
    if name not in _DATA_ROOT_NAMES:
        raise SubscriptionIsolationError("Unknown Canopy data folder name.")
    base_home = Path.home() if home is None else Path(home)
    return base_home / "Library" / "Application Support" / name


def _validate_component(part: str) -> None:
    if not part or part in {".", ".."} or "\0" in part or "/" in part:
        raise SubscriptionIsolationError(f"Invalid path component: {part!r}")


def _verify_dir_fd(fd: int, expected_uid: int) -> os.stat_result:
    info = os.fstat(fd)
    if not stat.S_ISDIR(info.st_mode):
        raise SubscriptionIsolationError("Expected a directory during isolation path verification.")
    if info.st_uid != expected_uid:
        raise SubscriptionIsolationError("Directory owner does not match current user.")
    return info


def _open_dir(part: str, dir_fd: int | None = None) -> int:
    return os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=dir_fd)


def _base_anchor(base_dir: Path | None) -> tuple[Path, tuple[str, ...]]:
    """Split the data root into a canonical anchor and the parts walked without following links."""
    if base_dir is None:
        home = Path.home()
        return Path(os.path.realpath(home)), default_app_support_root(home=home).relative_to(home).parts
    base = Path(base_dir)
    return Path(os.path.realpath(base.parent)), (base.name,)


def _open_or_create_dir_chain(
    anchor: Path,
    relative_parts: Sequence[str],
    *,
    private_from_index: int = 0,
) -> Path:
    """Walk ``anchor / relative_parts`` using ``O_NOFOLLOW``, creating missing dirs safely.

    Every component at or after ``private_from_index`` is enforced to mode ``0o700``
    and verified to be a non-symlink directory owned by ``os.geteuid()``.
    """
    uid = os.geteuid()
    canonical_anchor = Path(os.path.realpath(anchor))
    try:
        fd = _open_dir(str(canonical_anchor))
    except OSError as exc:
        raise SubscriptionIsolationError("Anchor directory could not be opened safely.") from exc

    try:
        _verify_dir_fd(fd, uid)
        current = canonical_anchor
        for index, part in enumerate(relative_parts):
            _validate_component(part)
            make_private = index >= private_from_index
            mode = 0o700 if make_private else 0o755
            try:
                next_fd = _open_dir(part, fd)
            except FileNotFoundError:
                try:
                    os.mkdir(part, mode, dir_fd=fd)
                except FileExistsError:
                    pass
                except OSError as exc:
                    raise SubscriptionIsolationError(f"Could not create directory {part!r}.") from exc
                try:
                    next_fd = _open_dir(part, fd)
                except OSError as exc:
                    raise SubscriptionIsolationError(f"Could not open created directory {part!r}.") from exc
            except OSError as exc:
                raise SubscriptionIsolationError(
                    f"Refusing unsafe or symlinked directory component {part!r}."
                ) from exc

            os.close(fd)
            fd = next_fd
            info = _verify_dir_fd(fd, uid)
            if make_private and stat.S_IMODE(info.st_mode) != 0o700:
                os.fchmod(fd, 0o700)
            current = current / part
    finally:
        os.close(fd)

    return Path(os.path.realpath(current))


def ensure_provider_profile(
    route_id: str,
    *,
    base_dir: Path | None = None,
    create_subdirs: bool = True,
) -> ProviderProfile:
    """Create and verify the ``0o700`` provider directory. Never follows a symlink below the anchor.

    ``base_dir`` replaces ``~/Library/Application Support/Canopy`` and is meant for tests.
    """
    canonical = canonical_route_id(route_id)
    dir_name = provider_dir_name(canonical)
    anchor, base_parts = _base_anchor(base_dir)
    root = _open_or_create_dir_chain(anchor, (*base_parts, dir_name), private_from_index=len(base_parts))

    if create_subdirs:
        if canonical == "codex-app-server":
            _open_or_create_dir_chain(root, ("home", ".codex"), private_from_index=0)
        elif canonical == "antigravity-acp":
            _open_or_create_dir_chain(root, ("gemini", "app-data"), private_from_index=0)
        elif canonical == "grok-acp":
            _open_or_create_dir_chain(root, ("home", ".grok"), private_from_index=0)

    return ProviderProfile(
        route_id=canonical,
        provider_dir_name=dir_name,
        root=root,
        lock_path=root / ".lock",
    )


def _unlink_tree_fd(parent_fd: int, name: str, expected_uid: int, *, keep: str | None = None) -> int:
    """Remove ``name`` below ``parent_fd``. Links are unlinked, never followed."""
    _validate_component(name)
    info = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    if info.st_uid != expected_uid:
        raise SubscriptionIsolationError("Refusing to delete an entry owned by another user.")
    if not stat.S_ISDIR(info.st_mode):
        os.unlink(name, dir_fd=parent_fd)
        return 1

    child_fd = _open_dir(name, parent_fd)
    removed = 0
    try:
        _verify_dir_fd(child_fd, expected_uid)
        for entry in os.listdir(child_fd):
            if entry != keep:
                removed += _unlink_tree_fd(child_fd, entry, expected_uid)
        if keep is not None:
            # The lock goes last, so nobody can take a fresh one while credentials remain.
            try:
                removed += _unlink_tree_fd(child_fd, keep, expected_uid)
            except FileNotFoundError:
                pass
    finally:
        os.close(child_fd)
    os.rmdir(name, dir_fd=parent_fd)
    return removed + 1


def wipe_provider_profile(
    route_id: str,
    *,
    base_dir: Path | None = None,
    only: Sequence[str] | None = None,
    lock_held: bool = False,
    timeout_s: float = 5.0,
) -> int:
    """Remove ``Canopy/<Provider>/`` and return the number of entries removed.

    Takes the provider lock unless ``lock_held`` says the caller already has it.
    ``only`` limits the wipe to those direct children (Antigravity's Disconnect
    passes ``("gemini", "app-data")``) and keeps the provider directory.
    """
    dir_name = provider_dir_name(route_id)
    anchor, base_parts = _base_anchor(base_dir)
    uid = os.geteuid()
    try:
        fd = _open_dir(str(anchor))
        try:
            _verify_dir_fd(fd, uid)
            for part in base_parts:
                next_fd = _open_dir(part, fd)
                os.close(fd)
                fd = next_fd
                _verify_dir_fd(fd, uid)
            os.close(_open_dir(dir_name, fd))  # A linked or missing provider directory stops here.
            root = anchor.joinpath(*base_parts, dir_name)
            with nullcontext() if lock_held else provider_lock(root / ".lock", timeout_s=timeout_s):
                if only is None:
                    return _unlink_tree_fd(fd, dir_name, uid, keep=".lock")
                root_fd = _open_dir(dir_name, fd)
                removed = 0
                try:
                    _verify_dir_fd(root_fd, uid)
                    for name in only:
                        try:
                            removed += _unlink_tree_fd(root_fd, name, uid)
                        except FileNotFoundError:
                            pass
                finally:
                    os.close(root_fd)
                return removed
        finally:
            os.close(fd)
    except FileNotFoundError:
        return 0
    except (SubscriptionIsolationError, SubscriptionLockTimeoutError):
        raise
    except OSError as exc:
        raise SubscriptionIsolationError("Could not safely remove the provider directory.") from exc


def _open_lock_fd(lock_path: Path) -> int | None:
    """None when another process was creating the file at the same moment, so try again."""
    uid = os.geteuid()
    try:
        dir_fd = _open_dir(str(lock_path.parent))
        try:
            _verify_dir_fd(dir_fd, uid)
            try:
                fd = os.open(
                    lock_path.name, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=dir_fd)
            except FileNotFoundError:
                # macOS reports this when several openers create one file together. If the
                # folder itself went away, the next try fails on opening the folder.
                return None
        finally:
            os.close(dir_fd)
    except SubscriptionIsolationError:
        raise
    except OSError as exc:
        raise SubscriptionIsolationError("Could not safely open provider lock file.") from exc

    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != uid:
            raise SubscriptionIsolationError("Provider lock file is not an owned regular file.")
        if stat.S_IMODE(info.st_mode) != 0o600:
            os.fchmod(fd, 0o600)
    except BaseException:
        os.close(fd)
        raise
    return fd


def _try_lock(lock_path: Path) -> int | None:
    """Return a locked descriptor, or None while another holder has it.

    A wipe unlinks the lock file it holds, so a waiter can win a lock on a dead
    inode. Only a descriptor that is still the file at ``lock_path`` counts.
    """
    if fcntl is None:
        raise SubscriptionIsolationError("File locks are unavailable on this system.")
    fd = _open_lock_fd(lock_path)
    if fd is None:
        return None
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if os.path.samestat(os.fstat(fd), os.lstat(lock_path)):
            return fd
    except (BlockingIOError, FileNotFoundError):
        pass
    except BaseException:
        os.close(fd)
        raise
    os.close(fd)
    return None


def _lock_delays(timeout_s: float, poll_interval_s: float) -> Iterator[float]:
    deadline = time.monotonic() + max(0.0, timeout_s)
    while (remaining := deadline - time.monotonic()) > 0:
        yield min(poll_interval_s, remaining)
    raise SubscriptionLockTimeoutError("Timed out waiting for exclusive provider subscription lock.")


def _lock_target(target: ProviderProfile | Path) -> Path:
    return target.lock_path if isinstance(target, ProviderProfile) else Path(target)


@contextmanager
def provider_lock(
    target: ProviderProfile | Path, *, timeout_s: float = 30.0, poll_interval_s: float = 0.02,
) -> Iterator[None]:
    """Hold the exclusive ``Canopy/<Provider>/.lock``, waiting at most ``timeout_s``. Not reentrant."""
    path = _lock_target(target)
    delays = _lock_delays(timeout_s, poll_interval_s)
    while (fd := _try_lock(path)) is None:
        time.sleep(next(delays))
    try:
        yield
    finally:
        os.close(fd)  # Closing the only descriptor releases the flock.


@asynccontextmanager
async def async_provider_lock(
    target: ProviderProfile | Path, *, timeout_s: float = 30.0, poll_interval_s: float = 0.02,
) -> AsyncIterator[None]:
    """``provider_lock`` for coroutines. Waiting never blocks the event loop."""
    path = _lock_target(target)
    delays = _lock_delays(timeout_s, poll_interval_s)
    while (fd := _try_lock(path)) is None:
        await asyncio.sleep(next(delays))
    try:
        yield
    finally:
        os.close(fd)


def _canonical_sbpl_path(raw: str | Path, *, label: str) -> str:
    text = str(raw).strip()
    if not text:
        raise SubscriptionIsolationError(f"Missing required sandbox path for {label}.")
    resolved = os.path.realpath(text)
    if not os.path.isabs(resolved):
        raise SubscriptionIsolationError(f"Sandbox path for {label} must be absolute.")
    if any(ch in resolved for ch in _FORBIDDEN_SBPL_CHARS):
        raise SubscriptionIsolationError(f"Unsafe characters in sandbox path for {label}.")
    return resolved


def _unique_sbpl_paths(items: Sequence[str | Path], *, label: str) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        path = _canonical_sbpl_path(item, label=label)
        if path not in seen:
            seen.add(path)
            out.append(path)
    return out


def _mutable_sbpl_path(raw: str | Path, *, label: str) -> str:
    """A writable subtree may never contain the user's home folder."""
    path = _canonical_sbpl_path(raw, label=label)
    if Path(os.path.realpath(Path.home())).is_relative_to(path):
        raise SubscriptionIsolationError(f"Sandbox path for {label} is too broad.")
    return path


def _sbpl_rule(rule: str, filters: Sequence[str]) -> list[str]:
    return [f"(allow {rule}", *(f"    {item}" for item in filters), ")"]


def build_seatbelt_profile(
    *,
    route_id: str,
    vendor_binary: str | Path,
    provider_home: str | Path,
    turn_dir: str | Path,
    extra_read_subpaths: Sequence[str | Path] = (),
    extra_mach_services: Sequence[str] = (),
    preference_domains: Sequence[str] = (),
    loopback_ports: Sequence[int] = (),
    allow_loopback_listener: bool = False,
    allow_network_https: bool = True,
    allow_agy_keyring: bool = False,
    real_home: str | Path | None = None,
) -> str:
    """Generate the deny-default ``sandbox-exec`` profile for discovery and turns.

    The child may run only ``vendor_binary``, write only ``provider_home`` and
    ``turn_dir``, and reach only HTTPS. ``loopback_ports`` admits Canopy's own
    local proxy or MCP server, one port at a time.

    ``allow_agy_keyring=True`` also admits ``/usr/bin/security``, the security
    daemons and ``real_home/Library/Keychains``. It is refused for every route
    except ``antigravity-acp``.
    """
    canonical = canonical_route_id(route_id)
    provider_dir_name(canonical)  # Rejects unknown routes.
    if allow_agy_keyring and canonical != "antigravity-acp":
        raise SubscriptionIsolationError("Keychain access is reserved for Antigravity.")
    if allow_agy_keyring and real_home is None:
        raise SubscriptionIsolationError("allow_agy_keyring=True requires real_home.")

    binary = _canonical_sbpl_path(vendor_binary, label="vendor_binary")
    if binary.startswith(("/bin/", "/usr/bin/", "/sbin/", "/usr/sbin/")) and binary != SELF_TEST_BINARY:
        raise SubscriptionIsolationError("A system tool cannot be the vendor binary.")
    for service in extra_mach_services:
        if not _MACH_NAME.fullmatch(service) or service.lower().startswith(_FORBIDDEN_MACH):
            raise SubscriptionIsolationError("Refusing an unsafe Mach service.")
    for domain in preference_domains:
        if not _MACH_NAME.fullmatch(domain):
            raise SubscriptionIsolationError("Refusing an unsafe preference domain.")
    for port in loopback_ports:
        if type(port) is not int or not 1024 <= port <= 65535:
            raise SubscriptionIsolationError("Refusing an invalid loopback port.")

    programs = [f'(literal "{binary}")']
    mutable = [
        f'(subpath "{_mutable_sbpl_path(provider_home, label="provider_home")}")',
        f'(subpath "{_mutable_sbpl_path(turn_dir, label="turn_dir")}")',
    ]
    services = [
        "com.apple.system.opendirectoryd.libinfo", "com.apple.mDNSResponder",
        "com.apple.SystemConfiguration.configd", "com.apple.trustd.agent", *extra_mach_services,
    ]
    if allow_agy_keyring:
        programs.append(f'(literal "{SECURITY_BIN_PATH}")')
        keychains = _canonical_sbpl_path(Path(str(real_home)) / "Library" / "Keychains", label="keychains")
        mutable.append(f'(subpath "{keychains}")')
        services += ["com.apple.SecurityServer", "com.apple.securityd"]

    home = Path(os.path.realpath(Path.home()))
    reads = _unique_sbpl_paths(extra_read_subpaths, label="read_subpath")
    if any(home.is_relative_to(path) for path in reads):
        raise SubscriptionIsolationError("Sandbox read path is too broad.")

    lines = [
        "(version 1)",
        "(deny default)",
        '(import "dyld-support.sb")',
        "(allow process-fork)",
        "(allow signal (target self))",
        "(allow sysctl-read)",
        "(allow file-read-metadata)",
        *_sbpl_rule("process-exec", programs),
        *_sbpl_rule("file-read* file-map-executable", [
            *programs, '(subpath "/System/Library")', '(subpath "/usr/lib")',
        ]),
        *_sbpl_rule("file-read*", [
            '(subpath "/usr/share")', '(subpath "/private/var/db/dyld")', '(subpath "/private/var/db/timezone")',
            '(literal "/Library/Preferences/com.apple.security.plist")',
            '(literal "/private/etc/hosts")', '(literal "/private/etc/resolv.conf")',
            '(literal "/private/etc/localtime")', '(subpath "/private/etc/ssl")',
            '(literal "/dev/null")', '(literal "/dev/urandom")', '(literal "/dev/random")',
        ]),
        '(allow file-write* (literal "/dev/null"))',
        *_sbpl_rule("file-read* file-write*", mutable),
        *_sbpl_rule("mach-lookup", [f'(global-name "{name}")' for name in dict.fromkeys(services)]),
    ]
    if reads:
        lines += _sbpl_rule("file-read* file-map-executable", [f'(subpath "{path}")' for path in reads])
    if preference_domains:
        lines.append("(deny user-preference-read user-preference-write)")
        lines += _sbpl_rule("user-preference-read",
                            [f'(preference-domain "{domain}")' for domain in preference_domains])
        lines.append('(allow ipc-posix-shm-read* (ipc-posix-name-prefix "apple.cfprefs."))')
    if allow_network_https:
        lines += _sbpl_rule("network-outbound", [
            '(remote tcp "*:443")', '(literal "/private/var/run/mDNSResponder")',
        ])
    if loopback_ports:
        lines += _sbpl_rule("network-outbound", [f'(remote tcp "localhost:{port}")' for port in loopback_ports])
    if allow_loopback_listener:
        lines.append('(allow network-bind network-inbound (local ip "localhost:*"))')
    return "\n".join(lines) + "\n"


def sandbox_exec_argv(profile_path: str | Path, argv: Sequence[str]) -> list[str]:
    """Wrap ``argv`` with ``/usr/bin/sandbox-exec -f <profile_path>``."""
    return [SANDBOX_EXEC_PATH, "-f", _canonical_sbpl_path(profile_path, label="profile_path"), *argv]


def reset_sandbox_self_test_cache() -> None:
    """Forget a passed self-test (used by unit tests)."""
    global _SELF_TEST_PASSED
    _SELF_TEST_PASSED = False


def _run_self_test(timeout_s: float) -> bool:
    with (
        tempfile.TemporaryDirectory(prefix="canopy-sb-allow-") as allow_raw,
        tempfile.TemporaryDirectory(prefix="canopy-sb-deny-") as deny_raw,
    ):
        allow_dir, deny_dir = Path(os.path.realpath(allow_raw)), Path(os.path.realpath(deny_raw))
        (allow_dir / "allowed").write_text("canopy-allowed", encoding="utf-8")
        (deny_dir / "sentinel").write_text("canopy-denied", encoding="utf-8")
        profile = allow_dir / "selftest.sb"
        profile.write_text(build_seatbelt_profile(
            route_id="codex-app-server", vendor_binary=SELF_TEST_BINARY,
            provider_home=allow_dir, turn_dir=allow_dir, allow_network_https=False,
        ), encoding="utf-8")

        def attempt(*argv: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                sandbox_exec_argv(profile, argv), stdin=subprocess.DEVNULL, capture_output=True, text=True,
                timeout=timeout_s, check=False, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"},
            )

        # The allowed read proves the probe runs, so a denial is the kernel's and not a launch failure.
        allowed = attempt(SELF_TEST_BINARY, str(allow_dir / "allowed"))
        if allowed.returncode != 0 or allowed.stdout != "canopy-allowed":
            return False
        for argv in ((SELF_TEST_BINARY, str(deny_dir / "sentinel")), (SECURITY_BIN_PATH, "list-keychains")):
            denied = attempt(*argv)
            if denied.returncode == 0 or denied.stdout or "Operation not permitted" not in denied.stderr:
                return False
        return True


def sandbox_self_test(*, force: bool = False, timeout_s: float = 5.0) -> bool:
    """Prove the kernel denies a file outside the profile and ``/usr/bin/security``.

    Only a pass is remembered, so one slow launch cannot disable plans until restart.
    """
    global _SELF_TEST_PASSED
    if _SELF_TEST_PASSED and not force:
        return True
    _SELF_TEST_PASSED = False
    if sys.platform != "darwin" or not os.access(SANDBOX_EXEC_PATH, os.X_OK):
        return False
    try:
        _SELF_TEST_PASSED = _run_self_test(timeout_s)
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return _SELF_TEST_PASSED


__all__ = [
    "CANONICAL_ROUTE_ALIASES",
    "PROVIDER_DIR_NAMES",
    "ProviderProfile",
    "SANDBOX_EXEC_PATH",
    "SECURITY_BIN_PATH",
    "SubscriptionIsolationError",
    "SubscriptionLockTimeoutError",
    "async_provider_lock",
    "build_seatbelt_profile",
    "canonical_route_id",
    "default_app_support_root",
    "ensure_provider_profile",
    "provider_dir_name",
    "provider_lock",
    "reset_sandbox_self_test_cache",
    "sandbox_exec_argv",
    "sandbox_self_test",
    "wipe_provider_profile",
]
