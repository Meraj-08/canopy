"""One-step advisory lookahead. No commands, parameter values or observed facts.

One owner per task. Call begin synchronously before scheduling prepare. Invalidate
on every interruption or context change, even if later reversed. Epochs are
owner-maintained monotonic counters, never provider names or scope contents.
Hints expire on any plan replacement, including progress. They describe possible
contracts only. Always revalidate dependencies, native state and permissions.
"""

from dataclasses import dataclass
from enum import Enum, auto
from threading import Lock
from weakref import ref

from .capability_registry import Descriptor, discover
from .task_plan import ResultKind, TaskPlan, _EFFECTS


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
