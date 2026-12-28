"""Task-local, advisory decomposition. No commands, screen values or approval state."""

from __future__ import annotations

from dataclasses import dataclass, replace
from enum import StrEnum
import json

from .goal_check import has_independent_readback_evidence


class ConstraintKind(StrEnum):
    DATE = "date"
    QUANTITY = "quantity"
    PREFERENCE = "preference"
    RESTRICTION = "restriction"
    SOURCE = "source"
    DESTINATION = "destination"
    CONDITION = "condition"


class ResultKind(StrEnum):
    APP = "app"
    CONTROL = "control"
    TEXT = "text"
    DOCUMENT = "document"
    OBSERVATION = "observation"
    WINDOW = "window"


# A result points into the existing receipt journal. Its type describes the
# observed effect, never a claim that the model understood the whole request.
_EFFECTS = {
    ResultKind.APP: {"open"},
    ResultKind.CONTROL: {"ax_press", "click", "select", "focus", "menu"},
    ResultKind.TEXT: {"type", "ax_set"},
    ResultKind.DOCUMENT: {"new_document"},
    ResultKind.OBSERVATION: {"verify", "inspect", "ax_read"},
    ResultKind.WINDOW: {"move_window", "maximize", "minimize"},
}


class Obstacle(StrEnum):
    LOGIN = "login"
    REJECTED = "not_sent"
    REVIEW = "missing_proof"


@dataclass(frozen=True)
class Node:
    output: ResultKind
    objective: str
    needs: tuple[int, ...]


@dataclass(frozen=True)
class Result:
    node: int
    kind: ResultKind
    receipt: int


def _excerpt(goal: str, value: object) -> str:
    if (not isinstance(value, str) or not value.strip() or len(value) > 160
            or value not in goal):
        raise ValueError("Expected an exact goal excerpt")
    return value


@dataclass(frozen=True)
class TaskPlan:
    goal: str
    constraints: tuple[tuple[ConstraintKind, str], ...]
    steps: tuple[Node, ...]
    results: tuple[Result, ...] = ()
    obstacle: Obstacle | None = None
    revision: int = 1

    @classmethod
    def parse(cls, goal: str, payload: str) -> TaskPlan:
        """Decode [constraints, steps]. Earlier-only edges guarantee a DAG."""
        if len(payload) > 4096 or len(payload.splitlines()) != 1:
            raise ValueError("Invalid plan size")
        try:
            data = json.loads(payload)
        except RecursionError as exc:
            raise ValueError("Invalid plan nesting") from exc
        if not isinstance(data, list) or len(data) != 2:
            raise ValueError("Expected constraints and steps")
        constraints, steps = data
        if (not isinstance(constraints, list) or len(constraints) > 24
                or not isinstance(steps, list) or not 1 <= len(steps) <= 16):
            raise ValueError("Invalid plan dimensions")
        bounds = []
        for pair in constraints:
            if not isinstance(pair, list) or len(pair) != 2:
                raise ValueError("Invalid constraint")
            bounds.append((ConstraintKind(pair[0]), _excerpt(goal, pair[1])))
        if len(set(bounds)) != len(bounds):
            raise ValueError("Duplicate constraint")
        nodes = []
        for index, step in enumerate(steps, 1):
            if not isinstance(step, list) or len(step) != 3:
                raise ValueError("Invalid step")
            kind, objective, needs = step
            if (not isinstance(needs, list)
                    or any(type(n) is not int or not 1 <= n < index for n in needs)
                    or len(set(needs)) != len(needs)):
                raise ValueError("Invalid dependencies")
            nodes.append(Node(ResultKind(kind), _excerpt(goal, objective), tuple(needs)))
        return cls(goal, tuple(bounds), tuple(nodes))

    @property
    def ready(self) -> tuple[int, ...]:
        done = {r.node for r in self.results}
        return tuple(i for i, node in enumerate(self.steps, 1)
                     if i not in done and done.issuperset(node.needs))

    def revise(self, payload: str) -> TaskPlan:
        candidate = self.parse(self.goal, payload)
        if not set(self.constraints).issubset(candidate.constraints):
            raise ValueError("Lost constraint")
        for r in self.results:
            if r.node > len(candidate.steps) or candidate.steps[r.node - 1] != self.steps[r.node - 1]:
                raise ValueError("Changed verified work")
        return replace(candidate, results=self.results, revision=self.revision + 1)

    def observe(self, node: int, receipts: list[dict]) -> TaskPlan:
        """Called only for a newly verified action, never dispatched-only input."""
        if (type(node) is not int or node not in self.ready or not receipts
                or (self.results and self.results[-1].receipt >= len(receipts))):
            raise ValueError("Expected a ready node and fresh receipt")
        row = receipts[-1]
        kind = self.steps[node - 1].output
        if (row["action"] not in _EFFECTS[kind]
                or not has_independent_readback_evidence(row.get("evidence"), row.get("evidence_source"))):
            return self
        return replace(self, results=(*self.results, Result(node, kind, len(receipts))), obstacle=None)

    def context(self, obstacle: Obstacle | None = None) -> dict:
        """Bounded projection for either recipient. No receipt text or old refs."""
        return dict(revision=self.revision, constraints=self.constraints,
                    steps=[[n.output, n.objective, n.needs] for n in self.steps],
                    ready=self.ready, effects=[[r.node, r.kind, r.receipt] for r in self.results],
                    replan=obstacle or self.obstacle)


def proposal(line: str, goal: str, previous: TaskPlan | None) -> tuple[TaskPlan, int, str]:
    """Separate advisory metadata from one ordinary command on the same line."""
    header, separator, command = line.partition(" :: ")
    if not separator or not command.strip() or len(line.splitlines()) != 1:
        raise ValueError("Expected a single command")
    mode, _, body = header.partition(" ")
    number, _, payload = body.partition(" ")
    if mode == "plan":
        plan = previous.revise(payload) if previous else TaskPlan.parse(goal, payload)
    elif mode == "node" and previous and not payload:
        plan = previous
    else:
        raise ValueError("Missing plan")
    if plan.goal != goal or number not in {str(n) for n in plan.ready}:
        raise ValueError("Node unavailable")
    node = int(number)
    if command.split(maxsplit=1)[0] not in _EFFECTS[plan.steps[node - 1].output]:
        raise ValueError("Wrong effect type")
    return plan, node, command
