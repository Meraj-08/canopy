"""Task-local, advisory decomposition. No commands, screen values or approval state."""

from __future__ import annotations

from dataclasses import dataclass, replace
from enum import StrEnum
import json
import re

from .goal_check import has_independent_readback_evidence


# Reserve room for the command in the 512-token reply, including for
# non-ASCII excerpts. Character counts alone understate their cost.
MAX_PLAN_BYTES = 320
MAX_STEPS = 6
MAX_CONSTRAINTS = 6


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


# A result points into the existing receipt list. Its type describes the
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
    plan_revision: int = 1
    sent: tuple[int, ...] = ()

    @classmethod
    def parse(cls, goal: str, payload: str) -> TaskPlan:
        """Decode [constraints, steps]. Earlier-only edges guarantee a DAG."""
        if len(payload.encode("utf-8")) > MAX_PLAN_BYTES or len(payload.splitlines()) != 1:
            raise ValueError("Invalid plan size")
        try:
            data = json.loads(payload)
        except RecursionError as exc:
            raise ValueError("Invalid plan nesting") from exc
        if not isinstance(data, list) or len(data) != 2:
            raise ValueError("Expected constraints and steps")
        constraints, steps = data
        if (not isinstance(constraints, list) or len(constraints) > MAX_CONSTRAINTS
                or not isinstance(steps, list) or not 1 <= len(steps) <= MAX_STEPS):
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
        """Prompt hints only. Never authorizes, blocks or completes a command."""
        seen = {r.node for r in self.results}
        return tuple(i for i, node in enumerate(self.steps, 1)
                     if i not in seen and i not in self.sent and seen.issuperset(node.needs))

    def revise(self, payload: str) -> TaskPlan:
        """Replan the same request. Corrections use resume_task with a fresh plan."""
        candidate = self.parse(self.goal, payload)
        if not set(self.constraints).issubset(candidate.constraints):
            raise ValueError("Lost constraint")
        for index in (*self.sent, *(r.node for r in self.results)):
            if index > len(candidate.steps) or candidate.steps[index - 1] != self.steps[index - 1]:
                raise ValueError("Changed prior work")
        return replace(candidate, results=self.results, sent=self.sent, plan_revision=self.plan_revision + 1)

    def mark_sent(self, node: int) -> TaskPlan:
        if type(node) is not int or node not in self.ready:
            raise ValueError("Expected a ready node")
        return replace(self.after_progress(), sent=(*self.sent, node))

    def after_progress(self) -> TaskPlan:
        """A later accepted action supersedes an earlier pre-dispatch refusal."""
        return replace(self, obstacle=None) if self.obstacle == Obstacle.REJECTED else self

    def observe(self, node: int, receipts: list[dict], verified_clause: str | None = None) -> TaskPlan:
        """Called only for a newly verified action, never dispatched-only input."""
        if (type(node) is not int or node not in self.ready or not receipts
                or (self.results and self.results[-1].receipt >= len(receipts))):
            raise ValueError("Expected a ready node and fresh receipt")
        row = receipts[-1]
        step = self.steps[node - 1]
        kind = step.output
        # An arbitrary press, focus or edit is insufficient. Only a locally
        # verified clause or exact target readback may inform dependent hints.
        matched = (step.objective == verified_clause
                   or (kind == ResultKind.CONTROL and row.get("evidence") == "AX tab selected"
                       and step.objective == row.get("control_in_goal"))
                   or (kind == ResultKind.APP and step.objective == row.get("activated")))
        if (row["action"] not in _EFFECTS[kind]
                or not has_independent_readback_evidence(row.get("evidence"), row.get("evidence_source"))):
            return self
        if not matched:
            # The input ran. Do not suggest it again or infer its objective succeeded.
            return self.mark_sent(node)
        return replace(self, results=(*self.results, Result(node, kind, len(receipts))), obstacle=None)

    def context(self, obstacle: Obstacle | None = None) -> dict:
        """Bounded projection for either recipient. No receipt text or old refs."""
        return dict(plan_revision=self.plan_revision, constraints=self.constraints, sent=self.sent,
                    steps=[[n.output, n.objective, n.needs] for n in self.steps],
                    ready=self.ready, effects=[[r.node, r.kind, r.receipt] for r in self.results],
                    replan=obstacle or self.obstacle)


def split_prefix(line: str) -> tuple[str, str | None, str]:
    """Find the command boundary without interpreting separators in JSON or text."""
    match = re.match(r"(plan|node) ([^ ]+)", line)
    if not match or len(line.splitlines()) != 1:
        raise ValueError("Expected a single prefixed command")
    end = match.end()
    payload = None
    if match[1] == "plan":
        if line[end:end + 1] != " ":
            raise ValueError("Missing plan")
        start = end + 1
        try:
            _, end = json.JSONDecoder().raw_decode(line, start)
        except RecursionError as exc:
            raise ValueError("Invalid plan nesting") from exc
        payload = line[start:end]
    if not line.startswith(" :: ", end) or not line[end + 4:].strip():
        raise ValueError("Missing command delimiter")
    return match[2], payload, line[end + 4:]


def proposal(number: str, payload: str | None, goal: str, previous: TaskPlan | None,
             action: str) -> tuple[TaskPlan | None, int | None]:
    """Ignore invalid advice without suppressing a separately parsed command."""
    plan = previous
    if payload is not None:
        try:
            plan = previous.revise(payload) if previous else TaskPlan.parse(goal, payload)
        except ValueError:
            return previous, None
    if plan and plan.goal == goal and number in {str(n) for n in plan.ready}:
        node = int(number)
        if action in _EFFECTS[plan.steps[node - 1].output]:
            return plan, node
    return previous, None
