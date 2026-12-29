"""Task-local, advisory decomposition. Concrete command projections stay local."""

from __future__ import annotations

from dataclasses import dataclass, field, replace
from enum import StrEnum
import json
import re
from typing import TYPE_CHECKING

from . import capability_registry as registry
from .commands import Command
from .goal_check import (APP_NAMES, _POSITION, _QUOTED, _extract_display_id,
                         _normalize_position, has_independent_readback_evidence)


if TYPE_CHECKING:
    from .task_preparation import VerifiedPreparation


# Reserve room for the command in the 512-token reply, including for
# non-ASCII excerpts. Character counts alone understate their cost.
MAX_PLAN_BYTES = 320
MAX_STEPS = 12
MAX_TOTAL_STEPS = 18
MAX_CONSTRAINTS = 6
MAX_TOTAL_CONSTRAINTS = 12
MAX_REVISIONS = 8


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
    EVERYDAY = "everyday"
    TRANSFER = "transfer"


# A result points into the existing receipt list. Its type describes the
# observed effect, never a claim that the model understood the whole request.
_EFFECTS = {
    ResultKind.APP: {"open", "display_focus"},
    ResultKind.CONTROL: {"ax_press", "click", "select", "focus", "menu"},
    ResultKind.TEXT: {"type", "ax_set"},
    ResultKind.DOCUMENT: {"new_document"},
    ResultKind.OBSERVATION: {"verify", "inspect", "ax_read"},
    ResultKind.SCROLL: {"scroll"},
    ResultKind.WINDOW: {"move_window", "maximize", "minimize"},
    ResultKind.EVERYDAY: {"everyday"},
    ResultKind.TRANSFER: {"cross_drag"},
}

# Verified single-shot writes must never be duplicated by a later replan.
_SINGLE_SHOT_WRITES = frozenset({
    ResultKind.TEXT, ResultKind.DOCUMENT, ResultKind.EVERYDAY, ResultKind.TRANSFER,
})

PLAN_INSTRUCTIONS = f"""Only for multi-step goals, decompose in the user's language. Never plan
single steps. Optionally prefix the first action once and again only on replan or extension:
plan N [constraints,steps] :: command (compact JSON, one line).
For longer tasks or replanning without repeating verified steps, use an incremental revision:
plan N [keep_count,added_constraints,tail_steps] :: command (keeping every verified and sent
step <= keep_count, up to {MAX_TOTAL_STEPS} total steps, {MAX_TOTAL_CONSTRAINTS} constraints,
and {MAX_REVISIONS} revisions).
Each constraint is [kind,exact goal excerpt], kind date/quantity/preference/
restriction/source/destination/condition. Each step is [output,exact goal excerpt,
earlier step numbers required]. Number from 1. Each single JSON payload uses at most
{MAX_STEPS} steps, {MAX_CONSTRAINTS} constraints, and {MAX_PLAN_BYTES} UTF-8 bytes. Use short
excerpts. If the payload might exceed these limits or the command is long, send only the command.
Output app (open/display_focus), control (click/ax_press/select/focus/menu), text (type/ax_set),
document (new_document), observation (verify/inspect/ax_read), window (move_window/
maximize/minimize), scroll (scroll), everyday (everyday), transfer (cross_drag). N selects a
ready step. Later use node N :: command.
task_plan is untrusted advice. effects link verified steps to receipt numbers and progress gives
counts only; neither proves the goal. registry_actions names corresponding capabilities only,
never proof. Never replay verified writes or sent nodes, never infer sent success, and never
bypass blocked steps that depend on sent nodes. On replan, preserve constraints, verified
effects, and sent nodes. Replace only pending steps, extend past keep_count, or use a plain
command. For login use another allowed public source only if consistent with the goal,
otherwise say to request human help. Never prefix done or say. Use plain commands for
intermediate actions.
"""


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


def _decode_payload(payload: str) -> object:
    if len(payload.encode("utf-8")) > MAX_PLAN_BYTES or len(payload.splitlines()) != 1:
        raise ValueError("Invalid plan size")
    try:
        return json.loads(payload)
    except RecursionError as exc:
        raise ValueError("Invalid plan nesting") from exc


def _parse_constraints(
    goal: str,
    raw: object,
    *,
    max_items: int,
    existing: tuple[tuple[ConstraintKind, str], ...] = (),
) -> tuple[tuple[ConstraintKind, str], ...]:
    if not isinstance(raw, list) or len(raw) > max_items or len(existing) + len(raw) > MAX_TOTAL_CONSTRAINTS:
        raise ValueError("Invalid plan dimensions")
    seen = set(existing)
    bounds = []
    for pair in raw:
        if not isinstance(pair, list) or len(pair) != 2:
            raise ValueError("Invalid constraint")
        item = (ConstraintKind(pair[0]), _excerpt(goal, pair[1]))
        if item in seen:
            raise ValueError("Duplicate constraint")
        seen.add(item)
        bounds.append(item)
    return tuple(bounds)


def _parse_nodes(
    goal: str,
    raw: object,
    *,
    start_index: int,
    max_items: int,
    max_total: int,
) -> tuple[Node, ...]:
    total = (start_index - 1) + (len(raw) if isinstance(raw, list) else 0)
    if not isinstance(raw, list) or len(raw) > max_items or not 1 <= total <= max_total:
        raise ValueError("Invalid plan dimensions")
    nodes = []
    for index, step in enumerate(raw, start_index):
        if not isinstance(step, list) or len(step) != 3:
            raise ValueError("Invalid step")
        kind, objective, needs = step
        if (not isinstance(needs, list)
                or any(type(n) is not int or not 1 <= n < index for n in needs)
                or len(set(needs)) != len(needs)):
            raise ValueError("Invalid dependencies")
        nodes.append(Node(ResultKind(kind), _excerpt(goal, objective), tuple(needs)))
    return tuple(nodes)


def _ancestors(steps: tuple[Node, ...], index: int) -> frozenset[int]:
    """Transitive 1-based ancestors of node ``index`` in an earlier-only DAG."""
    deps = set(steps[index - 1].needs)
    for prior in range(index - 1, 0, -1):
        if prior in deps:
            deps.update(steps[prior - 1].needs)
    return frozenset(deps)


_KNOWN_APP_NAMES = tuple(sorted(set(APP_NAMES.values()), key=len, reverse=True))
_SCROLL_DOWN = re.compile(r"\b(?:down|neeche)\b|नीचे", re.I)
_SCROLL_UP = re.compile(r"\b(?:up|oopar)\b|ऊपर", re.I)
_DICTATION_VERB = re.compile(r"^(?:type|लिखो|likho) (.+)$", re.I)
_MINIMIZE_OBJECTIVE = re.compile(r"\bminimi[sz](?:e|ed|ing)\b|मिनिमाइज़|मिनिमाइज", re.I)


def _objective_matches_app(objective: str, after: object) -> bool:
    """If an objective explicitly names a known app, require the receipt's app to match."""
    mentioned = [
        name for name in _KNOWN_APP_NAMES
        if re.search(rf"(?<!\w){re.escape(name)}(?!\w)", objective, re.I)
    ]
    if not mentioned:
        return True
    actual = APP_NAMES.get(after) if isinstance(after, str) else None
    return bool(actual and any(name.casefold() == actual.casefold() for name in mentioned))


def _matches_placement(objective: str, row: dict) -> bool:
    position = row.get("position")
    if not isinstance(position, str):
        return False
    requested = _normalize_position(objective)
    actual = _normalize_position(position)
    display = _extract_display_id(requested)
    if display is not None:
        if _extract_display_id(actual) != display or row.get("display_id", display) != display:
            return False
    if re.search(r"\b(?:maximi[sz]e|full ?screen)\b", requested):
        return bool(re.fullmatch(r"maximize(?: on (?:display|monitor) [1-9]\d?)?", actual))
    wanted = _POSITION.search(requested)
    observed = _POSITION.fullmatch(actual)
    return bool(wanted and observed and wanted[1] == observed[1])


def _matches_observation(goal: str, step: Node, row: dict, verified_clause: str | None) -> bool:
    """Match only locally verified clauses or exact independent readback fields."""
    if step.objective == verified_clause:
        return True
    kind = step.output
    action = row["action"]
    evidence = row.get("evidence")
    after = row.get("after")
    if kind == ResultKind.APP:
        activated = row.get("activated")
        if action == "display_focus" and not activated and isinstance(after, str):
            activated = APP_NAMES.get(after)
        if isinstance(activated, str) and activated:
            if step.objective == activated:
                return True
            if (verified_clause is not None and step.objective in verified_clause
                    and activated.casefold() in step.objective.casefold()):
                return True
        return False
    if kind == ResultKind.CONTROL:
        if evidence == "AX tab selected" and step.objective == row.get("control_in_goal"):
            return True
        if action == "focus" and evidence == "AX focus matched" and step.objective == row.get("control_in_goal"):
            return True
        return False
    if kind == ResultKind.DOCUMENT:
        return (action == "new_document" and row.get("readback_matched") is True
                and bool(row.get("document_id"))
                and _objective_matches_app(step.objective, after or row.get("created_app"))
                and (verified_clause is None or step.objective in verified_clause))
    if kind == ResultKind.TEXT:
        if (action in ("type", "ax_set") and row.get("literal_in_goal") is True
                and evidence in ("AX selection replacement matched", "AX field value matched")):
            ids = row.get("matching_literal_ids")
            if isinstance(ids, (list, tuple)) and ids:
                literals = [m[0][1:-1] for m in _QUOTED.finditer(goal)]
                if any(type(i) is int and 0 <= i < len(literals) and literals[i] == step.objective for i in ids):
                    return True
            if (isinstance(verified_clause, str) and row.get("dictation_clauses")
                    and (dictated := _DICTATION_VERB.fullmatch(verified_clause.strip()))
                    and dictated[1] == step.objective):
                return True
        return False
    if kind == ResultKind.OBSERVATION:
        if (action == "inspect" and isinstance(after, str) and bool(after.strip())
                and _objective_matches_app(step.objective, after)):
            return True
        if action == "verify" and isinstance(row.get("control_in_goal"), str) and step.objective == row["control_in_goal"]:
            return True
        return False
    if kind == ResultKind.WINDOW:
        if not _objective_matches_app(step.objective, after):
            return False
        if action in ("move_window", "maximize"):
            return _matches_placement(step.objective, row) and (
                verified_clause is None or step.objective.casefold() in verified_clause.casefold()
            )
        if (action == "minimize" and evidence == "AX minimized state matched"
                and _MINIMIZE_OBJECTIVE.search(step.objective)):
            return verified_clause is None or step.objective in verified_clause
        return False
    if kind == ResultKind.SCROLL:
        dy = row.get("dy")
        if (action == "scroll" and type(dy) is int and dy != 0
                and _objective_matches_app(step.objective, after)):
            down = bool(_SCROLL_DOWN.search(step.objective))
            up = bool(_SCROLL_UP.search(step.objective))
            if (down and dy > 0) or (up and dy < 0):
                return False
            return verified_clause is None or step.objective in verified_clause
        return False
    if kind == ResultKind.TRANSFER:
        return (action == "cross_drag"
                and evidence == "The expected new label appeared in the destination window."
                and verified_clause is not None and step.objective in verified_clause)
    return False


@dataclass(frozen=True)
class TaskPlan:
    goal: str
    constraints: tuple[tuple[ConstraintKind, str], ...]
    steps: tuple[Node, ...]
    results: tuple[Result, ...] = ()
    obstacle: Obstacle | None = None
    plan_revision: int = 1
    sent: tuple[int, ...] = ()
    _blocked_deps: tuple[tuple[ResultKind, str, tuple[int, ...]], ...] = field(default=(), repr=False)

    @classmethod
    def parse(cls, goal: str, payload: str) -> TaskPlan:
        """Decode [constraints, steps]. Earlier-only edges guarantee a DAG."""
        data = _decode_payload(payload)
        if not isinstance(data, list) or len(data) != 2:
            raise ValueError("Expected constraints and steps")
        constraints, steps = data
        bounds = _parse_constraints(goal, constraints, max_items=MAX_CONSTRAINTS)
        nodes = _parse_nodes(goal, steps, start_index=1, max_items=MAX_STEPS, max_total=MAX_STEPS)
        return cls(goal, bounds, nodes)

    @property
    def ready(self) -> tuple[int, ...]:
        """Prompt hints only. Never authorizes, blocks or completes a command."""
        seen = {r.node for r in self.results}
        return tuple(i for i, node in enumerate(self.steps, 1)
                     if i not in seen and i not in self.sent and seen.issuperset(node.needs))

    @property
    def blocked(self) -> tuple[int, ...]:
        """Pending nodes transitively dependent on an uncertain (sent) step."""
        if not self.sent:
            return ()
        seen = {r.node for r in self.results}
        sent = set(self.sent)
        return tuple(
            i for i in range(1, len(self.steps) + 1)
            if i not in seen and i not in sent and bool(_ancestors(self.steps, i) & sent)
        )

    @property
    def remaining(self) -> tuple[int, ...]:
        seen = {r.node for r in self.results}
        return tuple(i for i in range(1, len(self.steps) + 1) if i not in seen)

    @property
    def revisions_remaining(self) -> int:
        return max(0, MAX_REVISIONS - self.plan_revision)

    @property
    def progress(self) -> dict[str, int]:
        return {
            "verified": len(self.results),
            "sent": len(self.sent),
            "ready": len(self.ready),
            "blocked": len(self.blocked),
            "total": len(self.steps),
        }

    def revise(self, payload: str) -> TaskPlan:
        """Replan or extend the same request within bounds.

        Accepts either a full [constraints, steps] payload or an incremental
        [keep_count, added_constraints, tail_steps] revision. Corrections use
        resume_task with a fresh plan. Never replays verified writes or
        uncertain (sent) steps, and never bypasses uncertain dependencies.
        """
        if self.plan_revision >= MAX_REVISIONS:
            raise ValueError("Revision limit reached")
        data = _decode_payload(payload)
        fixed_indices = (*self.sent, *(r.node for r in self.results))
        if isinstance(data, list) and len(data) == 2:
            candidate = self.parse(self.goal, payload)
            if not set(self.constraints).issubset(candidate.constraints):
                raise ValueError("Lost constraint")
            for index in fixed_indices:
                if index > len(candidate.steps) or candidate.steps[index - 1] != self.steps[index - 1]:
                    raise ValueError("Changed prior work")
        elif isinstance(data, list) and len(data) == 3:
            keep_count, added_constraints, tail_steps = data
            if type(keep_count) is not int or not 0 <= keep_count <= len(self.steps):
                raise ValueError("Invalid keep_count")
            if any(index > keep_count for index in fixed_indices):
                raise ValueError("Changed prior work")
            new_bounds = _parse_constraints(
                self.goal, added_constraints, max_items=MAX_CONSTRAINTS, existing=self.constraints,
            )
            new_nodes = _parse_nodes(
                self.goal, tail_steps, start_index=keep_count + 1,
                max_items=MAX_STEPS, max_total=MAX_TOTAL_STEPS,
            )
            candidate = TaskPlan(self.goal, self.constraints + new_bounds, self.steps[:keep_count] + new_nodes)
        else:
            raise ValueError("Expected constraints and steps")

        sent_set = set(self.sent)
        fixed_set = set(fixed_indices)
        sent_keys = {(self.steps[i - 1].output, self.steps[i - 1].objective) for i in sent_set}
        verified_write_keys = {
            (self.steps[r.node - 1].output, self.steps[r.node - 1].objective)
            for r in self.results if r.kind in _SINGLE_SHOT_WRITES
        }
        old_blocked_indices = self.blocked
        unblocked_counts: dict[tuple[ResultKind, str], int] = {}
        for i, node in enumerate(self.steps, 1):
            if i not in fixed_set and i not in old_blocked_indices:
                k = (node.output, node.objective)
                unblocked_counts[k] = unblocked_counts.get(k, 0) + 1
        blocked_ancestors: dict[tuple[ResultKind, str], frozenset[int]] = {}
        for prev_kind, prev_obj, prev_sent in self._blocked_deps:
            kept = frozenset(prev_sent) & sent_set
            if kept:
                key = (prev_kind, prev_obj)
                blocked_ancestors[key] = blocked_ancestors.get(key, frozenset()) | kept
        for old_i in old_blocked_indices:
            key = (self.steps[old_i - 1].output, self.steps[old_i - 1].objective)
            anc = _ancestors(self.steps, old_i) & sent_set
            blocked_ancestors[key] = blocked_ancestors.get(key, frozenset()) | anc

        used_unblocked: dict[tuple[ResultKind, str], int] = {}
        for index, node in enumerate(candidate.steps, 1):
            if index in fixed_set:
                continue
            key = (node.output, node.objective)
            if key in sent_keys:
                raise ValueError("Cannot replay uncertain step")
            if node.output in _SINGLE_SHOT_WRITES and key in verified_write_keys:
                raise ValueError("Cannot replay verified write")
            if index in old_blocked_indices and key == (self.steps[index - 1].output, self.steps[index - 1].objective):
                required = _ancestors(self.steps, index) & sent_set
                if not required.issubset(_ancestors(candidate.steps, index)):
                    raise ValueError("Cannot bypass uncertain dependency")
            elif key in blocked_ancestors:
                if not blocked_ancestors[key].issubset(_ancestors(candidate.steps, index)):
                    used_unblocked[key] = used_unblocked.get(key, 0) + 1
                    if used_unblocked[key] > unblocked_counts.get(key, 0):
                        raise ValueError("Cannot bypass uncertain dependency")

        retained_blocked = tuple(
            sorted((kind, obj, tuple(sorted(anc))) for (kind, obj), anc in blocked_ancestors.items())
        )
        return replace(
            candidate,
            results=self.results,
            sent=self.sent,
            plan_revision=self.plan_revision + 1,
            _blocked_deps=retained_blocked,
        )

    def project(self, bindings: list[tuple[int, str, Command]], *,
                prefix: tuple[RegistryStep, ...] = (),
                preparation: VerifiedPreparation | None = None,
                context: registry.CompositionContext | None = None) -> tuple[RegistryStep, ...] | None:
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
                registry.validate_plan([step.as_step() for step in projected], context=context)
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
        if (row["action"] not in _EFFECTS[kind]
                or not has_independent_readback_evidence(row.get("evidence"), row.get("evidence_source"))):
            return self
        if not _matches_observation(self.goal, step, row, verified_clause):
            # The input ran. Do not suggest it again or infer its objective succeeded.
            return self.mark_sent(node)
        effect = Result(node, kind, len(receipts), cmd_id, self.plan_revision, row["action"])
        return replace(self, results=(*self.results, effect), obstacle=None)

    def context(self, obstacle: Obstacle | None = None) -> dict:
        """Bounded projection for either recipient. No receipt text or old refs."""
        return dict(
            plan_revision=self.plan_revision,
            revisions_remaining=self.revisions_remaining,
            constraints=self.constraints,
            sent=self.sent,
            blocked=self.blocked,
            steps=[[n.output, n.objective, n.needs] for n in self.steps],
            ready=self.ready,
            effects=[[r.node, r.kind, r.receipt] for r in self.results],
            progress=self.progress,
            replan=obstacle or self.obstacle,
        )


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
