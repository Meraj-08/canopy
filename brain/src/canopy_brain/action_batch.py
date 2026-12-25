"""Safe multi-step action batching for consecutive reversible/pre-approved steps.

Allows the planner/executor loop to run a bounded sequence of low-risk,
reversible or pre-approved commands within a single turn while preserving all
Canopy safety guarantees:

- Halts immediately on Stop / cancellation.
- Halts immediately on target, window, or capture-binding mismatch.
- Halts immediately before any approval-requiring, destructive, ambiguous,
  secure, or non-allowlisted command (never weakening mandatory approval or
  takeover safety).
- Halts immediately on any failure, block, stale observation, or uncertain
  delivery (POSSIBLY_SENT / timeout).
"""

from __future__ import annotations

import uuid
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass, field
from typing import Any

from .commands import (
    Command,
    CommandKind as K,
    DRAW_KINDS,
    REVIEWED_GESTURES,
    VIEW_COMMAND,
    is_selection_shortcut,
)
from .dispatch import DispatchCertainty
from .protocol import AXElement

DEFAULT_MAX_BATCH_SIZE = 5

# Commands that always require single-step verification, approval, or handoff.
NEVER_BATCH_KINDS: frozenset[K] = frozenset({
    K.TYPE,
    K.AX_SET,
    K.OPEN,
    K.NEW_DOCUMENT,
    K.PIXEL_CLICK,
    K.VISUAL_CLICK,
    K.CLICK,
    K.DOUBLE,
    K.DRAG,
    K.HOLD,
    K.HOLD_MOUSE,
    K.RELEASE,
    K.RELEASE_MOUSE,
    K.SELECT,
    K.UNDO,
    K.DONE,
    K.SAY,
    K.ANSWER,
    K.TASK,
}) | REVIEWED_GESTURES

# Commands safe to batch unconditionally when Stop/target checks pass.
ALWAYS_SAFE_BATCH_KINDS: frozenset[K] = (
    frozenset({
        K.INSPECT,
        K.AX_READ,
        K.VERIFY,
        K.WAIT,
        K.FOCUS,
        K.SCROLL,
        K.MOVE_WINDOW,
        K.MAXIMIZE,
        K.MINIMIZE,
        K.NOTE,
    })
    | DRAW_KINDS
) - NEVER_BATCH_KINDS

_HALT_STATUSES: frozenset[str] = frozenset({
    "blocked",
    "failed",
    "stale",
    "stopped",
    "timeout",
    "unverified",
    "handoff",
    "incomplete",
})


@dataclass(slots=True, frozen=True)
class StepSafetyVerdict:
    safe: bool
    reason: str
    requires_approval: bool = False


def classify_batch_step(
    cmd: Command,
    *,
    control: AXElement | None = None,
) -> StepSafetyVerdict:
    """Determine whether a single command is safe to execute inside a multi-step batch.

    Zero weakening of mandatory approval or takeover safety: any command that
    mutates text, invokes an arbitrary click/menu/keystroke, targets a secure
    or ambiguous control, or carries ``review="required"`` is never batched.
    """
    if cmd.args.get("review") == "required" or cmd.options.get("review") == "required":
        return StepSafetyVerdict(False, "approval_required", requires_approval=True)

    if control is not None:
        if control.secure:
            return StepSafetyVerdict(False, "secure_control", requires_approval=True)
        if control.ambiguous:
            return StepSafetyVerdict(False, "ambiguous_control", requires_approval=True)
        if not control.enabled and not cmd.is_read_only:
            return StepSafetyVerdict(False, "disabled_control", requires_approval=False)

    if cmd.kind in NEVER_BATCH_KINDS:
        return StepSafetyVerdict(
            False,
            f"approval_required:{cmd.kind.value}",
            requires_approval=True,
        )

    if cmd.kind in ALWAYS_SAFE_BATCH_KINDS:
        return StepSafetyVerdict(True, f"safe:{cmd.kind.value}")

    if cmd.kind == K.PRESS:
        keys = str(cmd.args.get("keys") or "")
        if is_selection_shortcut(keys):
            return StepSafetyVerdict(True, "safe:selection_shortcut")
        return StepSafetyVerdict(False, "approval_required:press", requires_approval=True)

    if cmd.kind == K.MENU:
        item = str(cmd.args.get("value") or "")
        if VIEW_COMMAND.fullmatch(item):
            return StepSafetyVerdict(True, "safe:view_menu_toggle")
        return StepSafetyVerdict(False, "approval_required:menu", requires_approval=True)

    if cmd.kind == K.AX_PRESS:
        if control is not None and VIEW_COMMAND.fullmatch(control.label or ""):
            return StepSafetyVerdict(True, "safe:view_button_toggle")
        return StepSafetyVerdict(False, "approval_required:ax_press", requires_approval=True)

    return StepSafetyVerdict(False, f"unsupported:{cmd.kind.value}", requires_approval=True)


@dataclass(slots=True, frozen=True)
class ActionBatch:
    """Bounded sequence of candidate commands produced by a single planner turn."""

    commands: tuple[Command, ...]
    batch_id: str = field(default_factory=lambda: f"batch-{uuid.uuid4().hex[:12]}")
    max_size: int = DEFAULT_MAX_BATCH_SIZE

    def __post_init__(self) -> None:
        if self.max_size < 1:
            raise ValueError("max_size must be >= 1")
        if len(self.commands) > self.max_size:
            raise ValueError(f"Batch size {len(self.commands)} exceeds max_size {self.max_size}")

    def split_safe_prefix(
        self,
        elements: Mapping[int, AXElement] | None = None,
    ) -> tuple[list[Command], list[Command], StepSafetyVerdict | None]:
        """Split commands into (safe_prefix, remaining, halting_verdict)."""
        safe: list[Command] = []
        lookup = elements or {}
        for idx, cmd in enumerate(self.commands):
            control = lookup.get(cmd.element_ref) if cmd.element_ref is not None else None
            verdict = classify_batch_step(cmd, control=control)
            if not verdict.safe:
                return safe, list(self.commands[idx:]), verdict
            safe.append(cmd)
        return safe, [], None


@dataclass(slots=True)
class BatchExecutionResult:
    batch_id: str
    executed: list[Command] = field(default_factory=list)
    results: list[dict[str, Any]] = field(default_factory=list)
    remaining: list[Command] = field(default_factory=list)
    halted: bool = False
    halt_reason: str | None = None
    requires_approval: bool = False

    @property
    def executed_count(self) -> int:
        return len(self.executed)

    @property
    def all_succeeded(self) -> bool:
        return not self.halted and not self.remaining


StepExecutor = Callable[[Command], Awaitable[dict[str, Any]]]
StopCheck = Callable[[], bool]
TargetCheck = Callable[[], bool]
ElementsProvider = Callable[[], Mapping[int, AXElement]]


async def execute_safe_batch(
    batch: ActionBatch,
    execute_step: StepExecutor,
    *,
    stop_check: StopCheck | None = None,
    target_check: TargetCheck | None = None,
    elements_provider: ElementsProvider | None = None,
) -> BatchExecutionResult:
    """Execute consecutive safe commands in ``batch``, halting immediately on any hazard.

    Checks before *every* step:
    1. ``stop_check()`` -> halts with ``halt_reason="stopped"``.
    2. ``target_check()`` -> halts with ``halt_reason="target_mismatch"``.
    3. ``classify_batch_step(cmd, control=...)`` -> halts before executing if
       the step requires approval, touches a secure/ambiguous control, or is
       not in the safe allowlist.

    Checks after *every* step:
    - Any ``ok is False``, halt status, or uncertain delivery stops the batch
      immediately and returns unexecuted commands in ``remaining``.
    """
    outcome = BatchExecutionResult(batch_id=batch.batch_id)
    commands = list(batch.commands)

    for idx, cmd in enumerate(commands):
        if stop_check is not None and stop_check():
            outcome.halted = True
            outcome.halt_reason = "stopped"
            outcome.remaining = commands[idx:]
            return outcome

        if target_check is not None and not target_check():
            outcome.halted = True
            outcome.halt_reason = "target_mismatch"
            outcome.remaining = commands[idx:]
            return outcome

        elements = elements_provider() if elements_provider is not None else {}
        control = elements.get(cmd.element_ref) if cmd.element_ref is not None else None
        verdict = classify_batch_step(cmd, control=control)
        if not verdict.safe:
            outcome.halted = True
            outcome.halt_reason = verdict.reason
            outcome.requires_approval = verdict.requires_approval
            outcome.remaining = commands[idx:]
            return outcome

        result = await execute_step(cmd)
        outcome.executed.append(cmd)
        outcome.results.append(result)

        status = str(result.get("status") or "").lower()
        certainty = result.get("dispatch_certainty")
        delivery_unknown = bool(result.get("_delivery_unknown"))
        if (
            result.get("ok") is False
            or status in _HALT_STATUSES
            or delivery_unknown
            or certainty == DispatchCertainty.POSSIBLY_SENT
        ):
            outcome.halted = True
            outcome.halt_reason = status or "step_failed"
            outcome.remaining = commands[idx + 1 :]
            return outcome

        # Re-check Stop and target immediately after step side effects.
        if stop_check is not None and stop_check():
            outcome.halted = True
            outcome.halt_reason = "stopped"
            outcome.remaining = commands[idx + 1 :]
            return outcome

        if target_check is not None and not target_check():
            outcome.halted = True
            outcome.halt_reason = "target_mismatch"
            outcome.remaining = commands[idx + 1 :]
            return outcome

    return outcome


__all__ = [
    "ALWAYS_SAFE_BATCH_KINDS",
    "ActionBatch",
    "BatchExecutionResult",
    "DEFAULT_MAX_BATCH_SIZE",
    "NEVER_BATCH_KINDS",
    "StepSafetyVerdict",
    "classify_batch_step",
    "execute_safe_batch",
]
