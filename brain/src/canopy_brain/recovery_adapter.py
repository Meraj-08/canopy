"""Offline recovery advice for a serialized task owner. Never dispatch or claim a checkpoint.

The owner supplies independent receipts, evidence and explicit approval using
one monotonic clock. Freeze writes, suspend references and retire old approvals
before requesting a review. Stop, correction or loss of consent retires the Run.
Use only disposable snapshot journals. Never recreate a Run from a checkpoint.
"""
from __future__ import annotations

from dataclasses import dataclass, field
import sqlite3
from threading import Lock
from time import monotonic_ns

from .storage.journal import ActionJournal
from .task_snapshot import Outcome, Pause, PauseOwner, Run, Snapshot


@dataclass(frozen=True, slots=True)
class Target:
    app: str
    window: str
    scope: str
    route: str

    def valid(self) -> bool:
        return all(type(value) is str and value.strip()
                   for value in (self.app, self.window, self.scope, self.route))


@dataclass(frozen=True, slots=True, eq=False)
class Request:
    pause: Pause = field(repr=False)
    issued_ns: int


@dataclass(frozen=True, slots=True, eq=False)
class Evidence:
    """Owner attestation. Observed time includes native drain and target revalidation."""
    request: Request
    snapshot: Snapshot = field(repr=False)
    target: Target = field(repr=False)
    observed_ns: int
    expires_ns: int
    permissions_current: bool | None  # False revokes the Run, None lacks proof.


@dataclass(frozen=True, slots=True)
class Approval:
    evidence: Evidence
    approved_ns: int
    granted: bool


def cold_restart(journal: ActionJournal | None) -> Outcome:
    """A reopened database alone cannot prove continuity, even when empty."""
    if not isinstance(journal, ActionJournal):
        return Outcome.UNKNOWN
    try:
        with journal._lock:
            if journal._conn.in_transaction:
                return Outcome.UNKNOWN
            if journal.unresolved():
                return Outcome.UNSETTLED
    except (sqlite3.Error, OSError, TypeError, ValueError):
        pass
    return Outcome.UNKNOWN


class RecoveryAdapter:
    """One adapter per surviving Run. RECHECK leaves resume_task in control."""

    def __init__(self, run: Run, target: Target):
        self._run = run
        self._target = target
        self._owner = PauseOwner(run)
        self._lock = Lock()
        self._current: Request | None = None
        self._stopped = False
        self._epoch = 0

    def pause(self) -> Request | None:
        return self.restart(self._run)

    def restart(self, surviving_run: Run | None) -> Request | None:
        """Restart review after interruption, only with the original volatile owner."""
        if (type(surviving_run) is not Run or surviving_run is not self._run
                or not isinstance(surviving_run.journal, ActionJournal)
                or type(self._target) is not Target or not self._target.valid()):
            self.stop()
            return None
        # Reserve the request before reading the journal. A later Wait or Stop
        # can supersede this one while the journal is busy.
        with self._lock:
            if self._stopped:
                return None
            self._current = None
            self._epoch += 1
            epoch = self._epoch
        # Inspection callbacks can restart while holding the journal RLock.
        # Use that same lock to order pause installation, then let wait()
        # reenter it for the scan with the adapter lock released.
        with surviving_run.journal._lock:
            with self._lock:
                if self._stopped or epoch != self._epoch:
                    return None
            pause = self._owner.wait()
        with self._lock:
            if self._stopped or epoch != self._epoch or pause is None:
                return None
            self._current = Request(pause, monotonic_ns())
            return self._current

    def stop(self) -> Outcome:
        result = self._owner.stop()
        with self._lock:
            self._stopped = True
            self._current = None
        return result

    def recheck(self, request: Request, evidence: Evidence | None, approval: Approval | None) -> Outcome:
        with self._lock:
            if self._stopped:
                return Outcome.STOP
            if request is None or request is not self._current:
                return Outcome.STALE
            # Even a deferred read requires a new request, proof and approval.
            self._current = None
            epoch = self._epoch

        if type(evidence) is not Evidence or evidence.request is not request:
            return self._owner.continue_once(request.pause, None)
        if evidence.permissions_current is False:
            return self.stop()

        if (type(evidence.snapshot) is Snapshot and evidence.snapshot.pause is request.pause
                and type(evidence.target) is Target and evidence.target.valid()
                and evidence.target == self._target and evidence.permissions_current is True
                and type(approval) is Approval and approval.evidence is evidence and approval.granted is True
                and all(type(t) is int for t in (evidence.observed_ns, approval.approved_ns, evidence.expires_ns))
                and request.issued_ns < evidence.observed_ns <= approval.approved_ns <= monotonic_ns()
                < evidence.expires_ns):
            result = self._owner.continue_once(request.pause, evidence.snapshot)
            with self._lock:
                if self._stopped:
                    return Outcome.STOP
                if self._epoch != epoch:
                    return Outcome.STALE
                if result is Outcome.RECHECK and monotonic_ns() >= evidence.expires_ns:
                    return Outcome.UNKNOWN
            return result
        return self._owner.continue_once(request.pause, None)
