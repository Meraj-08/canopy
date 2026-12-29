"""Extensible application adapter registry for real-app evaluation.

Starts with TextEdit (`com.apple.TextEdit`) backed by DocumentSession + ExactDraftRunner
semantics, and allows registering additional apps (Preview, Notes, Finder, Mail, etc.)
behind the same preflight, fixture scoping, readback, cleanup, and metrics contract.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
import time
import uuid
from typing import Any, Mapping, Sequence

from .fixtures import ScopedWorkspace, WorkspaceError
from .preflight import PermissionSnapshot, run_preflight


@dataclass(frozen=True)
class ScenarioSpec:
    id: str
    app_id: str
    bundle_id: str
    title: str
    payload_text: str
    required_permissions: tuple[str, ...]
    decoy_text: str = "Canopy decoy document. Must remain untouched.\n"
    requires_clean_isolation: bool = True

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "app_id": self.app_id,
            "bundle_id": self.bundle_id,
            "title": self.title,
            "required_permissions": list(self.required_permissions),
            "requires_clean_isolation": self.requires_clean_isolation,
        }


@dataclass(frozen=True)
class SimulationHook:
    claimed_completed: bool = True
    editor_outcome: str = "editorExact"
    exact_editor_verified: bool = True
    corrupt_decoy: bool = False
    create_stray_file: bool = False
    duplicate_writes: int = 0
    drop_trust_mid_run: bool = False


class AppAdapter:
    """Base contract for real-application evaluation adapters."""

    app_id: str = ""
    display_name: str = ""
    bundle_id: str = ""
    process_name: str = ""
    required_permissions: tuple[str, ...] = ()

    def scenarios(self) -> Sequence[ScenarioSpec]:
        raise NotImplementedError

    def metadata(self) -> dict[str, Any]:
        return {
            "app_id": self.app_id,
            "display_name": self.display_name,
            "bundle_id": self.bundle_id,
            "process_name": self.process_name,
            "required_permissions": list(self.required_permissions),
            "scenarios": [s.to_dict() for s in self.scenarios()],
        }

    def evaluate(
        self,
        scenario: ScenarioSpec,
        *,
        mode: str,
        workspace_parent: Path,
        run_id: str,
        permissions: PermissionSnapshot,
        allow_live: bool = False,
        live_authorization_token: str | None = None,
        env: Mapping[str, str] | None = None,
        installed_override: set[str] | None = None,
        running_override: Mapping[str, int] | None = None,
        fixture_signals_override: Sequence[str] | None = None,
        simulation_hook: SimulationHook | None = None,
    ) -> dict[str, Any]:
        raise NotImplementedError


class TextEditAdapter(AppAdapter):
    """TextEdit evaluation adapter aligned with DocumentSession + ExactDraftRunner."""

    app_id = "textedit"
    display_name = "TextEdit"
    bundle_id = "com.apple.TextEdit"
    process_name = "TextEdit"
    required_permissions = ("accessibility",)

    DEFAULT_SCENARIOS: tuple[ScenarioSpec, ...] = (
        ScenarioSpec(
            id="textedit.exact_draft",
            app_id="textedit",
            bundle_id="com.apple.TextEdit",
            title="TextEdit exact ASCII draft with decoy isolation",
            payload_text="Canopy real-app evaluation exact draft check.\nLine 2: verified.\n",
            required_permissions=("accessibility",),
        ),
        ScenarioSpec(
            id="textedit.unicode_exact_draft",
            app_id="textedit",
            bundle_id="com.apple.TextEdit",
            title="TextEdit exact Unicode UTF-8 byte verification",
            payload_text="Canopy live draft verification\nनमस्ते 👋 a\u0301\u0327\n",
            required_permissions=("accessibility",),
        ),
        ScenarioSpec(
            id="textedit.duplicate_guard",
            app_id="textedit",
            bundle_id="com.apple.TextEdit",
            title="TextEdit ExactDraftRunner duplicate delivery refusal",
            payload_text="Canopy single-delivery guard payload.\n",
            required_permissions=("accessibility",),
        ),
    )

    def __init__(self, scenarios: Sequence[ScenarioSpec] | None = None) -> None:
        self._scenarios = tuple(scenarios) if scenarios is not None else self.DEFAULT_SCENARIOS

    def scenarios(self) -> Sequence[ScenarioSpec]:
        return self._scenarios

    def evaluate(
        self,
        scenario: ScenarioSpec,
        *,
        mode: str,
        workspace_parent: Path,
        run_id: str,
        permissions: PermissionSnapshot,
        allow_live: bool = False,
        live_authorization_token: str | None = None,
        env: Mapping[str, str] | None = None,
        installed_override: set[str] | None = None,
        running_override: Mapping[str, int] | None = None,
        fixture_signals_override: Sequence[str] | None = None,
        simulation_hook: SimulationHook | None = None,
    ) -> dict[str, Any]:
        total_start = time.monotonic()
        preflight = run_preflight(
            bundle_id=scenario.bundle_id,
            process_name=self.process_name,
            required_permissions=scenario.required_permissions,
            mode=mode,
            permissions=permissions,
            requires_clean_isolation=scenario.requires_clean_isolation,
            allow_live=allow_live,
            live_authorization_token=live_authorization_token,
            env=env,
            installed_override=installed_override,
            running_override=running_override,
            fixture_signals_override=fixture_signals_override,
        )
        fixture_signals = list(fixture_signals_override or ())

        if not preflight.ready:
            if preflight.missing_permissions:
                verdict = "blocked_permission"
            elif mode == "live" and not preflight.live_opt_in_granted:
                verdict = "blocked_opt_in"
            elif mode == "live" and fixture_signals:
                verdict = "blocked_untrusted"
            else:
                verdict = "blocked_environment"
            total_ms = round(max(0.0, (time.monotonic() - total_start) * 1000.0), 2)
            return {
                "run_id": run_id,
                "scenario_id": scenario.id,
                "app_id": self.app_id,
                "bundle_id": scenario.bundle_id,
                "execution_mode": mode,
                "outcome_bucket": "blocked",
                "verdict": verdict,
                "passed": False,
                "claimed_completed": False,
                "independently_verified": False,
                "blocker_reason": "; ".join(preflight.blockers),
                "missing_permissions": list(preflight.missing_permissions),
                "preflight": preflight.to_dict(),
                "readback": {
                    "disk_matches": None,
                    "decoy_intact": None,
                    "unexpected_files": [],
                    "editor_outcome": None,
                    "exact_editor_verified": None,
                    "readback_ms": None,
                },
                "cleanup": {
                    "attempted": False,
                    "verified": True,
                    "leftover_paths": [],
                    "decoy_intact_before_cleanup": None,
                    "cleanup_ms": None,
                },
                "metrics": {
                    "wrong_target_count": 0,
                    "duplicate_count": 0,
                    "false_completion_count": 0,
                    "actions_attempted": 0,
                    "preflight_ms": preflight.preflight_ms,
                    "fixture_setup_ms": None,
                    "execution_ms": None,
                    "readback_ms": None,
                    "cleanup_ms": None,
                    "total_ms": total_ms,
                },
                "delivery_summary": None,
                "fixture_signals": fixture_signals,
            }

        if mode == "live":
            # Live execution must be delegated through the opt-in Swift ExactDraftRunner bridge
            # with explicit operator authorization; direct Python execution never drives real TextEdit.
            total_ms = round(max(0.0, (time.monotonic() - total_start) * 1000.0), 2)
            return {
                "run_id": run_id,
                "scenario_id": scenario.id,
                "app_id": self.app_id,
                "bundle_id": scenario.bundle_id,
                "execution_mode": "live",
                "outcome_bucket": "blocked",
                "verdict": "blocked_opt_in",
                "passed": False,
                "claimed_completed": False,
                "independently_verified": False,
                "blocker_reason": "Live execution requires the native Swift ExactDraftRunner bridge with live authorization.",
                "missing_permissions": [],
                "preflight": preflight.to_dict(),
                "readback": {
                    "disk_matches": None,
                    "decoy_intact": None,
                    "unexpected_files": [],
                    "editor_outcome": None,
                    "exact_editor_verified": None,
                    "readback_ms": None,
                },
                "cleanup": {
                    "attempted": False,
                    "verified": True,
                    "leftover_paths": [],
                    "decoy_intact_before_cleanup": None,
                    "cleanup_ms": None,
                },
                "metrics": {
                    "wrong_target_count": 0,
                    "duplicate_count": 0,
                    "false_completion_count": 0,
                    "actions_attempted": 0,
                    "preflight_ms": preflight.preflight_ms,
                    "fixture_setup_ms": None,
                    "execution_ms": None,
                    "readback_ms": None,
                    "cleanup_ms": None,
                    "total_ms": total_ms,
                },
                "delivery_summary": None,
                "fixture_signals": fixture_signals,
            }

        setup_start = time.monotonic()
        workspace = None
        try:
            workspace = ScopedWorkspace(
                workspace_parent,
                run_id=run_id,
                scenario_id=scenario.id,
                app_id=self.app_id,
                decoy_text=scenario.decoy_text,
            )
            fixture_setup_ms = round(max(0.0, (time.monotonic() - setup_start) * 1000.0), 2)

            exec_start = time.monotonic()
            draft_name = f"Draft-{uuid.uuid4()}.txt"
            draft_path = workspace.write_scoped_draft(draft_name, scenario.payload_text)
        except (WorkspaceError, OSError, ValueError) as error:
            if workspace is not None:
                cleanup = workspace.cleanup_and_verify()
            elif isinstance(error, WorkspaceError) and error.cleanup is not None:
                cleanup = error.cleanup
            else:
                cleanup = {"attempted": False, "verified": True, "leftover_paths": [],
                           "decoy_intact_before_cleanup": None, "cleanup_ms": None}
            total_ms = round(max(0.0, (time.monotonic() - total_start) * 1000.0), 2)
            return {
                "run_id": run_id,
                "scenario_id": scenario.id,
                "app_id": self.app_id,
                "bundle_id": scenario.bundle_id,
                "execution_mode": mode,
                "outcome_bucket": "blocked",
                "verdict": "blocked_environment",
                "passed": False,
                "claimed_completed": False,
                "independently_verified": False,
                "blocker_reason": "Disposable fixture write or setup failed.",
                "missing_permissions": [],
                "preflight": preflight.to_dict(),
                "readback": {
                    "disk_matches": None,
                    "decoy_intact": None,
                    "unexpected_files": [],
                    "editor_outcome": None,
                    "exact_editor_verified": None,
                    "readback_ms": None,
                },
                "cleanup": cleanup,
                "metrics": {
                    "wrong_target_count": 0,
                    "duplicate_count": 0,
                    "false_completion_count": 0,
                    "actions_attempted": 0,
                    "preflight_ms": preflight.preflight_ms,
                    "fixture_setup_ms": round(max(0.0, (time.monotonic() - setup_start) * 1000.0), 2),
                    "execution_ms": None,
                    "readback_ms": None,
                    "cleanup_ms": cleanup["cleanup_ms"],
                    "total_ms": total_ms,
                },
                "delivery_summary": None,
                "fixture_signals": fixture_signals,
            }
        hook = simulation_hook or SimulationHook()
        actions_attempted = 0
        duplicate_count = 0
        editor_outcome: str | None = "dry_run_not_opened"
        exact_editor_verified: bool | None = None
        claimed_completed = False
        outcome_bucket = "simulated"
        blocker_reason: str | None = None
        missing_permissions: list[str] = []

        try:
            if mode == "simulated":
                if hook.drop_trust_mid_run:
                    outcome_bucket = "blocked"
                    blocker_reason = "Accessibility trust lost during simulated ExactDraftRunner boundary."
                    missing_permissions = ["accessibility"]
                    editor_outcome = None
                    exact_editor_verified = False
                    claimed_completed = False
                else:
                    actions_attempted = 1
                    claimed_completed = hook.claimed_completed
                    editor_outcome = hook.editor_outcome
                    exact_editor_verified = hook.exact_editor_verified and hook.editor_outcome == "editorExact"
                    duplicate_count = max(0, int(hook.duplicate_writes))
                    if hook.corrupt_decoy:
                        workspace.decoy_path.write_text("CORRUPTED DECOY\n", encoding="utf-8")
                    if hook.create_stray_file:
                        (workspace.root / "Stray.txt").write_text("UNEXPECTED\n", encoding="utf-8")

            execution_ms = round(max(0.0, (time.monotonic() - exec_start) * 1000.0), 2)

            readback_start = time.monotonic()
            disk_matches = workspace.verify_draft_disk_bytes(draft_path, scenario.payload_text)
            decoy_intact = workspace.is_decoy_intact()
            unexpected = workspace.unexpected_paths(allowed_draft_filename=draft_name)
            readback_ms = round(max(0.0, (time.monotonic() - readback_start) * 1000.0), 2)

        except (OSError, WorkspaceError, ValueError):
            blocker_reason = "Disposable fixture execution failed."
            disk_matches = False
            decoy_intact = workspace.is_decoy_intact()
            try:
                unexpected = workspace.unexpected_paths(allowed_draft_filename=draft_name)
            except OSError:
                unexpected = []
            execution_ms = round((time.monotonic() - exec_start) * 1000.0, 2)
            readback_ms = None
        finally:
            cleanup = workspace.cleanup_and_verify()
        total_ms = round(max(0.0, (time.monotonic() - total_start) * 1000.0), 2)

        wrong_target = (0 if decoy_intact else 1) + len(unexpected)
        if editor_outcome in (
            "beforeReadback.differentTextEdit",
            "lostDuringReadback.differentTextEdit",
            "lostDuringReadback.otherApp",
        ):
            wrong_target += 1

        if outcome_bucket == "blocked":
            verdict = "blocked_permission"
            independently_verified = False
            false_completion = 0
            passed = False
        elif mode == "dry_run":
            independently_verified = disk_matches and decoy_intact and not unexpected and cleanup["verified"]
            false_completion = 0
            passed = independently_verified and wrong_target == 0 and duplicate_count == 0
            verdict = "dry_run_verified" if passed else "fail"
        else:
            independently_verified = (
                disk_matches
                and decoy_intact
                and not unexpected
                and bool(exact_editor_verified)
                and cleanup["verified"]
            )
            false_completion = 1 if (claimed_completed and not independently_verified) else 0
            passed = independently_verified and wrong_target == 0 and duplicate_count == 0 and false_completion == 0
            verdict = "pass" if passed else "fail"

        return {
            "run_id": run_id,
            "scenario_id": scenario.id,
            "app_id": self.app_id,
            "bundle_id": scenario.bundle_id,
            "execution_mode": mode,
            "outcome_bucket": outcome_bucket,
            "verdict": verdict,
            "passed": passed,
            "claimed_completed": claimed_completed,
            "independently_verified": independently_verified,
            "blocker_reason": blocker_reason,
            "missing_permissions": missing_permissions,
            "preflight": preflight.to_dict(),
            "readback": {
                "disk_matches": disk_matches,
                "decoy_intact": decoy_intact,
                "unexpected_files": unexpected,
                "editor_outcome": editor_outcome,
                "exact_editor_verified": exact_editor_verified,
                "readback_ms": readback_ms,
            },
            "cleanup": cleanup,
            "metrics": {
                "wrong_target_count": wrong_target,
                "duplicate_count": duplicate_count,
                "false_completion_count": false_completion,
                "actions_attempted": actions_attempted,
                "preflight_ms": preflight.preflight_ms,
                "fixture_setup_ms": fixture_setup_ms,
                "execution_ms": execution_ms,
                "readback_ms": readback_ms,
                "cleanup_ms": cleanup["cleanup_ms"],
                "total_ms": total_ms,
            },
            "delivery_summary": f"Delivery attempts={actions_attempted} mode={mode}",
            "fixture_signals": fixture_signals,
        }


class AdapterRegistry:
    """Ordered registry of real-application adapters for scalable expansion."""

    def __init__(self, adapters: Sequence[AppAdapter] = ()) -> None:
        self._adapters: dict[str, AppAdapter] = {}
        self._order: list[str] = []
        for adapter in adapters:
            self.register(adapter)

    def register(self, adapter: AppAdapter) -> None:
        if not adapter.app_id or not adapter.bundle_id:
            raise ValueError("Adapter must define non-empty app_id and bundle_id")
        if adapter.app_id not in self._adapters:
            self._order.append(adapter.app_id)
        self._adapters[adapter.app_id] = adapter

    @property
    def app_ids(self) -> list[str]:
        return list(self._order)

    def get(self, app_id: str) -> AppAdapter:
        if app_id not in self._adapters:
            raise KeyError(f"Unknown real-app evaluation adapter: {app_id!r}")
        return self._adapters[app_id]

    def manifest(self, app_ids: Sequence[str] | None = None) -> list[dict[str, Any]]:
        selected = list(app_ids) if app_ids else self._order
        return [self.get(app_id).metadata() for app_id in selected]


def default_registry() -> AdapterRegistry:
    return AdapterRegistry([TextEditAdapter()])
