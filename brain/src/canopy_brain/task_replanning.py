"""Offline advice for a rejected text prerequisite in a structured TaskPlan.

The owner supplies a trusted parsed plan, its rejected projection and a fresh
snapshot of the same blank field. Only candidate commands are predictions.
Never infer a dispatch outcome, a blank value or target identity from a preview.
"""
from dataclasses import dataclass, field
import re

from . import capability_registry as registry
from .commands import Command, CommandKind as K
from .dispatch import DispatchCertainty
from .goal_check import APP_NAMES, _QUOTED, _clauses
from .protocol import AXElement
from .task_correction import (
    Correction, Decision, Intent, Outstanding, _owner, _unique_span, reconcile,
)
from .task_plan import ConstraintKind, Obstacle, RegistryStep, ResultKind, TaskPlan


@dataclass(frozen=True, slots=True)
class Rejection:
    task_id: str
    step: RegistryStep
    certainty: DispatchCertainty
    retryable: bool


@dataclass(frozen=True, slots=True)
class Replan:
    decision: Decision
    proposal: TaskPlan | None = field(default=None, repr=False)
    prerequisite: int | None = None
    route: tuple[K, ...] = ()


def _app(plan: TaskPlan, index: int) -> str | None:
    """Require one proven app ancestor, still the most recently opened app."""
    ancestors = set(plan.steps[index - 1].needs)
    for i in range(index - 1, 0, -1):
        if i in ancestors:
            ancestors.update(plan.steps[i - 1].needs)
    apps = [r.node for r in plan.results if r.kind == ResultKind.APP]
    if apps and ancestors.intersection(apps) == {apps[-1]}:
        return plan.steps[apps[-1] - 1].objective
    return None


def _literal(plan: TaskPlan, index: int, target: AXElement) -> str | None:
    """Support only constraints whose effect can be checked locally."""
    literal = plan.steps[index - 1].objective
    if not _unique_span(plan.goal, literal, ConstraintKind.QUANTITY):
        return None
    for kind, phrase in plan.constraints:
        if kind == ConstraintKind.DESTINATION:
            if phrase != target.label or not _unique_span(plan.goal, phrase, kind) or phrase in literal:
                return None
        elif kind in (ConstraintKind.DATE, ConstraintKind.QUANTITY, ConstraintKind.PREFERENCE):
            owner = _owner(plan, kind, phrase)
            if not owner or owner[2] != index:
                return None
        else:
            # E.g. a condition or prohibition cannot be proven by an edit.
            return None
    return literal


def _route(commands: tuple[Command, ...], alternative: K, literal: str,
           target: AXElement, context: registry.CompositionContext,
           available: frozenset[K]) -> tuple[K, ...]:
    """Validate the entire replacement against fresh facts, never past predictions."""
    if not isinstance(commands, tuple) or not 1 <= len(commands) <= 2:
        return ()
    steps = []
    for command in commands:
        if (not isinstance(command, Command) or not isinstance(command.kind, K)
                or command.kind not in available or command.draw_id is not None
                or command.options or not isinstance(command.args, dict)
                or "element_ref" in command.args):
            return ()
        params = command.args.copy()
        if command.element_ref is not None:
            params["element_ref"] = command.element_ref
        if command.kind in (K.FOCUS, K.AX_SET) and command.element_ref != target.ref:
            return ()
        steps.append(dict(cmd_id=str(len(steps) + 1), capability=command.kind.value,
                          parameters=params, depends_on=["1"] if steps else []))
    route = tuple(c.kind for c in commands)
    expected = (K.FOCUS, K.TYPE) if alternative == K.TYPE and not target.focused else (alternative,)
    if route != expected or commands[-1].args.get("text" if alternative == K.TYPE else "value") != literal:
        return ()
    try:
        registry.validate_plan(steps, context=context)
    except registry.InvalidPlan:
        return ()
    return route


def replan(task_id: str, plan: TaskPlan, failure: Rejection, *,
           outstanding: tuple[Outstanding, ...], receipt_count: int,
           context: registry.CompositionContext, available: frozenset[K],
           target: AXElement, same_blank_field: bool,
           candidates: tuple[tuple[Command, ...], ...],
           correction: Correction | None = None, same_field: bool = False) -> Replan:
    """Suggest a route for one ready node. No approval, retry or completion.

    Supply the full receipt count and all unsettled effects as for reconcile().
    retryable means a definite retryable rejection, excluding stops/timeouts.
    same_blank_field requires independent owner confirmation after rejection.
    same_field alone only supports an explicit whole-field replacement.
    A RECHECK still requires fresh binding, consent and verification per step.
    """
    failed = failure.step
    index = failed.node
    if (failure.task_id != task_id or type(failed.plan_revision) is not int
            or failed.plan_revision != plan.plan_revision):
        return Replan(Decision.STALE)
    request = correction or Correction(task_id, plan.plan_revision, "continue", intent=Intent.CONTINUE)
    advice = reconcile(task_id, plan, request, outstanding=outstanding, receipt_count=receipt_count)
    if advice.decision != Decision.RECHECK:
        return Replan(advice.decision)
    if failure.certainty is not DispatchCertainty.NOT_SENT or failed.receipt is not None:
        return Replan(Decision.RECONCILE)
    if (plan.obstacle != Obstacle.REJECTED or failure.retryable is not True
            or type(index) is not int or index not in plan.ready
            or any(r.cmd_id == failed.cmd_id for r in plan.results)):
        return Replan(Decision.INSPECT)
    if (plan.steps[index - 1].output != ResultKind.TEXT
            or failed.capability not in ("type", "ax_set")):
        return Replan(Decision.UNSUPPORTED)

    revised = advice.proposal
    assert revised is not None
    if correction and correction.edits and (
            index not in advice.affected or any(a != b for i, (a, b) in
            enumerate(zip(plan.steps, revised.steps), 1) if i != index)):
        return Replan(Decision.CLARIFY)
    ids = {r.node: r.cmd_id for r in plan.results}
    if (not failed.cmd_id or None in ids.values() or len(set(ids.values())) != len(ids)
            or failed.depends_on != tuple(ids[n] for n in plan.steps[index - 1].needs)):
        return Replan(Decision.INSPECT)
    replacement = (same_field is True and correction is None and failed.capability == "type"
                   and explicit_replacement(plan, index, target))
    if (not replacement and (same_blank_field is not True or target.value_preview not in ("", None))):
        return Replan(Decision.CLARIFY)
    if (target.secure or target.ambiguous
            or not target.enabled or target.role not in ("AXTextField", "AXTextArea")
            or type(target.ref) is not int
            or not 0 < target.ref <= 2**31 - 1
            or not isinstance(context, registry.CompositionContext)
            or registry.Fact.WINDOW not in context.initial_facts
            or (registry.Fact.FOCUSED in context.initial_facts) != target.focused):
        return Replan(Decision.CLARIFY)
    app = _app(plan, index)
    if (not app or app.lower() != context.initial_app
            or not _unique_span(plan.goal, app, ConstraintKind.SOURCE)
            or not _unique_span(revised.goal, app, ConstraintKind.SOURCE)):
        return Replan(Decision.CLARIFY)
    old = _literal(plan, index, target)
    literal = _literal(revised, index, target)
    if not old or not literal:
        return Replan(Decision.CLARIFY)
    params = dict(failed.parameters)
    try:
        descriptor = registry.validate_parameters(failed.capability, params)
    except registry.InvalidPlan:
        return Replan(Decision.UNSUPPORTED)
    if params.get("text", params.get("value")) != old:
        return Replan(Decision.CLARIFY)
    if len(descriptor.alternatives) != 1:
        return Replan(Decision.UNSUPPORTED)
    alternative = descriptor.alternatives[0]
    for commands in candidates:
        route = _route(commands, alternative, literal, target, context, available)
        if route:
            return Replan(Decision.RECHECK, revised, index, route)
    return Replan(Decision.UNSUPPORTED)


def explicit_replacement(plan: TaskPlan, index: int, target: AXElement) -> bool:
    """Recognize a complete affirmative request, independent of planner excerpts.

    Existing fields have no blank-value proof. Only a full-value assignment
    permits considering AX_SET here. Unknown clauses (including qualifications,
    corrections or negation) require clarification. Keep literal data quoted.
    """
    if index != 2 or len(plan.steps) != 3 or "\ufffc" in plan.goal or "?" in plan.goal:
        return False
    clauses = _clauses(plan.goal)
    literals = [match[0][1:-1] for match in _QUOTED.finditer(plan.goal)]
    first, edit, last = plan.steps
    label = target.label
    if (len(clauses) != 3 or literals != [edit.objective] or not edit.objective.isprintable()
            or edit.output != ResultKind.TEXT or edit.needs != (1,) or last.needs != (2,)
            or first.objective == last.objective
            or (ConstraintKind.DESTINATION, label) not in plan.constraints
            or not re.fullmatch(r'[\w\u0900-\u097f]+', label)):
        return False

    # Parse every clause, including the ones outside the edit. Never accept
    # an unmatched prefix or suffix just because the model omitted it.
    for node, clause in ((first, clauses[0]), (last, clauses[2])):
        app = re.escape(node.objective)
        if (node.output != ResultKind.APP or node.objective not in APP_NAMES.values()
                or not re.fullmatch(rf"(?i:open|activate|switch to) {app}|{app} (?i:खोलो|खोलें|kholo|open karo)", clause)):
            return False
    field_name = re.escape(label)
    return bool(re.fullmatch(
        rf"(?i:set) {field_name} (?i:to) \ufffc0\ufffc"
        rf"|(?i:fill) {field_name} (?i:with) \ufffc0\ufffc"
        rf"|{field_name} (?i:में|mein|me) \ufffc0\ufffc (?i:सेट करो|सेट करें|set karo|set kar do)",
        clauses[1],
    ))


@dataclass(frozen=True, slots=True)
class FieldRetry:
    """One run-local proposal boundary. Never retain a permit or field contents."""
    failure: Rejection
    observation: int
    identity: tuple = field(repr=False)

    def accepts(self, task_id: str, plan: TaskPlan, candidate: Command,
                target: AXElement, app: str, receipt_count: int) -> bool:
        context = registry.CompositionContext(
            initial_app=app, initial_facts={registry.Fact.WINDOW, registry.Fact.FOCUSED},
            mode=registry.ExecutionMode.DRIVE, general_actions=True,
        )
        available = registry.discover(available=context.initial_facts, app=app,
                                      mode=context.mode, general_actions=context.general_actions)
        advice = replan(task_id, plan, self.failure, outstanding=(), receipt_count=receipt_count,
                        context=context, available=frozenset(d.capability for d in available),
                        target=target, same_blank_field=False, same_field=True,
                        candidates=((candidate,),))
        return advice.route == (K.AX_SET,)
