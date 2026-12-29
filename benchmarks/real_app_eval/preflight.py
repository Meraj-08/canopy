"""Read-only permission and environment preflight for real-app evaluation.

Never prompts for, grants, or modifies macOS permissions or user settings.
"""
from __future__ import annotations

from dataclasses import dataclass, field
import os
from pathlib import Path
import platform
import subprocess
import time
from typing import Any, Mapping, Sequence

LIVE_ENV_VAR = "CANOPY_REAL_APP_EVAL_LIVE"
REQUIRED_PERMISSIONS_ALL = ("accessibility", "screen_recording", "input_monitoring", "automation")
FIXTURE_ENV_KEYS = (
    "XCTestConfigurationFilePath",
    "CANOPY_TEST_BRAIN_PYTHON",
    "CANOPY_DOCUMENT_TEST",
    "CANOPY_WEB_SMOKE",
    "CANOPY_VISION_TEST",
)

DEFAULT_APP_PATHS: dict[str, tuple[str, ...]] = {
    "com.apple.TextEdit": ("/System/Applications/TextEdit.app", "/Applications/TextEdit.app"),
    "com.apple.Preview": ("/System/Applications/Preview.app", "/Applications/Preview.app"),
    "com.apple.Notes": ("/System/Applications/Notes.app", "/Applications/Notes.app"),
    "com.apple.finder": ("/System/Library/CoreServices/Finder.app",),
    "com.apple.mail": ("/System/Applications/Mail.app", "/Applications/Mail.app"),
}


@dataclass(frozen=True)
class PermissionSnapshot:
    accessibility: bool = False
    screen_recording: bool = False
    input_monitoring: bool = False
    automation: bool = False

    def is_granted(self, permission: str) -> bool:
        if permission not in REQUIRED_PERMISSIONS_ALL:
            return False
        return bool(getattr(self, permission))

    def missing(self, required: Sequence[str]) -> list[str]:
        return [perm for perm in required if not self.is_granted(perm)]

    def to_dict(self) -> dict[str, bool]:
        return {
            "accessibility": self.accessibility,
            "screen_recording": self.screen_recording,
            "input_monitoring": self.input_monitoring,
            "automation": self.automation,
        }

    @classmethod
    def from_mapping(cls, data: Mapping[str, Any]) -> "PermissionSnapshot":
        unknown = set(data) - set(REQUIRED_PERMISSIONS_ALL)
        if unknown:
            raise ValueError(f"Unknown permission key(s): {', '.join(sorted(unknown))}")
        kwargs: dict[str, bool] = {}
        for key in REQUIRED_PERMISSIONS_ALL:
            val = data.get(key, False)
            if type(val) is not bool:
                raise ValueError(f"Permission {key!r} must be a boolean")
            kwargs[key] = val
        return cls(**kwargs)

    @classmethod
    def fail_closed_default(cls) -> "PermissionSnapshot":
        """Offline default: assume permissions are ungranted unless explicitly probed or supplied."""
        return cls(accessibility=False, screen_recording=False, input_monitoring=False, automation=False)


@dataclass(frozen=True)
class PreflightResult:
    ready: bool
    missing_permissions: list[str]
    blockers: list[str]
    app_installed: bool
    conflicting_instances: int
    live_opt_in_granted: bool
    preflight_ms: float
    permissions: dict[str, bool] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "ready": self.ready,
            "missing_permissions": list(self.missing_permissions),
            "blockers": list(self.blockers),
            "app_installed": self.app_installed,
            "conflicting_instances": self.conflicting_instances,
            "live_opt_in_granted": self.live_opt_in_granted,
            "preflight_ms": self.preflight_ms,
            "permissions": dict(self.permissions),
        }


def detect_fixture_signals(env: Mapping[str, str] | None = None) -> list[str]:
    source = os.environ if env is None else env
    return sorted(f"environment:{key}" for key in FIXTURE_ENV_KEYS if key in source)


def is_app_installed(bundle_id: str, *, installed_override: set[str] | None = None) -> bool:
    if installed_override is not None:
        return bundle_id in installed_override
    if platform.system() != "Darwin":
        return False
    for candidate in DEFAULT_APP_PATHS.get(bundle_id, ()):
        if Path(candidate).exists():
            return True
    return False


def running_instance_count(
    process_name: str,
    bundle_id: str,
    *,
    running_override: Mapping[str, int] | None = None,
) -> int:
    if running_override is not None:
        return int(running_override.get(bundle_id, 0))
    if platform.system() != "Darwin":
        return 0
    try:
        result = subprocess.run(["pgrep", "-x", process_name], text=True, capture_output=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return 0
    if result.returncode not in (0, 1):
        return 0
    return sum(1 for line in result.stdout.splitlines() if line.strip().isdigit())


def run_preflight(
    *,
    bundle_id: str,
    process_name: str,
    required_permissions: Sequence[str],
    mode: str,
    permissions: PermissionSnapshot,
    requires_clean_isolation: bool = True,
    allow_live: bool = False,
    live_authorization_token: str | None = None,
    env: Mapping[str, str] | None = None,
    installed_override: set[str] | None = None,
    running_override: Mapping[str, int] | None = None,
    fixture_signals_override: Sequence[str] | None = None,
) -> PreflightResult:
    """Perform read-only preflight gating; fails closed on any missing prerequisite."""
    start = time.monotonic()
    blockers: list[str] = []
    missing = permissions.missing(required_permissions)
    if missing:
        blockers.append(f"Missing required permissions: {', '.join(missing)}")

    app_installed = is_app_installed(bundle_id, installed_override=installed_override)
    if not app_installed:
        blockers.append(f"Target application {bundle_id} is not installed.")

    conflicting = running_instance_count(process_name, bundle_id, running_override=running_override)
    source_env = os.environ if env is None else env
    env_live_enabled = source_env.get(LIVE_ENV_VAR) == "1"
    has_token = isinstance(live_authorization_token, str) and bool(live_authorization_token.strip())
    live_opt_in_granted = bool(allow_live and env_live_enabled and has_token)

    fixture_signals = (
        sorted(fixture_signals_override)
        if fixture_signals_override is not None
        else detect_fixture_signals(source_env)
    )

    if mode == "live":
        if not live_opt_in_granted:
            blockers.append(
                f"Live mode requires explicit opt-in (--allow-live, {LIVE_ENV_VAR}=1, and authorization token)."
            )
        if fixture_signals:
            blockers.append(f"Fixture/test signals prohibit live provenance: {', '.join(fixture_signals)}")
        if requires_clean_isolation and conflicting > 0:
            blockers.append(
                f"Conflicting {process_name} instances running ({conflicting}); close unrelated windows first."
            )

    elapsed_ms = round(max(0.0, (time.monotonic() - start) * 1000.0), 2)
    return PreflightResult(
        ready=not blockers,
        missing_permissions=missing,
        blockers=blockers,
        app_installed=app_installed,
        conflicting_instances=conflicting,
        live_opt_in_granted=live_opt_in_granted,
        preflight_ms=elapsed_ms,
        permissions=permissions.to_dict(),
    )
