"""Offline advice for a rejected text prerequisite in a structured TaskPlan.

The owner supplies a trusted parsed plan, its rejected projection and a fresh
snapshot of the same blank field. Only candidate commands are predictions.
Never infer a dispatch outcome, a blank value or target identity from a preview.
"""
from __future__ import annotations

from dataclasses import dataclass, field

from . import capability_registry as registry
from .commands import Command, CommandKind as K
from .dispatch import DispatchCertainty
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

    @classmethod
    def capture(cls, task_id: str, plan: TaskPlan, node: int, command: Command,
                result: dict, prefix: tuple[RegistryStep, ...]) -> Rejection | None:
        """Only the local owner can supply a correlated dispatch result and prefix."""
        key = result.get("cmd_id")
        if (result.get("ok") is not False or result.get("status") != "failed"
                or result.get("retryable") is not True or result.get("dispatched") is not True
                or result.get("dispatch_certainty") is not DispatchCertainty.NOT_SENT
                or result.get("partial_change") or not key or plan.obstacle or plan.sent
                or type(node) is not int or node not in plan.ready
                or len(prefix) != len(plan.results) or command.kind not in (K.TYPE, K.AX_SET)):
            return None
        projected = plan.project([(node, key, command)], prefix=prefix)
        if not projected or projected[-1].receipt is not None:
            return None
        return cls(task_id, projected[-1], result["dispatch_certainty"], result["retryable"])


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
           correction: Correction | None = None) -> Replan:
    """Suggest a route for one ready node. No approval, retry or completion.

    Supply the full receipt count and all unsettled effects as for reconcile().
    retryable means a definite retryable rejection, excluding stops/timeouts.
    same_blank_field requires independent owner confirmation after rejection.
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
    if (same_blank_field is not True or target.secure or target.ambiguous
            or not target.enabled or target.role not in ("AXTextField", "AXTextArea")
            or target.value_preview not in ("", None) or type(target.ref) is not int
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
    if failed.capability == "ax_set" and params["element_ref"] != target.ref:
        return Replan(Decision.CLARIFY)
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
