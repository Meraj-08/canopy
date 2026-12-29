"""Opt-in real-app evaluation runner and independent directory scorer.

Defaults strictly to safe `dry_run` mode. Refuses live execution unless explicit
opt-in, authorization token, and all preflight permissions are satisfied.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile
import uuid
from typing import Any, Mapping, Sequence

from .metrics import SCHEMA, summarize_report
from .preflight import LIVE_ENV_VAR, PermissionSnapshot, detect_fixture_signals
from .registry import AdapterRegistry, SimulationHook, default_registry


def plan_scenarios(
    *,
    registry: AdapterRegistry | None = None,
    apps: Sequence[str] | None = None,
) -> dict[str, Any]:
    reg = registry or default_registry()
    return {
        "schema": SCHEMA,
        "registered_apps": reg.app_ids,
        "adapters": reg.manifest(apps),
    }


def _run_native_bridge(
    *,
    mode: str,
    permissions: PermissionSnapshot,
    scratch_path: Path | None = None,
    apps: Sequence[str] | None = None,
    scenarios: Sequence[str] | None = None,
    caller_env: Mapping[str, str],
    live_authorization_token: str | None = None,
) -> dict[str, Any]:
    """Invoke Swift CanopyDesktop RealAppEvaluation bridge under the serialized build lock."""
    from benchmarks.mail_journey.run import run_native

    env = {
        "CANOPY_REAL_APP_EVAL_BRIDGE": "1",
        "CANOPY_REAL_APP_EVAL_MODE": mode,
        "CANOPY_REAL_APP_EVAL_PERMS": json.dumps(permissions.to_dict(), sort_keys=True),
    }
    if apps:
        env["CANOPY_REAL_APP_EVAL_APPS"] = ",".join(apps)
    if scenarios:
        env["CANOPY_REAL_APP_EVAL_SCENARIOS"] = ",".join(scenarios)
    if mode == "live":
        if caller_env.get(LIVE_ENV_VAR) != "1" or not live_authorization_token or not live_authorization_token.strip():
            raise ValueError("Missing native live authorization")
        env[LIVE_ENV_VAR] = caller_env[LIVE_ENV_VAR]
        env["CANOPY_REAL_APP_EVAL_TOKEN"] = live_authorization_token

    completed = run_native(
        scratch_path,
        "RealAppEvaluationBridgeTests/emitBridgeReport",
        environment=env,
        jobs=2,
    )
    if completed.returncode != 0:
        raise RuntimeError(f"Native real-app evaluation bridge failed:\n{completed.stdout}")
    prefix = "REAL_APP_EVAL "
    for line in completed.stdout.splitlines():
        if line.startswith(prefix):
            return json.loads(line.removeprefix(prefix))
    raise RuntimeError("Native real-app evaluation bridge produced no REAL_APP_EVAL JSON line.")


def run_evaluation(
    *,
    mode: str = "dry_run",
    registry: AdapterRegistry | None = None,
    apps: Sequence[str] | None = None,
    scenarios: Sequence[str] | None = None,
    workspace_root: Path | None = None,
    permissions: PermissionSnapshot | None = None,
    allow_live: bool = False,
    live_authorization_token: str | None = None,
    env: Mapping[str, str] | None = None,
    installed_override: set[str] | None = None,
    running_override: Mapping[str, int] | None = None,
    fixture_signals_override: Sequence[str] | None = None,
    simulation_hooks: Mapping[str, SimulationHook] | None = None,
    native_bridge: bool = False,
    scratch_path: Path | None = None,
    output_dir: Path | None = None,
) -> dict[str, Any]:
    """Run opt-in real-app evaluation and emit a strictly bucket-separated report."""
    if mode not in ("dry_run", "simulated", "live"):
        raise ValueError(f"Unsupported mode: {mode!r}")

    reg = registry or default_registry()
    selected_apps = list(apps) if apps else reg.app_ids
    adapters = [reg.get(app_id) for app_id in selected_apps]
    scenario_filter = set(scenarios) if scenarios else None
    if scenario_filter:
        available = {scenario.id for adapter in adapters for scenario in adapter.scenarios()}
        unknown = scenario_filter - available
        if unknown:
            raise ValueError(f"Unknown scenario IDs for selected apps: {', '.join(sorted(unknown))}")

    perms = permissions if permissions is not None else PermissionSnapshot.fail_closed_default()

    run_id = str(uuid.uuid4())
    source_env = dict(os.environ if env is None else env)
    signals = set(detect_fixture_signals(source_env))
    if native_bridge and mode == "live":
        # A synthetic test mapping cannot clear real process blockers or grant opt-in.
        signals.update(detect_fixture_signals())
        if os.environ.get(LIVE_ENV_VAR) != "1":
            source_env.pop(LIVE_ENV_VAR, None)
    fixture_signals = sorted(signals.union(fixture_signals_override or ()))
    live_authorized = bool(
        mode == "live"
        and allow_live
        and source_env.get(LIVE_ENV_VAR) == "1"
        and isinstance(live_authorization_token, str)
        and bool(live_authorization_token.strip())
        and not fixture_signals
    )

    if native_bridge and (mode != "live" or (live_authorized and perms.accessibility)):
        bridge_raw = _run_native_bridge(
            mode=mode,
            permissions=perms,
            scratch_path=scratch_path,
            apps=selected_apps,
            scenarios=scenarios,
            caller_env=source_env,
            live_authorization_token=live_authorization_token,
        )
        report = summarize_report(
            bridge_raw.get("trials") or (),
            run_id=str(bridge_raw.get("run_id", "")),
            requested_mode=mode,
            live_authorized=live_authorized and bridge_raw.get("live_authorized") is True,
            registered_apps=list(bridge_raw.get("registered_apps") or reg.app_ids),
        )
        if output_dir is not None:
            _write_report_dir(output_dir, report)
        return report

    raw_trials: list[dict[str, Any]] = []

    if workspace_root is not None:
        ws_parent = Path(workspace_root).expanduser().resolve()
        ws_parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        temp_ctx = None
    else:
        temp_ctx = tempfile.TemporaryDirectory(prefix="canopy-real-app-eval-")
        ws_parent = Path(temp_ctx.name).resolve()

    try:
        for app_id in selected_apps:
            adapter = reg.get(app_id)
            for scenario in adapter.scenarios():
                if scenario_filter is not None and scenario.id not in scenario_filter:
                    continue
                hook = (simulation_hooks or {}).get(scenario.id)
                trial = adapter.evaluate(
                    scenario,
                    mode=mode,
                    workspace_parent=ws_parent,
                    run_id=run_id,
                    permissions=perms,
                    allow_live=allow_live,
                    live_authorization_token=live_authorization_token,
                    env=source_env,
                    installed_override=installed_override,
                    running_override=running_override,
                    fixture_signals_override=fixture_signals,
                    simulation_hook=hook,
                )
                raw_trials.append(trial)
    finally:
        if temp_ctx is not None:
            temp_ctx.cleanup()

    report = summarize_report(
        raw_trials,
        run_id=run_id,
        requested_mode=mode,
        live_authorized=live_authorized,
        registered_apps=reg.app_ids,
    )

    if output_dir is not None:
        _write_report_dir(output_dir, report)

    return report


def _write_report_dir(output_dir: Path, report: dict[str, Any]) -> None:
    out_root = Path(output_dir).expanduser().resolve()
    out_root.mkdir(mode=0o700, parents=True, exist_ok=True)
    meta = {
        "schema": SCHEMA,
        "run_id": report["run_id"],
        "requested_mode": report["requested_mode"],
        "live_authorized": report["live_authorized"],
        "registered_apps": report["registered_apps"],
    }
    meta["trial_files"] = []
    trials_dir = out_root / "trials"
    trials_dir.mkdir(mode=0o700, exist_ok=True)
    for trial in report["trials"]:
        safe_name = trial["scenario_id"].replace("/", "_") + ".json"
        if not report["run_id"] or trial.get("run_id") != report["run_id"]:
            raise ValueError("Trial run_id differs from report")
        if safe_name in meta["trial_files"]:
            raise ValueError("Duplicate trial filename")
        meta["trial_files"].append(safe_name)
        (trials_dir / safe_name).write_text(
            json.dumps(trial, indent=2, ensure_ascii=False, sort_keys=True) + "\n",
            encoding="utf-8",
        )
    (out_root / "run_meta.json").write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out_root / "report.json").write_text(
        json.dumps(report, indent=2, ensure_ascii=False, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def score_directory(root: Path) -> dict[str, Any]:
    """Independently read and re-score saved trial artifacts from a real-app eval directory."""
    root = Path(root).expanduser().resolve()
    meta_path = root / "run_meta.json"
    if not meta_path.is_file():
        raise ValueError(f"Missing run_meta.json in {root}")
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    if meta.get("schema") != SCHEMA:
        raise ValueError(f"Unsupported real-app eval schema: {meta.get('schema')!r}")
    trials_dir = root / "trials"
    if not trials_dir.is_dir():
        raise ValueError(f"Missing trials/ directory in {root}")

    raw_trials: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    files = meta.get("trial_files")
    if files is None:  # Legacy directories still require matching run IDs.
        files = sorted(path.name for path in trials_dir.glob("*.json"))
    if not isinstance(files, list) or not meta.get("run_id"):
        raise ValueError("Invalid trial manifest or run_id")
    for name in files:
        if not isinstance(name, str) or Path(name).name != name or not name.endswith(".json"):
            raise ValueError("Invalid trial filename")
        path = trials_dir / name
        data = json.loads(path.read_text(encoding="utf-8"))
        if data.get("run_id") != meta["run_id"]:
            raise ValueError(f"Trial run_id differs from run_meta.json in {path.name}")
        scenario_id = str(data.get("scenario_id", ""))
        if not scenario_id or scenario_id in seen_ids:
            raise ValueError(f"Missing or duplicate scenario_id in {path.name}: {scenario_id!r}")
        seen_ids.add(scenario_id)
        raw_trials.append(data)

    return summarize_report(
        raw_trials,
        run_id=str(meta.get("run_id", "")),
        requested_mode=str(meta.get("requested_mode", "")),
        live_authorized=meta.get("live_authorized", False),
        registered_apps=list(meta.get("registered_apps") or ()),
    )
