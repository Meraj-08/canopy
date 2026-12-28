"""Volatile advisory lineage for one task and plan revision.

Only the local owner may supply verified Result IDs and Swift-issued handles.
Never place this map in a plan, checkpoint, prompt or receipt. Purge on stop,
correction, consent revocation or task end. No handle conveys input authority.
"""

from __future__ import annotations

import time
from collections.abc import Callable
from dataclasses import dataclass
from uuid import UUID

from .capability_registry import _identifier
from .realtime.context_memory import _binding
from .realtime.live_contract import LiveScope
from .task_plan import Result, TaskPlan


@dataclass(frozen=True, slots=True, repr=False)
class ReferenceEvidence:
    """Synthetic Swift response for this use, after checking both scopes.

    Matches must bind the command to its issued handle, never screen
    order, proximity or a list of all visible objects.
    """

    matches: tuple[UUID, ...]
    app_permission: bool
    provider_consent: bool


@dataclass(frozen=True, slots=True, repr=False)
class _Reference:
    handle: UUID
    source: LiveScope
    parent: str | None
    result: Result


class TaskReferences:
    """One synchronous owner per run. Never reuse across resume or correction.

    current_plan must look up the active run locally and return None on Stop
    or task end. The owner also calls purge on teardown. Only frozen Result
    instances are retained here, never the plan, goal or readback content.
    """

    def __init__(self, scope: LiveScope, plan_revision: int, *,
                 current_plan: Callable[[str], TaskPlan | None],
                 revalidate: Callable[[str, UUID, LiveScope, LiveScope], ReferenceEvidence | None],
                 clock: Callable[[], float] = time.monotonic):
        if (type(scope) is not LiveScope or _binding(scope) is None
                or type(plan_revision) is not int or plan_revision < 1):
            raise ValueError("Expected a complete task scope and positive revision")
        self._current_plan = current_plan
        self._scope = scope
        self._revision = plan_revision
        self._revalidate = revalidate
        self._clock = clock
        self._started = clock()
        self._closed = False
        self._refs: dict[str, _Reference] = {}

    def purge(self) -> None:
        self._closed = True
        self._refs.clear()

    @staticmethod
    def _result(plan: TaskPlan, cmd_id: str) -> Result | None:
        matches = [r for r in plan.results if r.cmd_id == cmd_id]
        if len(matches) != 1:
            return None
        result = matches[0]
        if type(result.plan_revision) is not int or result.plan_revision != plan.plan_revision:
            return None
        return result

    def _expired(self) -> bool:
        return not 0 <= self._clock() - self._started < 120

    def _current(self, scope: LiveScope, revision: int) -> TaskPlan | None:
        # A different app/window can be a valid destination. Swift must check
        # it afresh. Never carry a graph across a task or sharing boundary.
        # A delayed result from a superseded plan cannot retire its successor.
        if type(revision) is not int or revision < self._revision:
            return None
        if (self._closed or type(scope) is not LiveScope or _binding(scope) is None
                or revision != self._revision
                or scope.task_id != self._scope.task_id or scope.provider != self._scope.provider
                or scope.scope_id != self._scope.scope_id
                or self._expired()):
            self.purge()
            return None
        try:
            plan = self._current_plan(scope.task_id)
        except Exception:
            self.purge()
            raise
        # observe() and revise() preserve existing frozen Result objects.
        # A reconstructed run with identical scalar IDs cannot inherit handles.
        if (self._closed or self._expired() or type(plan) is not TaskPlan or type(plan.plan_revision) is not int
                or plan.plan_revision != revision
                or any(self._result(plan, key) is not ref.result for key, ref in self._refs.items())):
            self.purge()
            return None
        return plan

    def _checked(self, cmd_id: str, ref: _Reference, scope: LiveScope) -> bool:
        try:
            evidence = self._revalidate(cmd_id, ref.handle, ref.source, scope)
        except Exception:
            self.purge()
            raise
        if (type(evidence) is not ReferenceEvidence or evidence.app_permission is not True
                or evidence.provider_consent is not True or type(evidence.matches) is not tuple
                or len(evidence.matches) != 1 or type(evidence.matches[0]) is not UUID
                or evidence.matches[0] != ref.handle):
            self.purge()
            return False
        plan = self._current(scope, self._revision)
        return plan is not None and self._result(plan, cmd_id) is ref.result

    def _available(self, cmd_id: str, handle: UUID) -> bool:
        return cmd_id not in self._refs and all(ref.handle != handle for ref in self._refs.values())

    def remember(self, cmd_id: str, handle: UUID, *, scope: LiveScope,
                 plan_revision: int, parent: str | None = None) -> bool:
        """Attach a verified result only. Never infer creation from dispatch."""
        plan = self._current(scope, plan_revision)
        if plan is None:
            return False
        if (type(cmd_id) is not str or not _identifier(cmd_id)
                or type(handle) is not UUID or not handle.int or not self._available(cmd_id, handle)):
            return False
        result = self._result(plan, cmd_id)
        if result is None:
            return False
        if parent is not None:
            if type(parent) is not str or parent not in self._refs:
                return False
            ancestor = self._refs[parent]
            if ancestor.result.receipt >= result.receipt or not self._checked(parent, ancestor, scope):
                return False
        ref = _Reference(handle, scope, parent, result)
        if not self._checked(cmd_id, ref, scope) or not self._available(cmd_id, handle):
            return False
        self._refs[cmd_id] = ref
        return True

    def resolve(self, cmd_id: str, *, scope: LiveScope, plan_revision: int,
                original: bool = False) -> UUID | None:
        """Return only the requested handle, never substitute the latest copy."""
        if self._current(scope, plan_revision) is None:
            return None
        if type(cmd_id) is not str or type(original) is not bool:
            return None
        ref = self._refs.get(cmd_id)
        if ref is None:
            return None
        # Parents always predate children and cannot be overwritten.
        while original and ref.parent is not None:
            cmd_id = ref.parent
            ref = self._refs[cmd_id]
        return ref.handle if self._checked(cmd_id, ref, scope) else None
