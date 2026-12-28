"""Task-local, advisory decomposition. Concrete command projections stay local."""

from __future__ import annotations

from dataclasses import dataclass, field, replace
from enum import StrEnum
import json
import re
from typing import TYPE_CHECKING

from . import capability_registry as registry
from .commands import Command
from .goal_check import has_independent_readback_evidence


if TYPE_CHECKING:
    from .task_preparation import VerifiedPreparation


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
    SCROLL = "scroll"


# A result points into the existing receipt list. Its type describes the
# observed effect, never a claim that the model understood the whole request.
_EFFECTS = {
    ResultKind.APP: {"open"},
    ResultKind.CONTROL: {"ax_press", "click", "select", "focus", "menu"},
    ResultKind.TEXT: {"type", "ax_set"},
    ResultKind.DOCUMENT: {"new_document"},
    ResultKind.OBSERVATION: {"verify", "inspect", "ax_read"},
    ResultKind.SCROLL: {"scroll"},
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
    cmd_id: str | None = None
    plan_revision: int = 1
    action: str | None = None


@dataclass(frozen=True)
class RegistryStep:
    """Ephemeral concrete inputs. Never include parameters in a prompt or checkpoint."""
    node: int
    plan_revision: int
    cmd_id: str
    capability: str
    parameters: tuple[tuple[str, str | int], ...] = field(repr=False)
    depends_on: tuple[str, ...]
    receipt: int | None

    def as_step(self) -> dict:
        # The registry accepts exactly these fields. Provenance stays local.
        return dict(cmd_id=self.cmd_id, capability=self.capability,
                    parameters=dict(self.parameters), depends_on=list(self.depends_on))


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

    def project(self, bindings: list[tuple[int, str, Command]], *,
                prefix: tuple[RegistryStep, ...] = (),
                preparation: VerifiedPreparation | None = None) -> tuple[RegistryStep, ...] | None:
        """Project concrete (node, cmd_id, command) bindings in proposed order.

        No inference from goal excerpts. A missing prerequisite, unsupported
        command or stale fact invalidates the whole projection, never the
        ordinary command path. A projection cannot advance the task.
        """
        size = len(prefix) + len(bindings)
        if (self.sent or not max(1, len(self.results)) <= size <= len(self.steps)
                or len(prefix) > len(self.results)):
            return None
        ids = {}
        # Only carry a continuous prefix already tied to this run's receipts.
        # Never carry predictions forward as observed state.
        for position, prior in enumerate(prefix):
            effect = self.results[position]
            if (prior.node != effect.node or prior.cmd_id != effect.cmd_id
                    or prior.capability != effect.action or prior.plan_revision != effect.plan_revision
                    or prior.receipt != effect.receipt or effect.receipt != position + 1):
                return None
            needs = self.steps[effect.node - 1].needs
            if prior.depends_on != tuple(ids.get(dep) for dep in needs):
                return None
            ids[prior.node] = prior.cmd_id
        projected = list(prefix)
        for position, (index, cmd_id, command) in enumerate(bindings, len(prefix)):
            if (type(index) is not int or not 1 <= index <= len(self.steps) or index in ids
                    or not isinstance(command, Command) or command.options or command.draw_id is not None):
                return None
            node = self.steps[index - 1]
            action = command.kind.value
            if action not in _EFFECTS[node.output] or any(dep not in ids for dep in node.needs):
                return None
            params = command.args.copy()
            if "element_ref" in params:
                return None
            if command.element_ref is not None:
                params["element_ref"] = command.element_ref
            # The live planner adds this edit-lease check after parsing.
            # Never mutate the command or use this tag as a predicted fact.
            if action in {"type", "ax_set"} and params.get("expect") == "new_document":
                del params["expect"]
            effect = self.results[position] if position < len(self.results) else None
            if effect and (effect.node != index or effect.cmd_id != cmd_id or effect.action != action
                           or effect.receipt != position + 1):
                return None
            ids[index] = cmd_id
            projected.append(RegistryStep(
                index, effect.plan_revision if effect else self.plan_revision, cmd_id, action,
                tuple(params.items()), tuple(ids[d] for d in node.needs), effect.receipt if effect else None,
            ))
        try:
            if preparation is None:
                registry.validate_plan([step.as_step() for step in projected])
            else:
                preparation.validate(self, len(prefix), projected)
        except registry.InvalidPlan:
            return None
        return tuple(projected)

    def mark_sent(self, node: int) -> TaskPlan:
        if type(node) is not int or node not in self.ready:
            raise ValueError("Expected a ready node")
        return replace(self.after_progress(), sent=(*self.sent, node))

    def after_progress(self) -> TaskPlan:
        """A later accepted action supersedes an earlier pre-dispatch refusal."""
        return replace(self, obstacle=None) if self.obstacle == Obstacle.REJECTED else self

    def observe(self, node: int, receipts: list[dict], verified_clause: str | None = None,
                *, cmd_id: str | None = None) -> TaskPlan:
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
        effect = Result(node, kind, len(receipts), cmd_id, self.plan_revision, row["action"])
        return replace(self, results=(*self.results, effect), obstacle=None)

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
