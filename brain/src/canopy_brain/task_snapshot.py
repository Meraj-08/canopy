"""Offline pause prototype. No persistence, execution, approval or resume path.

A serialized owner must freeze and drain work, retire approvals on Wait, keep
references dormant (expiry still applies), and purge on Stop or loss of trust.
Run and Pause are volatile identities, never restored from a checkpoint.
Evidence must come from the owner, not the planner. Today's receipts lack
some bindings and Swift supplies no correlated drain proof. Leave them absent.
Retire the run on replan or correction. Never rebuild receipts from plan results.
Only the independent receipt sequence establishes order. Journal timestamps
cannot prove order, but a clock reversal requires inspection. Never clone a
live run with dataclasses.replace: that creates a new run without the old
Stop or effect fences. Only use a dedicated synthetic journal connection.
The owner still has to attest completeness independently.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from enum import StrEnum
import os
import sqlite3
import weakref
from threading import RLock

from .storage.journal import ActionJournal, JournalStatus
from .task_correction import Correction, Decision, Intent, reconcile
from .task_plan import Node, Result, TaskPlan


_TRIGGER = ("pause_count_delete AFTER DELETE ON main.action_journal "
            "BEGIN SELECT pause_observe_delete(1); END")


def _install_monitor(journal: ActionJournal) -> None:
    """Synthetic connections only. Keep the callback installed until close.

    Never name the disposable table in trigger SQL. SQLite compiles that SQL
    even for unrelated writes. A nested update participates in the deleting
    transaction, including savepoint rollback. Failure retires the monitor.
    """
    db = journal._conn
    owner = weakref.ref(journal)
    identity = os.urandom(16)

    def observe(deleted):
        nonlocal identity
        if deleted and identity is not None:
            try:
                current = owner()
                if current is None or current._conn.execute(
                    "UPDATE temp.pause_deletions SET n = n + 1"
                ).rowcount != 1:
                    identity = None
            except sqlite3.Error:
                # A missing counter must never reject the underlying write.
                identity = None
        return identity

    # An active reader can reject registration. Never reset the counter
    # while the old callback identity could still validate a prior run.
    db.create_function("pause_observe_delete", 1, observe)
    db.execute("CREATE TEMP TABLE IF NOT EXISTS pause_deletions AS SELECT 0 AS n")
    db.execute("CREATE TEMP TRIGGER IF NOT EXISTS " + _TRIGGER)


def _deletion_fence(journal: ActionJournal, *, install: bool = False) -> tuple[bytes, int]:
    """Read under the journal lock. Other connections are covered by data_version."""
    db = journal._conn
    if install and db.in_transaction:
        raise ValueError("Uncommitted journal baseline")
    objects = set(db.execute("""
        SELECT type, name FROM temp.sqlite_schema
        WHERE name IN ('pause_count_delete', 'pause_deletions')
    """))
    if objects != {("trigger", "pause_count_delete"), ("table", "pause_deletions")}:
        if not install:
            raise ValueError("Missing deletion monitor")
        _install_monitor(journal)
    # A replacement trigger with the same name may no longer report deletes.
    (definition,), = db.execute("""
        SELECT sql FROM temp.sqlite_schema WHERE type='trigger' AND name='pause_count_delete'
    """)
    if definition != "CREATE TRIGGER " + _TRIGGER:
        raise ValueError("Unexpected deletion trigger")
    (identity, count), = db.execute("SELECT pause_observe_delete(0), n FROM temp.pause_deletions")
    if type(identity) is not bytes or len(identity) != 16 or type(count) is not int or count < 0:
        raise ValueError("Invalid deletion monitor")
    return identity, count


@dataclass
class _RunState:
    lock: RLock = field(default_factory=RLock)
    stopped: bool = False
    pause: Pause | None = None
    consumed: bool = False
    observed: set[str] = field(default_factory=set)
    incomplete: bool = False
    deletion_fence: tuple[bytes, int] | None = None
    data_version: int = 0


@dataclass(frozen=True, eq=False)
class Run:
    task_id: str
    session_id: str
    plan: TaskPlan = field(repr=False)
    journal: ActionJournal = field(repr=False)
    generation: int
    _state: _RunState = field(default_factory=_RunState, init=False, repr=False)

    def __post_init__(self):
        self._remember_unresolved(initial=True)

    def _remember_unresolved(self, *, initial=False):
        # Only opaque IDs, scoped to this run. A missing row proves neither
        # zero dispatch nor verification. Never reset this fence on Wait.
        try:
            if not isinstance(self.journal, ActionJournal):
                self._state.incomplete = True
                return
            with self.journal._lock:
                if initial:
                    db = self.journal._conn
                    self._state.data_version = db.execute("PRAGMA data_version").fetchone()[0]
                    self._state.deletion_fence = _deletion_fence(self.journal, install=True)
                elif self.journal._conn.in_transaction:
                    # Wait must not retain provisional IDs. Continue checks
                    # committed rows and the deletion fence independently.
                    return
                records = self.journal.unresolved()
        except (sqlite3.Error, OSError, ValueError, TypeError):
            with self._state.lock:
                self._state.incomplete = True
            return
        with self._state.lock:
            self._state.observed.update(r.action_id for r in records)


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
    target_app: str | None = field(default=None, repr=False)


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


class _OpenTransaction(Exception):
    """The journal cannot admit an inspection until the transaction ends."""


def _journal_gap(run: Run, rows: tuple[Receipt, ...]) -> Outcome | None:
    # Conservative prototype for a dedicated synthetic journal. No recent()
    # limit, timestamp ordering, goal-text join or inference from pending alone.
    journal = run.journal
    try:
        with journal._lock:
            if journal._conn.in_transaction:
                raise _OpenTransaction
            if type(run.generation) is not int or journal.generation != run.generation:
                return Outcome.UNKNOWN
            records = journal._records("1", ())
            state = run._state
            fence = _deletion_fence(journal)
            version = journal._conn.execute("PRAGMA data_version").fetchone()[0]
            if version != state.data_version or journal.generation != run.generation:
                return Outcome.UNKNOWN
            if state.deletion_fence is None or fence[0] != state.deletion_fence[0]:
                return Outcome.UNKNOWN
            if fence[1] != state.deletion_fence[1]:
                return Outcome.GAP
            expected = {}
            for row in rows:
                if not _name(row.target_app):
                    return Outcome.UNKNOWN
                action, session, _, kind, app = journal._identity(
                    row.cmd_id, run.session_id, "", row.action, row.target_app)
                if kind == "unknown":
                    return Outcome.UNKNOWN
                expected[action, session, kind, app] = None
    except (sqlite3.Error, OSError, ValueError, TypeError):
        return Outcome.UNKNOWN
    with run._state.lock:
        if run._state.incomplete:
            return Outcome.UNKNOWN
        if not run._state.observed.issubset({r.action_id for r in records}):
            return Outcome.GAP
        run._state.observed.update(r.action_id for r in records
                                   if r.status not in (JournalStatus.NOT_SENT, JournalStatus.BLOCKED,
                                                       JournalStatus.VERIFIED))
    for record in records:
        if record.status in (JournalStatus.NOT_SENT, JournalStatus.BLOCKED):
            continue
        if record.status != JournalStatus.VERIFIED:
            return Outcome.UNSETTLED
        key = record.action_id, record.session_id, record.command_kind, record.target_app
        if key not in expected:
            return Outcome.GAP
        expected[key] = record.created_at
    # Dict insertion order comes from the owner receipts, never SQLite.
    times = list(expected.values())
    if any(type(t) not in (float, int) or not 0 < t < float("inf") for t in times):
        return Outcome.GAP
    if any(a > b for a, b in zip(times, times[1:])):
        return Outcome.GAP

    return None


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
    if snapshot.pending or plan.sent or plan.obstacle is not None or any(counts):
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
        self._state = run._state if type(run) is Run else _RunState(incomplete=True)

    def wait(self) -> Pause | None:
        state = self._state
        with state.lock:
            if state.stopped:
                return None
            pause = state.pause = Pause(self._run)
            state.consumed = False
        if type(self._run) is Run:
            self._run._remember_unresolved()
        with state.lock:
            return pause if state.pause is pause else None

    def stop(self) -> Outcome:
        with self._state.lock:
            self._state.stopped = True
            self._state.pause = None
        return Outcome.STOP

    def continue_once(self, pause: Pause, snapshot: Snapshot | None) -> Outcome:
        state = self._state
        with state.lock:
            if state.stopped:
                return Outcome.STOP
            if pause is None or pause is not state.pause or state.consumed:
                return Outcome.STALE
            state.consumed = True
        # Never hold the run lock across journal reads. Stop and Wait must
        # be able to supersede an inspection, even if the next pause is used.
        result = Outcome.UNKNOWN
        deferred = False
        if type(self._run) is Run and type(snapshot) is Snapshot and snapshot.pause is pause:
            try:
                result = _inspect(snapshot)
            except _OpenTransaction:
                deferred = True
        with state.lock:
            if state.stopped:
                return Outcome.STOP
            if state.pause is not pause:
                return Outcome.STALE
            if deferred:
                # No journal evidence was read. Require another explicit Continue.
                state.consumed = False
            return result
