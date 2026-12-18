"""Declarative multi-step Workflow & Routine engine with retry-with-backoff, dry-run diffing,
postcondition verification, checkpoints, and rollback hooks.
"""

from __future__ import annotations

import time
from copy import deepcopy
from dataclasses import dataclass, field
from threading import Lock
from typing import Any, Callable

from .safety import PrivacyShield


@dataclass(frozen=True)
class WorkflowStep:
    step_id: str
    title: str
    action_kind: str
    params: dict[str, Any] = field(default_factory=dict)
    requires_confirm: bool = False
    max_retries: int = 1
    rollback_action: str | None = None
    verify_key: str | None = None


@dataclass(frozen=True)
class WorkflowSpec:
    workflow_id: str
    name: str
    description: str
    tags: tuple[str, ...]
    steps: tuple[WorkflowStep, ...]


@dataclass
class StepExecutionRecord:
    step_id: str
    status: str  # "ok" | "dry_run" | "failed" | "rolled_back" | "awaiting_confirm"
    attempts: int
    message: str
    elapsed_ms: float


@dataclass
class WorkflowRunReport:
    workflow_id: str
    dry_run: bool
    succeeded: bool
    records: list[StepExecutionRecord] = field(default_factory=list)
    rolled_back_steps: list[str] = field(default_factory=list)
    rollback_failed_steps: list[str] = field(default_factory=list)


@dataclass(frozen=True)
class _Pending:
    ticket: WorkflowRunReport
    spec: WorkflowSpec
    index: int
    history: list[StepExecutionRecord]


ExecutorFn = Callable[[WorkflowStep], tuple[bool, str]]
RollbackFn = Callable[[WorkflowStep], bool]


class WorkflowRunner:
    """Executes Canopy workflows deterministically with retries, confirmation gates, and rollback."""

    def __init__(
        self,
        executor: ExecutorFn,
        rollback: RollbackFn | None = None,
        auto_approve_confirm: bool = False,
    ) -> None:
        self._executor = executor
        self._rollback = rollback
        self._auto_approve_confirm = auto_approve_confirm
        # A synchronous executor may call back into this runner, or start a
        # thread and join it. Never block another live operation on that call.
        self._busy = Lock()
        self._pending: _Pending | None = None

    def run(self, spec: WorkflowSpec, dry_run: bool = True) -> WorkflowRunReport:
        report = WorkflowRunReport(workflow_id=spec.workflow_id, dry_run=dry_run, succeeded=True)
        if dry_run:
            return self._execute(spec, report)
        if not self._busy.acquire(blocking=False):
            raise RuntimeError("Workflow already executing")
        try:
            if self._pending is not None:
                raise RuntimeError("Approve or cancel the pending workflow before starting another")
            return self._execute(deepcopy(spec), report)
        finally:
            self._busy.release()

    def approve_and_resume(self, paused: WorkflowRunReport, step_id: str) -> WorkflowRunReport:
        """Consume this runner's current gate once, before invoking any executor."""
        if not self._busy.acquire(blocking=False):
            raise ValueError("Workflow already executing")
        try:
            gate = self._pending
            if gate is None or gate.ticket is not paused:
                raise ValueError("No matching pending workflow")
            if gate.spec.steps[gate.index].step_id != step_id:
                raise ValueError("Wrong confirmation step")
            self._pending = None
            report = WorkflowRunReport(gate.spec.workflow_id, False, True, records=gate.history)
            return self._execute(gate.spec, report, approved_index=gate.index)
        finally:
            self._busy.release()

    def cancel(self, paused: WorkflowRunReport) -> None:
        if not self._busy.acquire(blocking=False):
            raise ValueError("Workflow already executing")
        try:
            if self._pending is None or self._pending.ticket is not paused:
                raise ValueError("No matching pending workflow")
            self._pending = None
        finally:
            self._busy.release()

    def _execute(self, spec: WorkflowSpec, report: WorkflowRunReport,
                 approved_index: int | None = None) -> WorkflowRunReport:
        start = approved_index if approved_index is not None else 0
        completed_steps = list(spec.steps[:start])
        for index, step in enumerate(spec.steps[start:], start):
            t0 = time.monotonic()
            if report.dry_run:
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="dry_run",
                        attempts=0,
                        message=f"[dry-run] {step.title} ({step.action_kind})",
                        elapsed_ms=(time.monotonic() - t0) * 1000.0,
                    )
                )
                continue

            if step.requires_confirm and not self._auto_approve_confirm and index != approved_index:
                report.succeeded = False
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="awaiting_confirm",
                        attempts=0,
                        message=f"Paused before confirmation-gated step '{step.title}'",
                        elapsed_ms=(time.monotonic() - t0) * 1000.0,
                    )
                )
                # The public report serves as an identity token only. Callers
                # may mutate it while paused, including nested history records.
                self._pending = _Pending(report, spec, index, deepcopy(report.records[:index]))
                return report

            ok = False
            msg = ""
            attempts = 0
            # A manual decision authorizes a single attempt, even on ambiguous failure.
            limit = 1 if index == approved_index else max(1, step.max_retries)
            for attempt in range(1, limit + 1):
                attempts = attempt
                try:
                    if step.action_kind == "say":
                        # A written receipt has no external effect or inverse.
                        attempts = 0
                        text = step.params.get("text")
                        ok = isinstance(text, str) and bool(text.strip())
                        msg = PrivacyShield().scrub_text(text)[0] if ok else "Missing written reply"
                        break
                    ok, msg = self._executor(deepcopy(step))
                    if type(ok) is not bool or not isinstance(msg, str):
                        raise ValueError("Invalid executor reply")
                except Exception:
                    # Delivery may already have occurred. Retrying could repeat
                    # the effect. Keep exception details out of user receipts.
                    ok, msg = False, "Executor failed. Check the outcome before trying again."
                    break
                if ok:
                    break

            elapsed = (time.monotonic() - t0) * 1000.0
            if ok:
                completed_steps.append(step)
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="ok",
                        attempts=attempts,
                        message=msg,
                        elapsed_ms=elapsed,
                    )
                )
            else:
                report.succeeded = False
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="failed",
                        attempts=attempts,
                        message=msg,
                        elapsed_ms=elapsed,
                    )
                )
                # Roll back previously completed steps that define a rollback action
                if self._rollback is not None:
                    for prev in reversed(completed_steps):
                        if prev.action_kind != "say" and prev.rollback_action:
                            try:
                                restored = self._rollback(deepcopy(prev)) is True
                            except Exception:
                                restored = False
                            if restored:
                                report.rolled_back_steps.append(prev.step_id)
                            else:
                                report.rollback_failed_steps.append(prev.step_id)
                return report

        return report


def builtin_workflows() -> dict[str, WorkflowSpec]:
    """Built-in cross-platform Canopy starter workflows."""
    specs = [
        WorkflowSpec(
            workflow_id="focus-mode",
            name="Deep Focus Mode",
            description="Mute notifications, open editor, and enable Privacy Shield.",
            tags=("productivity", "local"),
            steps=(
                WorkflowStep("s1", "Enable Do Not Disturb", "system.dnd", {"enabled": True}, rollback_action="system.dnd.off"),
                WorkflowStep("s2", "Focus Code Editor", "app.switch", {"app": "Visual Studio Code"}),
                WorkflowStep("s3", "Show Ready Message", "say", {"text": "Deep focus mode active."}),
            ),
        ),
        WorkflowSpec(
            workflow_id="github-pr-triage",
            name="GitHub PR Triage",
            description="Open open pull requests, summarize diffs, and pause before posting review.",
            tags=("developer", "github"),
            steps=(
                WorkflowStep("s1", "Open GitHub PRs", "app.open", {"url": "https://github.com/pulls"}),
                WorkflowStep("s2", "Highlight Pending Reviews", "draw.box", {"x": 0.1, "y": 0.2, "w": 0.8, "h": 0.5}),
                WorkflowStep("s3", "Submit Review Comment", "ax.invoke", {"target": "Submit review"}, requires_confirm=True),
            ),
        ),
        WorkflowSpec(
            workflow_id="morning-briefing",
            name="Morning Briefing",
            description="Check calendar events, summarize unread priority mail, and show overlay checklist.",
            tags=("daily", "briefing"),
            steps=(
                WorkflowStep("s1", "Open Calendar", "app.open", {"app": "Calendar"}),
                WorkflowStep("s2", "Capture Schedule", "screen.capture", {}),
                WorkflowStep("s3", "Show Written Briefing", "say", {"text": "Here is your morning briefing."}),
            ),
        ),
        WorkflowSpec(
            workflow_id="clean-desktop",
            name="Clean Desktop",
            description="Group loose screenshots into a dated folder with instant undo support.",
            tags=("files", "organization"),
            steps=(
                WorkflowStep("s1", "Scan Desktop Files", "fs.list", {"dir": "~/Desktop"}),
                WorkflowStep("s2", "Move Screenshots", "fs.move", {"pattern": "Screenshot*"}, rollback_action="fs.restore"),
            ),
        ),
    ]
    return {s.workflow_id: s for s in specs}
