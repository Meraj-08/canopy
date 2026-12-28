"""Advisory contract preparation. No retained commands, values or observed facts.

For lookahead, use one Preparation owner per task. Call begin synchronously before scheduling prepare. Invalidate
on every interruption or context change, even if later reversed. Epochs are
owner-maintained monotonic counters, never provider names or scope contents.
Hints expire on any plan replacement, including progress. They describe possible
contracts only. Always revalidate dependencies, native state and permissions.
"""

from dataclasses import dataclass
from enum import Enum, auto
from threading import Lock
from weakref import ref

from . import capability_registry as registry
from .capability_registry import Descriptor, discover
from .task_plan import RegistryStep, ResultKind, TaskPlan, _EFFECTS


class Change(Enum):
    STOP = auto()
    WAIT = auto()
    EDIT = auto()
    SCOPE = auto()
    PROVIDER = auto()


@dataclass(frozen=True, slots=True)
class Hint:
    node: int
    candidates: tuple[Descriptor, ...]


@dataclass(frozen=True, slots=True, eq=False)
class Ticket:
    """Identity distinguishes even identical requests. Safe to pass to a worker."""
    nodes: tuple[tuple[int, ResultKind], ...]


class Preparation:
    def __init__(self) -> None:
        self._lock = Lock()
        self._stopped = self._paused = False
        self._clear()

    def _clear(self) -> None:
        self._ticket: Ticket | None = None
        self._plan: ref[TaskPlan] | None = None
        self._epochs: tuple[int, int] | None = None
        self._hints: tuple[Hint, ...] | None = None

    def invalidate(self, change: Change) -> None:
        with self._lock:
            self._clear()
            if change is Change.STOP:
                self._stopped = True
            if change is Change.WAIT:
                self._paused = True

    def resume(self) -> None:
        with self._lock:
            self._paused = False

    def begin(self, plan: TaskPlan, current: int, *, scope: int, provider: int) -> Ticket | None:
        """Consider direct children whose only missing dependency is current."""
        with self._lock:
            self._clear()
            if (self._stopped or self._paused or plan.sent or plan.obstacle is not None
                    or type(current) is not int or current not in plan.ready
                    or type(scope) is not int or type(provider) is not int):
                return None
            known = {result.node for result in plan.results}
            nodes = tuple(
                (index, step.output)
                for index, step in enumerate(plan.steps, 1)
                if index not in known and set(step.needs) - known == {current}
            )
            if not nodes or any(type(output) is not ResultKind for _, output in nodes):
                return None
            self._plan = ref(plan)
            self._epochs = scope, provider
            self._ticket = Ticket(nodes)
            return self._ticket

    def prepare(self, ticket: Ticket) -> None:
        """Only registry metadata crosses the publish boundary."""
        with self._lock:
            if ticket is None or ticket is not self._ticket or self._hints is not None:
                return
        catalog = discover()
        hints = tuple(
            Hint(node, tuple(d for d in catalog if d.capability.value in _EFFECTS[output]))
            for node, output in ticket.nodes
        )
        with self._lock:
            if ticket is self._ticket and self._hints is None:
                self._hints = hints

    def take(self, ticket: Ticket, plan: TaskPlan, *, scope: int, provider: int) -> tuple[Hint, ...]:
        """Close this request even on an early read, mismatch or missed deadline."""
        with self._lock:
            if ticket is not self._ticket or self._plan is None:
                return ()
            valid = (plan is not None and self._plan() is plan
                     and type(scope) is int and type(provider) is int
                     and self._epochs == (scope, provider))
            hints = self._hints
            self._clear()
            return hints if valid and hints else ()


class VerifiedPreparation:
    """Run-local syntax and parameter contracts, separate from speculative child hints.

    Progress invalidates lookahead. Only the exact frozen steps already
    checked against receipts can save parameter work on the next projection.
    Weak references retain neither command inputs nor receipt history.
    """

    def __init__(self) -> None:
        self._revision = 0
        self._prefix = ()
        self._contracts = ()

    def validate(self, plan: TaskPlan, prefix_size: int,
                 projected: list[RegistryStep]) -> None:
        verified = (not plan.sent and plan.obstacle is None
                    and len(projected) == len(plan.results) == prefix_size + 1)
        reuse = (verified and plan.plan_revision == self._revision
                 and len(self._prefix) == prefix_size
                 and all(step() is prior and effect() is result
                         for (step, effect), prior, result in zip(self._prefix, projected, plan.results)))
        known = self._prefix if reuse else ()
        prepared = self._contracts if reuse else ()
        self._prefix = self._contracts = ()
        contracts = registry._validate_plan([step.as_step() for step in projected],
                                            context=None, prepared=prepared)
        if verified and len(projected) < len(plan.steps) and all(
            type(step) is RegistryStep and type(step.cmd_id) is str
            and type(step.depends_on) is tuple and all(type(dep) is str for dep in step.depends_on)
            and type(step.parameters) is tuple
            and all(type(pair) is tuple and type(pair[0]) is str and type(pair[1]) in (int, str)
                    for pair in step.parameters)
            for step in projected[len(prepared):]
        ):
            self._revision = plan.plan_revision
            self._prefix = known + tuple(
                (ref(projected[i]), ref(plan.results[i])) for i in range(len(known), len(projected))
            )
            self._contracts = contracts
