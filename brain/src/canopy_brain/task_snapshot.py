"""Offline pause prototype. No persistence, execution, approval or resume path.

A serialized owner must freeze and drain work, retire approvals on Wait, keep
references dormant (expiry still applies), and purge on Stop or loss of trust.
Run and Pause are volatile identities, never restored from a checkpoint.
Evidence must come from the owner, not the planner. Today's receipts lack
some bindings and Swift supplies no correlated drain proof. Leave them absent.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from enum import StrEnum
import sqlite3

from .storage.journal import ActionJournal, JournalStatus
from .task_correction import Correction, Decision, Intent, reconcile
from .task_plan import Node, Result, TaskPlan


@dataclass(frozen=True, eq=False)
class Run:
    task_id: str
    session_id: str
    plan: TaskPlan = field(repr=False)
    journal: ActionJournal = field(repr=False)
    generation: int


@dataclass(frozen=True, eq=False)
class Pause:
    run: Run


@dataclass(frozen=True)
class Receipt:
    """Independent ordered owner evidence, never synthesized from plan.results."""
    run: Run
    cmd_id: str
    node: int
    revision: int
    action: str


@dataclass(frozen=True)
class Native:
    pause: Pause
    drained: bool
    writes_clear: bool


@dataclass(frozen=True)
class Snapshot:
    pause: Pause
    receipts: tuple[Receipt, ...] | None = None
    complete: bool = False  # uninterrupted owner history, including off-plan work
    pending: tuple[str, ...] | None = None
    recovery_sent: int | None = None
    press_sent: int | None = None
    native: Native | None = None


class Outcome(StrEnum):
    STOP = "stop"
    STALE = "stale"
    UNKNOWN = "unknown"
    UNSETTLED = "unsettled"
    GAP = "gap"
    RECHECK = "recheck_only"


def _name(value: object) -> bool:
    return type(value) is str and bool(value.strip())


def _prefix(run: Run, rows: tuple[Receipt, ...]) -> bool:
    plan = run.plan
    if len(rows) != len(plan.results):
        return False
    seen = set()
    nodes = set()
    for index, (row, result) in enumerate(zip(rows, plan.results), 1):
        if (type(result) is not Result or type(row) is not Receipt or row.run is not run or not _name(row.cmd_id)
                or row.cmd_id in seen or row.cmd_id != result.cmd_id
                or type(result.receipt) is not int or result.receipt != index
                or type(row.node) is not int or type(result.node) is not int
                or row.node != result.node or row.node in nodes or not 1 <= row.node <= len(plan.steps)
                or type(row.revision) is not int or type(result.plan_revision) is not int
                or row.revision != result.plan_revision or not 1 <= row.revision <= plan.plan_revision
                or not _name(row.action) or row.action != result.action):
            return False
        step = plan.steps[row.node - 1]
        if type(step) is not Node or result.kind != step.output or not nodes.issuperset(step.needs):
            return False
        seen.add(row.cmd_id)
        nodes.add(row.node)
    return True


def _journal_gap(run: Run, rows: tuple[Receipt, ...]) -> Outcome | None:
    # Conservative prototype for a dedicated synthetic journal. No recent()
    # limit, timestamp ordering, goal-text join or inference from pending alone.
    journal = run.journal
    try:
        with journal._lock:
            if type(run.generation) is not int or journal.generation != run.generation:
                return Outcome.UNKNOWN
            records = journal._records("1", ())
            if journal.generation != run.generation:
                return Outcome.UNKNOWN
            expected = set()
            for row in rows:
                action, session, _, kind, _ = journal._identity(
                    row.cmd_id, run.session_id, "", row.action, "")
                if kind == "unknown":
                    return Outcome.UNKNOWN
                expected.add((action, session, kind))
    except (sqlite3.Error, OSError, ValueError, TypeError):
        return Outcome.UNKNOWN
    for record in records:
        if record.status in (JournalStatus.NOT_SENT, JournalStatus.BLOCKED):
            continue
        if record.status != JournalStatus.VERIFIED:
            return Outcome.UNSETTLED
        key = record.action_id, record.session_id, record.command_kind
        if key not in expected:
            return Outcome.GAP
        expected.remove(key)
    # Even unjournaled reads are unsupported until independently proven.
    return Outcome.GAP if expected else None


def _inspect(snapshot: Snapshot) -> Outcome:
    run = snapshot.pause.run
    plan = run.plan
    native = snapshot.native
    counts = snapshot.recovery_sent, snapshot.press_sent
    if (type(plan) is not TaskPlan or type(plan.results) is not tuple
            or type(plan.steps) is not tuple or not plan.steps
            or not isinstance(run.journal, ActionJournal)
            or snapshot.complete is not True or type(snapshot.receipts) is not tuple
            or type(snapshot.pending) is not tuple or type(plan.sent) is not tuple
            or any(type(n) is not int or n < 0 for n in counts)
            or type(native) is not Native or native.pause is not snapshot.pause
            or native.drained is not True or native.writes_clear is not True
            or not _name(run.task_id) or not _name(run.session_id)
            or type(plan.plan_revision) is not int or plan.plan_revision < 1):
        return Outcome.UNKNOWN
    if snapshot.pending or plan.sent or any(counts):
        return Outcome.UNSETTLED
    rows = snapshot.receipts
    if not _prefix(run, rows):
        return Outcome.GAP
    gap = _journal_gap(run, rows)
    if gap:
        return gap
    request = Correction(run.task_id, plan.plan_revision, "Continue", intent=Intent.CONTINUE)
    advice = reconcile(run.task_id, plan, request, outstanding=(), receipt_count=len(rows))
    return Outcome.RECHECK if advice.decision is Decision.RECHECK else Outcome.UNKNOWN


class PauseOwner:
    """Single serialized owner per run. Recheck conveys no execution rights."""

    def __init__(self, run: Run):
        self._run = run
        self._pause: Pause | None = None
        self._stopped = False

    def wait(self) -> Pause | None:
        if not self._stopped:
            self._pause = Pause(self._run)
        return self._pause

    def stop(self) -> Outcome:
        self._stopped = True
        self._pause = None
        return Outcome.STOP

    def continue_once(self, pause: Pause, snapshot: Snapshot | None) -> Outcome:
        if self._stopped:
            return Outcome.STOP
        if self._pause is None or pause is not self._pause:
            return Outcome.STALE
        self._pause = None  # consume even a failed attempt, before reading evidence
        if type(snapshot) is not Snapshot or snapshot.pause is not pause:
            return Outcome.UNKNOWN
        if type(self._run) is not Run:
            return Outcome.UNKNOWN
        return _inspect(snapshot)
