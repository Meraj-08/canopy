"""Volatile advisory boundary for one owner, exact plan and target scope.

The local owner serializes snapshot reads and approval retirement with its own
state changes. Neither hook should block or dispatch. Supply a new coordinator
after plan replacement (including progress), scope/provider change or review
of a correction. Close this one first. No journal writes, settlement or resume
authority. Worker discovery and fresh target inspection can run independently.

Each graph starts its own 120 s clock. The owner must enforce original handle
expiry across progress and replacements. During Wait, expired handles can stay
in memory until the next check or close. Inspections have no time limit here:
advance the owner epoch or discard delayed checks. Call begin before dispatch:
an outstanding command pauses lookahead and retires approvals.
"""
from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from threading import RLock
import time
from uuid import UUID

from .realtime.live_contract import LiveScope
from .task_correction import Advice, Correction, Decision, Intent, Outstanding, reconcile
from .task_plan import TaskPlan
from .task_preparation import Change, Hint, Preparation, Ticket
from .task_references import ReferenceEvidence, TaskReferences, _Reference


@dataclass(frozen=True, slots=True, repr=False)
class OwnerSnapshot:
    """Read atomically from the existing owner. None means the run is gone.

    Include ALL unresolved journal rows, native stopped-write fences and
    unbound dispatches. Count settled effects without receipts as extra rows
    per reconcile(). Advance epoch on any evidence/context change, even ABA.
    """
    plan: TaskPlan
    scope: LiveScope
    epoch: int
    outstanding: tuple[Outstanding, ...]
    receipt_count: int


@dataclass(frozen=True, slots=True, eq=False, repr=False)
class Inspection:
    """One-shot identity for a new target check, never an approval."""
    scope: LiveScope
    revision: int
    epoch: int


@dataclass(frozen=True, slots=True)
class Evidence:
    inspection: Inspection
    target_matches: bool
    app_permission: bool
    provider_consent: bool


class _LifecycleReferences(TaskReferences):
    """Cancel superseded checks before remember can advance or insert."""

    def __init__(self, owner: TaskLifecycle, revision: int):
        self._owner = owner
        super().__init__(owner._scope, revision, current_plan=lambda _: owner._plan,
                         revalidate=owner._check_reference, clock=owner._clock)

    def _checked(self, cmd_id: str, ref: _Reference, scope: LiveScope) -> bool:
        generation = self._owner._generation
        # Let the graph purge on failed proof or expiry even for a late
        # callback. A valid but superseded check merely ends this operation.
        return super()._checked(cmd_id, ref, scope) and generation == self._owner._generation


class TaskLifecycle:
    def __init__(self, scope: LiveScope, plan: TaskPlan, *,
                 snapshot: Callable[[], OwnerSnapshot | None],
                 retire_approvals: Callable[[], None],
                 revalidate: Callable[[str, UUID, LiveScope, LiveScope], ReferenceEvidence | None],
                 clock: Callable[[], float] = time.monotonic):
        self._lock = RLock()
        self._scope = scope
        self._plan: TaskPlan | None = plan
        self._snapshot = snapshot
        self._retire = retire_approvals
        self._prep = Preparation()
        self._pending: Inspection | None = None
        self._paused = False
        self._generation = 0
        self._remembering = False
        self._lookups: set[int] = set()
        self._revalidate = revalidate
        self._clock = clock
        self._started = clock()
        self._refs = _LifecycleReferences(self, plan.plan_revision)
        initial = self._read()
        if initial is None:
            raise ValueError("Inactive task")
        self._epoch = initial.epoch

    def close(self) -> None:
        """Terminal for Stop, consent revocation, replacement and teardown."""
        with self._lock:
            if self._plan is not None:
                self._generation += 1
                self._plan = self._pending = None
                self._prep.invalidate(Change.STOP)
                self._refs.purge()
                self._retire()

    def _read(self) -> OwnerSnapshot | None:
        if self._plan is None:
            return None
        generation = self._generation
        try:
            state = self._snapshot()
        except Exception:
            self.close()
            raise
        if generation != self._generation:
            return None
        if (type(state) is not OwnerSnapshot or state.plan is not self._plan
                or type(state.scope) is not LiveScope or state.scope != self._scope
                or type(state.epoch) is not int or type(state.outstanding) is not tuple):
            self.close()
            return None
        return state

    def _expired(self) -> bool:
        # The underlying graph only checks its TTL on remember/resolve.
        # A suspended graph must age out even without a reference lookup.
        if not 0 <= self._clock() - self._started < 120:
            self._refs.purge()
            return True
        return False

    def _advise(self, state: OwnerSnapshot, request: Correction) -> Advice:
        return reconcile(self._scope.task_id, state.plan, request,
                         outstanding=state.outstanding, receipt_count=state.receipt_count)

    def interrupt(self, request: Correction) -> tuple[Advice, Inspection | None]:
        """Freeze before returning advice. Never install an edit proposal.

        Only plain Continue can request inspection. An edit (even ambiguous)
        retires this binding so Continue cannot silently undo the correction.
        """
        with self._lock:
            if request.intent == Intent.STOP:
                if request.task_id != self._scope.task_id:
                    return Advice(Decision.STALE), None
                # A Stop for this task wins regardless of stale revision.
                # Teardown must precede even a failing snapshot or stale advice.
                plan = self._plan
                self.close()
                if plan is None:
                    return Advice(Decision.STOP), None
                state = self._snapshot()
                if type(state) is OwnerSnapshot and state.plan is plan and state.scope == self._scope:
                    stop = Correction(self._scope.task_id, plan.plan_revision, "", intent=Intent.STOP)
                    return self._advise(state, stop), None
                return Advice(Decision.STOP, sent=plan.sent), None
            state = self._read()
            if state is None:
                return Advice(Decision.STALE), None
            advice = self._advise(state, request)
            if not advice.invalidate_approvals:
                return advice, None
            if advice.purge_references:
                self.close()
                return advice, None
            generation = self._generation
            self._pause()
            self._expired()
            if self._generation != generation + 1:
                return Advice(Decision.STALE), None
            if (advice.decision == Decision.RECHECK and self._plan is state.plan
                    and state.plan.obstacle is None):
                self._pending = Inspection(state.scope, state.plan.plan_revision, state.epoch)
            return advice, self._pending

    def _pause(self) -> None:
        self._generation += 1
        self._pending = None
        self._paused = True
        self._prep.invalidate(Change.WAIT)
        try:
            self._retire()
        except Exception:
            self._plan = None
            self._refs.purge()
            self._prep.invalidate(Change.STOP)
            raise

    def checked(self, evidence: Evidence) -> bool:
        """Consume only the current fresh owner check. Re-read fences on return."""
        with self._lock:
            pending = self._pending
            if pending is None or type(evidence) is not Evidence or evidence.inspection is not pending:
                return False
            self._pending = None
            if evidence.provider_consent is not True:
                self.close()
                return False
            if evidence.target_matches is not True or evidence.app_permission is not True:
                return False
            self._expired()
            state = self._read()
            if state is None or state.epoch != pending.epoch or not self._clear(state):
                return False
            self._epoch = state.epoch
            self._paused = False
            self._prep.resume()
            return True

    def _clear(self, state: OwnerSnapshot) -> bool:
        check = Correction(self._scope.task_id, state.plan.plan_revision, "Continue",
                           intent=Intent.CONTINUE)
        return state.plan.obstacle is None and self._advise(state, check).decision == Decision.RECHECK

    def _active(self) -> OwnerSnapshot | None:
        if self._paused:
            self._expired()
            return None
        state = self._read()
        if state is not None and (state.epoch != self._epoch or not self._clear(state)):
            self._pause()
            return None
        return state

    def begin(self, current: int) -> Ticket | None:
        with self._lock:
            if state := self._active():
                return self._prep.begin(state.plan, current, scope=self._epoch, provider=self._epoch)
            return None

    def prepare(self, ticket: Ticket) -> None:
        """Worker entry point. Discovery never holds the lifecycle lock."""
        self._prep.prepare(ticket)

    def take(self, ticket: Ticket) -> tuple[Hint, ...]:
        with self._lock:
            if state := self._active():
                return self._prep.take(ticket, state.plan, scope=self._epoch, provider=self._epoch)
            return ()

    def _check_reference(self, cmd_id: str, handle: UUID, source: LiveScope,
                         target: LiveScope) -> ReferenceEvidence | None:
        # TaskReferences calls synchronously under remember/resolve. Allow
        # registration exclusively. Only a new generation can start another
        # read while a superseded lookup waits for external evidence.
        generation = self._generation
        self._lock.release()
        try:
            proof = self._revalidate(cmd_id, handle, source, target)
        finally:
            self._lock.acquire()
        if type(proof) is ReferenceEvidence and proof.provider_consent is not True:
            self.close()
        if generation == self._generation:
            self._active()  # Re-read owner fences before the graph checks generation.
        return proof

    def remember(self, cmd_id: str, handle: UUID, *, parent: str | None = None) -> bool:
        with self._lock:
            state = self._active()
            if state is None or self._remembering or self._lookups:
                return False
            self._remembering = True
            try:
                ok = self._refs.remember(cmd_id, handle, scope=state.scope,
                                         plan_revision=state.plan.plan_revision, parent=parent)
            finally:
                self._remembering = False
            return ok and self._active() is not None and not self._expired()

    def resolve(self, cmd_id: str, *, original: bool = False) -> UUID | None:
        with self._lock:
            state = self._active()
            if state is None or self._remembering or self._generation in self._lookups:
                return None
            generation = self._generation
            self._lookups.add(generation)
            try:
                result = self._refs.resolve(cmd_id, scope=state.scope,
                                            plan_revision=state.plan.plan_revision, original=original)
            finally:
                self._lookups.remove(generation)
            if generation != self._generation:
                return None
            return result if self._active() is not None and not self._expired() else None
