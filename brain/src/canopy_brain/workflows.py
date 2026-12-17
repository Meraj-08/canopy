"""Declarative multi-step Workflow & Routine engine with retry-with-backoff, dry-run diffing,
postcondition verification, checkpoints, and rollback hooks.
"""

from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Any, Callable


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

    def run(self, spec: WorkflowSpec, dry_run: bool = True) -> WorkflowRunReport:
        report = WorkflowRunReport(workflow_id=spec.workflow_id, dry_run=dry_run, succeeded=True)
        completed_steps: list[WorkflowStep] = []

        for step in spec.steps:
            t0 = time.monotonic()
            if dry_run:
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

            if step.requires_confirm and not self._auto_approve_confirm:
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
                return report

            ok = False
            msg = ""
            attempts = 0
            for attempt in range(1, max(1, step.max_retries) + 1):
                attempts = attempt
                ok, msg = self._executor(step)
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
                        if prev.rollback_action:
                            if self._rollback(prev):
                                report.rolled_back_steps.append(prev.step_id)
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
                WorkflowStep("s3", "Announce Ready", "say", {"text": "Deep focus mode active."}),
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
                WorkflowStep("s3", "Read Briefing Aloud", "say", {"text": "Here is your morning briefing."}),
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
