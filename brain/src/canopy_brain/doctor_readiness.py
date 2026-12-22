"""App-owned redacted readiness loader and combined doctor report.

Reads Canopy.app's allowlist-only ``readiness.json`` (written by the app on launch
and activation) and pairs it with ``canopy_brain.cli.collect_doctor_report`` so
users and agents can clearly distinguish:

* Canopy.app's own permissions, selected route recipients, and global shortcut state
  (what actually matters when the macOS app runs), vs
* The terminal/CLI Python runtime environment and env-var key names.

Guarantees:
* Zero secret/credential reads (never reads keychain or prints env var values).
* Zero network calls or online provider probes.
* Zero permission prompts or app launches.
* Strict allowlist filtering on ``readiness.json`` (treats file contents as untrusted).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections.abc import Callable, Iterator, Mapping
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .cli import _format_doctor_report, collect_doctor_report

READINESS_SCHEMA_VERSION = 1
DEFAULT_STALE_SECONDS = 300.0

ALLOWED_BUNDLE_IDENTIFIERS = frozenset({
    "dev.canopy.Canopy",
})
_NUMERIC_VERSION_RE = re.compile(r"^[0-9]+(?:\.[0-9]+){0,3}$")

ALLOWED_RECIPIENTS = frozenset({
    "unavailable", "external", "no_model", "local_runtime", "local_whisper",
    "openai", "google_gemini", "anthropic", "openrouter",
    "codex", "antigravity", "grok", "unknown",
})
ALLOWED_MODES = frozenset({"dry-run", "guide", "background", "drive"})
ALLOWED_INTEGRATIONS = frozenset({"canopy_uses_planner", "external_agent_uses_canopy"})
ALLOWED_CONNECTIONS = frozenset({"disconnected", "connecting", "connected", "stopped"})
ALLOWED_CAPTURE_STATES = frozenset({"off", "enabled", "active", "held", "unknown"})
ALLOWED_TARGETS = frozenset({"external", "known", "unknown"})
ALLOWED_SHORTCUT_NAMES = frozenset({
    "controlSpace", "controlOptionSpace", "controlShiftSpace", "disabled"
})
ALLOWED_SHORTCUT_STATUSES = frozenset({
    "active", "fallback", "unavailable", "disabled", "unknown"
})
ALLOWED_ISSUES = frozenset({
    "unresolved_effects",
    "accessibility",
    "screen_recording",
    "microphone",
    "input_monitoring",
    "drive_consent",
    "planner_key",
    "speech_key",
    "planner_route",
    "speech_route",
    "connection",
    "ambiguous_target",
    "shortcut_unavailable",
    "unknown_failure",
})
PERMISSION_KEYS = (
    "accessibility",
    "screen_recording",
    "microphone",
    "input_monitoring",
    "camera",
)

EXCLUDED_FIELDS = (
    "free_text",
    "goals",
    "ax_content",
    "paths",
    "endpoints",
    "app_identifiers",
    "credentials",
    "audio",
    "images",
)

SETTINGS_PATHS: dict[str, str] = {
    "accessibility": "System Settings > Privacy & Security > System & App Protection Override (named Accessibility before macOS 27.3)",
    "screen_recording": "System Settings > Privacy & Security > Screen Recording",
    "microphone": "System Settings > Privacy & Security > Microphone",
    "input_monitoring": "System Settings > Privacy & Security > Input Monitoring",
    "camera": "System Settings > Privacy & Security > Camera",
    "shortcut": "System Settings > Keyboard > Keyboard Shortcuts > Input Sources",
}


def default_readiness_path() -> Path:
    """Return Canopy.app's default Application Support readiness.json path."""
    return Path.home() / "Library" / "Application Support" / "Canopy" / "readiness.json"


def _safe_token(value: Any, allowed: frozenset[str], default: str = "unknown") -> str:
    return value if isinstance(value, str) and value in allowed else default


def _safe_identifier(value: Any, default: str = "unknown") -> str:
    if not isinstance(value, str):
        return default
    trimmed = value.strip()
    return trimmed if trimmed in ALLOWED_BUNDLE_IDENTIFIERS else default


def _safe_version(value: Any, default: str = "unknown") -> str:
    if not isinstance(value, str):
        return default
    trimmed = value.strip()
    return trimmed if _NUMERIC_VERSION_RE.fullmatch(trimmed) else default


class _NamesOnlyEnvView(Mapping[str, str]):
    """Exposes environment variable key existence only; never returns or reads secret values."""

    def __init__(self, key_names: frozenset[str]) -> None:
        # Exclude CANOPY_OWNER_TOKEN so cli.collect_doctor_report cannot inspect its length/value.
        self._visible_keys = frozenset(k for k in key_names if k != "CANOPY_OWNER_TOKEN")

    def __getitem__(self, key: str) -> str:
        if key in self._visible_keys:
            return "1"
        raise KeyError(key)

    def __iter__(self) -> Iterator[str]:
        return iter(self._visible_keys)

    def __len__(self) -> int:
        return len(self._visible_keys)


def _parse_iso_utc(raw: Any) -> datetime | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def _format_age(age_seconds: float | None) -> str:
    if age_seconds is None:
        return "unknown age"
    secs = max(0, int(round(age_seconds)))
    if secs < 60:
        return f"{secs}s ago"
    mins, rem = divmod(secs, 60)
    if mins < 60:
        return f"{mins}m {rem}s ago" if rem else f"{mins}m ago"
    hours, rem_m = divmod(mins, 60)
    return f"{hours}h {rem_m}m ago" if rem_m else f"{hours}h ago"


def load_app_readiness(
    path: Path | None = None,
    *,
    now: datetime | None = None,
    stale_after_seconds: float = DEFAULT_STALE_SECONDS,
) -> dict[str, Any]:
    """Load and validate Canopy.app's allowlist-only readiness.json without trusting extra fields."""
    target_path = default_readiness_path() if path is None else path
    current_time = datetime.now(timezone.utc) if now is None else now.astimezone(timezone.utc)

    base: dict[str, Any] = {
        "source": "app",
        "path": str(target_path),
        "present": False,
        "status": "missing",
        "stale": True,
        "stale_after_seconds": float(stale_after_seconds),
        "age_seconds": None,
        "updated_at": None,
        "error": None,
    }

    if not target_path.exists():
        base["error"] = "readiness_file_missing"
        return base

    try:
        raw_text = target_path.read_text(encoding="utf-8")
        payload = json.loads(raw_text)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        base["present"] = True
        base["status"] = "invalid"
        base["error"] = "readiness_file_unreadable_or_invalid_json"
        return base

    if not isinstance(payload, dict):
        base["present"] = True
        base["status"] = "invalid"
        base["error"] = "readiness_payload_not_object"
        return base

    schema_version = payload.get("schema_version")
    privacy = payload.get("privacy")
    if schema_version != READINESS_SCHEMA_VERSION or privacy != "allowlist_only":
        base["present"] = True
        base["status"] = "invalid"
        base["error"] = "readiness_schema_or_privacy_mismatch"
        return base

    local_only_raw = payload.get("local_only")
    drive_consent_raw = payload.get("drive_consent")
    if not isinstance(local_only_raw, bool) or not isinstance(drive_consent_raw, bool):
        base["present"] = True
        base["status"] = "invalid"
        base["error"] = "readiness_boolean_field_invalid"
        return base
    local_only = local_only_raw
    drive_consent = drive_consent_raw

    updated_dt = _parse_iso_utc(payload.get("updated_at"))
    if updated_dt is None:
        age_seconds: float | None = None
        is_stale = True
    else:
        raw_age = (current_time - updated_dt).total_seconds()
        age_seconds = max(0.0, raw_age)
        # Future timestamps beyond a small clock-skew allowance are treated as stale.
        is_stale = raw_age < -60.0 or raw_age > stale_after_seconds

    raw_perms = payload.get("permissions")
    perms: dict[str, bool] = {}
    if isinstance(raw_perms, dict):
        for key in PERMISSION_KEYS:
            val = raw_perms.get(key)
            perms[key] = bool(val) if isinstance(val, bool) else False
    else:
        for key in PERMISSION_KEYS:
            perms[key] = False

    raw_shortcut = payload.get("shortcut")
    if isinstance(raw_shortcut, dict):
        active_raw = raw_shortcut.get("active")
        shortcut = {
            "preferred": _safe_token(raw_shortcut.get("preferred"), ALLOWED_SHORTCUT_NAMES, "controlSpace"),
            "active": active_raw if isinstance(active_raw, str) and active_raw in ALLOWED_SHORTCUT_NAMES else None,
            "status": _safe_token(raw_shortcut.get("status"), ALLOWED_SHORTCUT_STATUSES, "unknown"),
        }
    else:
        shortcut = {"preferred": "controlSpace", "active": None, "status": "unknown"}

    raw_issues = payload.get("issues")
    issues: list[str] = []
    if isinstance(raw_issues, list):
        for item in raw_issues:
            if isinstance(item, str) and item in ALLOWED_ISSUES and item not in issues:
                issues.append(item)

    raw_unresolved = payload.get("unresolved_effects")
    unresolved_effects = (
        raw_unresolved if isinstance(raw_unresolved, int) and not isinstance(raw_unresolved, bool) and raw_unresolved >= 0 else 0
    )

    raw_pid = payload.get("pid")
    pid = raw_pid if isinstance(raw_pid, int) and not isinstance(raw_pid, bool) and raw_pid > 0 else None

    fallback_raw = payload.get("planner_fallback_recipient")
    fallback_recipient = (
        fallback_raw if isinstance(fallback_raw, str) and fallback_raw in ALLOWED_RECIPIENTS else None
    )

    if is_stale:
        status = "stale"
    elif "unresolved_effects" in issues or unresolved_effects > 0:
        status = "blocked"
    elif issues or not perms.get("accessibility", False):
        status = "warning"
    else:
        status = "ready"

    return {
        "source": "app",
        "path": str(target_path),
        "present": True,
        "status": status,
        "stale": is_stale,
        "stale_after_seconds": float(stale_after_seconds),
        "age_seconds": round(age_seconds, 1) if age_seconds is not None else None,
        "updated_at": updated_dt.isoformat().replace("+00:00", "Z") if updated_dt is not None else None,
        "schema_version": READINESS_SCHEMA_VERSION,
        "privacy": "allowlist_only",
        "pid": pid,
        "bundle_identifier": _safe_identifier(payload.get("bundle_identifier"), "unknown"),
        "app_version": _safe_version(payload.get("app_version"), "unknown"),
        "integration": _safe_token(payload.get("integration"), ALLOWED_INTEGRATIONS),
        "mode": _safe_token(payload.get("mode"), ALLOWED_MODES),
        "task_state": payload.get("task_state") if payload.get("task_state") in ("running", "idle") else "idle",
        "connection": _safe_token(payload.get("connection"), ALLOWED_CONNECTIONS),
        "planner_recipient": _safe_token(payload.get("planner_recipient"), ALLOWED_RECIPIENTS),
        "planner_fallback_recipient": fallback_recipient,
        "stt_recipient": _safe_token(payload.get("stt_recipient"), ALLOWED_RECIPIENTS),
        "microphone_capture": _safe_token(payload.get("microphone_capture"), ALLOWED_CAPTURE_STATES),
        "window_capture": _safe_token(payload.get("window_capture"), ALLOWED_CAPTURE_STATES),
        "app_target": _safe_token(payload.get("app_target"), ALLOWED_TARGETS),
        "permissions": perms,
        "local_only": local_only,
        "drive_consent": drive_consent,
        "shortcut": shortcut,
        "unresolved_effects": unresolved_effects,
        "issues": issues,
        "excluded": list(EXCLUDED_FIELDS),
        "error": None,
    }


def build_actionable_fixes(
    app_readiness: dict[str, Any],
    terminal_report: dict[str, Any],
) -> list[dict[str, str]]:
    """Build plain-language, scoped fixes for missing permissions, providers, shortcut, and runtime."""
    fixes: list[dict[str, str]] = []
    seen: set[tuple[str, str]] = set()

    def add_fix(scope: str, category: str, check_id: str, message: str, fix: str) -> None:
        key = (scope, check_id)
        if key in seen:
            return
        seen.add(key)
        fixes.append({
            "scope": scope,
            "category": category,
            "id": check_id,
            "message": message,
            "fix": fix,
        })

    app_status = app_readiness.get("status")
    if app_status == "missing":
        add_fix(
            "app",
            "runtime",
            "app_readiness_missing",
            "Canopy.app has not written readiness.json yet, so its own permissions and shortcut status are unknown.",
            "Open Canopy.app once (it writes readiness.json on launch and activation without prompting). Terminal permissions do not apply to Canopy.app.",
        )
    elif app_status == "invalid":
        add_fix(
            "app",
            "runtime",
            "app_readiness_invalid",
            "Canopy.app's readiness.json is unreadable or does not match allowlist schema v1.",
            "Launch or focus Canopy.app to regenerate readiness.json. Untrusted or malformed content was ignored.",
        )
    else:
        if app_readiness.get("stale"):
            age_label = _format_age(app_readiness.get("age_seconds"))
            add_fix(
                "app",
                "runtime",
                "app_readiness_stale",
                f"Canopy.app readiness snapshot is STALE ({age_label}). Do not treat it as current app state.",
                "Focus or reopen Canopy.app so it refreshes readiness.json with current permissions, route, and shortcut state.",
            )

        perms = app_readiness.get("permissions") or {}
        issues = set(app_readiness.get("issues") or [])
        unresolved = int(app_readiness.get("unresolved_effects") or 0)
        shortcut = app_readiness.get("shortcut") or {}

        if unresolved > 0 or "unresolved_effects" in issues:
            add_fix(
                "app",
                "safety",
                "unresolved_effects",
                f"{unresolved} unresolved desktop effect(s) reported by Canopy.app.",
                "Do not retry automatically. Inspect the target app and History; only eligible window geometry has a supported Undo.",
            )

        if not perms.get("accessibility", False) or "accessibility" in issues:
            add_fix(
                "app",
                "permission",
                "app_accessibility",
                "Canopy.app does not have Accessibility permission (access that a terminal or editor already has does not count).",
                f"In Canopy, open Setup > Permissions and press Allow. Then allow Canopy in {SETTINGS_PATHS['accessibility']}. If it is already allowed there, that entry belongs to an older build: remove it and press Allow again.",
            )

        if not perms.get("screen_recording", False) or "screen_recording" in issues:
            add_fix(
                "app",
                "permission",
                "app_screen_recording",
                "Canopy.app does not have Screen Recording permission (needed only for opted-in window images).",
                f"If you want window sharing, enable Canopy.app in {SETTINGS_PATHS['screen_recording']}, then quit and reopen Canopy.app.",
            )

        if "microphone" in issues or (
            app_readiness.get("microphone_capture") in ("enabled", "active")
            and not perms.get("microphone", False)
        ):
            add_fix(
                "app",
                "permission",
                "app_microphone",
                "Canopy.app does not have Microphone permission.",
                f"Keep the microphone off and use typed input, or enable Canopy.app in {SETTINGS_PATHS['microphone']}.",
            )

        if "input_monitoring" in issues or (
            app_readiness.get("mode") == "drive" and not perms.get("input_monitoring", False)
        ):
            add_fix(
                "app",
                "permission",
                "app_input_monitoring",
                "Canopy.app does not have Input Monitoring permission for Drive mode.",
                f"Use Guide or Watch, or enable Canopy.app in {SETTINGS_PATHS['input_monitoring']} before retrying Drive.",
            )

        if "drive_consent" in issues or (
            app_readiness.get("mode") == "drive" and not app_readiness.get("drive_consent", False)
        ):
            add_fix(
                "app",
                "safety",
                "app_drive_consent",
                "Drive mode is selected while Drive consent is off.",
                "Choose a non-Drive mode, or explicitly enable Drive mode in Canopy Settings.",
            )

        if app_readiness.get("planner_recipient") == "no_model":
            add_fix("app", "provider", "no_model", "Pip needs a model.",
                    "Connect a model in Canopy Settings > Models.")

        if "planner_key" in issues:
            add_fix(
                "app",
                "provider",
                "app_planner_key",
                "Selected planner route is missing credentials in Canopy.app (keys are never read by doctor).",
                "Open Canopy Settings > Models for the selected provider, or switch to a model on this Mac.",
            )

        if "speech_key" in issues:
            add_fix(
                "app",
                "provider",
                "app_speech_key",
                "Selected transcription route is missing credentials in Canopy.app.",
                "Choose local Whisper in Settings > Voice, or configure the selected transcription credential in Canopy Settings.",
            )

        if "planner_route" in issues or (
            app_readiness.get("local_only")
            and app_readiness.get("planner_recipient") in (
                "openai", "google_gemini", "anthropic", "openrouter", "codex", "antigravity", "grok"
            )
        ):
            add_fix(
                "app",
                "provider",
                "app_planner_route",
                "Planner route configuration needs review (e.g., route changed, unconfigured, or blocked by Local-only).",
                "Review planner/fallback in Canopy Settings and approve a fresh route handshake, or select a model on this Mac when Local-only is on.",
            )

        if "speech_route" in issues:
            add_fix(
                "app",
                "provider",
                "app_speech_route",
                "Transcription route configuration needs review.",
                "Choose a configured transcription route in Settings > Voice, or keep the microphone off and use typed input.",
            )

        shortcut_status = shortcut.get("status", "unknown")
        if shortcut_status == "unavailable" or "shortcut_unavailable" in issues:
            add_fix(
                "app",
                "shortcut",
                "app_shortcut_unavailable",
                f"Global assistant shortcut ({shortcut.get('preferred', 'controlSpace')}) is unavailable in Canopy.app.",
                f"Pick another shortcut from the Canopy menu bar item → Shortcut, or check {SETTINGS_PATHS['shortcut']} for conflicts. You can still open Canopy from the menu bar or Dock.",
            )
        elif shortcut_status == "fallback":
            add_fix(
                "app",
                "shortcut",
                "app_shortcut_fallback",
                f"Preferred shortcut ({shortcut.get('preferred')}) conflicted; Canopy.app is using fallback ({shortcut.get('active')}).",
                f"Keep the fallback or change it from the Canopy menu bar item → Shortcut (or check {SETTINGS_PATHS['shortcut']}).",
            )

        if "connection" in issues:
            add_fix(
                "app",
                "runtime",
                "app_connection",
                "Canopy.app reported a local brain connection failure (doctor ran no connection probe).",
                "Check 'Start local Canopy Brain automatically', stop the session, and verify the local brain runtime checks below.",
            )

        if "ambiguous_target" in issues:
            add_fix(
                "app",
                "safety",
                "app_ambiguous_target",
                "The target app or window was ambiguous or unavailable.",
                "Bring one intended, non-secure window to the front and retry Preview. Canopy will not substitute another app.",
            )

    for check in terminal_report.get("checks") or []:
        if check.get("status") in ("blocked", "warning") and check.get("remediation"):
            add_fix(
                "terminal",
                "runtime",
                str(check.get("id", "terminal_check")),
                str(check.get("message", "")),
                str(check.get("remediation", "")),
            )

    return fixes


def collect_combined_doctor_report(
    *,
    readiness_path: Path | None = None,
    stale_after_seconds: float = DEFAULT_STALE_SECONDS,
    now: datetime | None = None,
    host: str = "127.0.0.1",
    port: int = 8765,
    app_bundle: Path | None = None,
    environ: Mapping[str, str] | None = None,
    python_version: tuple[int, int, int] | None = None,
    python_executable: str | None = None,
    in_virtualenv: bool | None = None,
    module_probe: Callable[[str], str | None] | None = None,
    signing_probe: Callable[[Path], dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Combine app-owned readiness.json with existing terminal/brain doctor checks."""
    # Check key-name existence only; never access secret values from os.environ or caller mappings.
    source_env = os.environ if environ is None else environ
    key_names = frozenset(source_env.keys())
    owner_token_present = "CANOPY_OWNER_TOKEN" in key_names
    names_only_env = _NamesOnlyEnvView(key_names)

    terminal_report = collect_doctor_report(
        host=host,
        port=port,
        app_bundle=app_bundle,
        environ=names_only_env,
        python_version=python_version,
        python_executable=python_executable,
        in_virtualenv=in_virtualenv,
        module_probe=module_probe,
        signing_probe=signing_probe,
    )
    if owner_token_present:
        for check in terminal_report.get("checks") or []:
            if check.get("id") == "owner_token":
                check["status"] = "warning"
                check["message"] = (
                    "CANOPY_OWNER_TOKEN is set (value not read; length/format unchecked)."
                )
                check.pop("remediation", None)
                break
    app_readiness = load_app_readiness(
        path=readiness_path,
        now=now,
        stale_after_seconds=stale_after_seconds,
    )
    actionable_fixes = build_actionable_fixes(app_readiness, terminal_report)

    terminal_status = str(terminal_report.get("status", "unknown"))
    app_status = str(app_readiness.get("status", "missing"))
    if terminal_status == "blocked" or app_status == "blocked":
        overall = "blocked"
    elif terminal_status == "warning" or app_status in ("warning", "stale", "missing", "invalid"):
        overall = "warning"
    else:
        overall = "ready"

    return {
        "schema_version": READINESS_SCHEMA_VERSION,
        "status": overall,
        "app_status": app_status,
        "terminal_status": terminal_status,
        "app_readiness": app_readiness,
        "terminal_report": terminal_report,
        "actionable_fixes": actionable_fixes,
        "network_calls_made": False,
        "credentials_accessed": False,
    }


def format_combined_doctor_report(report: dict[str, Any]) -> str:
    """Format combined doctor report with clear separation between app and terminal status."""
    app = report["app_readiness"]
    terminal = report["terminal_report"]
    lines = [
        f"Canopy Doctor (combined) · overall={report['status'].upper()} · "
        f"app={report['app_status'].upper()} · terminal={report['terminal_status'].upper()}",
        "Offline check only: no secret reads, no online probes, no permission prompts.",
        "",
        "Canopy.app's own readiness (permissions granted to Terminal do NOT apply here):",
    ]

    if app["status"] == "missing":
        lines.append(f"  [MISSING] {app['path']} not found. Launch Canopy.app to generate it.")
    elif app["status"] == "invalid":
        lines.append(f"  [INVALID] {app['path']} could not be validated ({app.get('error')}).")
    else:
        freshness = (
            f"STALE ({_format_age(app.get('age_seconds'))}; > {int(app['stale_after_seconds'])}s old)"
            if app.get("stale")
            else f"fresh ({_format_age(app.get('age_seconds'))})"
        )
        lines.append(f"  Snapshot: {app['status'].upper()} · {freshness} · pid={app.get('pid')} · version={app.get('app_version')}")
        lines.append(f"  Mode: {app['mode']} · Connection: {app['connection']} · Local-only: {app['local_only']} · Drive consent: {app['drive_consent']}")
        perms = app["permissions"]
        perm_str = ", ".join(f"{k}={'granted' if perms.get(k) else 'not_granted'}" for k in PERMISSION_KEYS)
        lines.append(f"  App permissions: {perm_str}")
        lines.append(f"  Recipients: planner={app['planner_recipient']} · stt={app['stt_recipient']}")
        shortcut = app["shortcut"]
        sc_active = shortcut.get("active") or "none"
        lines.append(f"  Shortcut: {shortcut['status']} (preferred={shortcut['preferred']}, active={sc_active})")
        lines.append(f"  Issues: {', '.join(app['issues']) if app['issues'] else 'none'}")

    lines.extend([
        "",
        "Terminal & brain runtime (matters only for CLI / canopy-brain commands):",
        _format_doctor_report(terminal),
    ])

    fixes = report.get("actionable_fixes") or []
    lines.append("")
    if not fixes:
        lines.append("What to fix: nothing reported in available offline state.")
    else:
        lines.append("What to fix:")
        for item in fixes:
            lines.append(f"  [{item['scope']}:{item['category']}] {item['message']}")
            lines.append(f"      fix: {item['fix']}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="canopy-doctor",
        description="Read-only Canopy doctor combining app-owned readiness.json with terminal/brain checks.",
    )
    parser.add_argument("--json", action="store_true", help="Emit structured JSON report")
    parser.add_argument(
        "--readiness-path",
        type=Path,
        default=None,
        help="Path to Canopy.app readiness.json (default: ~/Library/Application Support/Canopy/readiness.json)",
    )
    parser.add_argument(
        "--stale-seconds",
        type=float,
        default=DEFAULT_STALE_SECONDS,
        help=f"Seconds after which app readiness.json is marked stale (default: {int(DEFAULT_STALE_SECONDS)})",
    )
    parser.add_argument("--host", default="127.0.0.1", help="Loopback bind host to validate (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8765, help="Unprivileged port to validate (default: 8765)")
    parser.add_argument("--app-bundle", type=Path, default=None, help="Optional path to Canopy.app for read-only bundle checks")
    args = parser.parse_args(argv)

    report = collect_combined_doctor_report(
        readiness_path=args.readiness_path,
        stale_after_seconds=args.stale_seconds,
        host=args.host,
        port=args.port,
        app_bundle=args.app_bundle,
    )
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(format_combined_doctor_report(report))
    return 1 if report["status"] == "blocked" else 0


if __name__ == "__main__":
    raise SystemExit(main())
