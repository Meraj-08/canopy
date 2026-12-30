"""Advisory reconciliation for a single paused task. No dispatch or approval.

The caller owns interruption, privacy screening, language interpretation and
the authoritative snapshot. Retire approvals on every current interruption.
Purge TaskReferences on Stop or correction, even for clarification. Wait
suspends use until fresh validation of the unchanged task. Ignore stale advice.
A proposal requires a fresh target check, normal review and goal check. Never pass it
directly to resume_task or treat a delayed acknowledgement as a fresh snapshot.
Discard speculative registry projections and reviewed selections. Only a verified
receipt prefix may survive. Stop is terminal at the owner, independent of advice.
"""
from __future__ import annotations

from dataclasses import dataclass, replace
from enum import StrEnum
import json
import re
import unicodedata

from .goal_check import task_steps
from .task_plan import ConstraintKind, TaskPlan


DAY = (r"(?:Day after tomorrow|Day before yesterday|Monday|Tuesday|Wednesday|"
       r"Thursday|Friday|Saturday|Sunday|Today|Yesterday|Tomorrow)")
_DAY_WORD = re.compile(rf"\b{DAY}\b", re.I)


def revise_pending_date(goal: str, steps: list[dict], verified: int, day: str) -> str | None:
    """Change one pending date without rebuilding the goal from lossy clauses."""
    if not re.fullmatch(DAY, day, re.I) or not 0 <= verified < len(steps):
        return None
    if [s["request"] for s in task_steps(goal)] != [s["request"] for s in steps]:
        return None
    expected = []
    changes = 0
    for index, step in enumerate(steps):
        if step["done"] != (index < verified):
            return None
        request = step["request"]
        if index >= verified:
            request, count = _DAY_WORD.subn(day, request)
            changes += count
        expected.append(request)
    # A single pending date follows every date in the verified prefix.
    # Re-parse to reject ambiguous mappings or a stale checklist.
    matches = list(_DAY_WORD.finditer(goal))
    if changes != 1 or not matches:
        return None
    match = matches[-1]
    revised = goal[:match.start()] + day + goal[match.end():]
    if [step["request"] for step in task_steps(revised)] != expected:
        return None
    return revised


class Intent(StrEnum):
    EDIT = "edit"
    STOP = "stop"
    PAUSE = "pause"
    CONTINUE = "continue"
    UNDO = "undo"


class Decision(StrEnum):
    STALE = "stale"
    STOP = "stop"
    PAUSE = "pause"
    RECONCILE = "reconcile_dispatch"
    CLARIFY = "clarify"
    INSPECT = "inspect_completed_work"
    UNSUPPORTED = "unsupported_undo"
    RECHECK = "recheck_target"


@dataclass(frozen=True, slots=True)
class Edit:
    kind: ConstraintKind
    old: str
    new: str


@dataclass(frozen=True, slots=True)
class Correction:
    task_id: str
    plan_revision: int
    text: str
    edits: tuple[Edit, ...] = ()
    intent: Intent = Intent.EDIT


@dataclass(frozen=True, slots=True)
class Outstanding:
    """Unsettled command from the local owner, including possibly sent input."""
    cmd_id: str
    node: int | None  # Some dispatches have no plan binding.
    plan_revision: int | None


@dataclass(frozen=True, slots=True)
class Advice:
    decision: Decision
    affected: tuple[int, ...] = ()
    proposal: TaskPlan | None = None
    outstanding: tuple[Outstanding, ...] = ()
    sent: tuple[int, ...] = ()
    suspend_references: bool = False

    @property
    def invalidate_approvals(self) -> bool:
        # A stale interruption cannot retire its successor's authority.
        return self.decision != Decision.STALE

    @property
    def purge_references(self) -> bool:
        return self.decision != Decision.STALE and not self.suspend_references


def _word(char: str) -> bool:
    return char.isalnum() or char in "_\u200c\u200d" or unicodedata.category(char).startswith("M")


# Match numeric spans without interpreting their values. A separator belongs
# to the span only between numbers, so sentence punctuation remains outside.
_FIGURES = r"[\d¼½¾⅐-⅞]+"
# Unicode space separators (Zs), tab, zero-width space and word joiner.
# Keep separate lines independent, including NEL and Unicode line breaks.
_NUMBER_SPACE = r"[\t \u00a0\u1680\u2000-\u200b\u202f\u205f\u2060\u3000]"
_NUMERIC_SPAN = re.compile(
    rf"[+−-]?[.٫．]?{_FIGURES}"
    rf"(?:(?:{_NUMBER_SPACE}+|[.,'’٫٬，．]|{_NUMBER_SPACE}*[/⁄∕:：‐‑–—−-]{_NUMBER_SPACE}*){_FIGURES})*"
)


def _unique_span(text: str, phrase: str, kind: ConstraintKind) -> tuple[int, int] | None:
    start = text.find(phrase)
    end = start + len(phrase)
    if start < 0 or text.find(phrase, start + 1) >= 0:
        return None
    # Do not turn "13" into "15" when correcting "3", or edit part of a name.
    if ((start and _word(text[start - 1]) and _word(phrase[0]))
            or (end < len(text) and _word(text[end]) and _word(phrase[-1]))):
        return None
    if kind in (ConstraintKind.QUANTITY, ConstraintKind.DATE):
        for number in _NUMERIC_SPAN.finditer(text):
            left, right = number.span()
            if left < start < right or left < end < right:
                return None
    return start, end


def _owner(plan: TaskPlan, kind: ConstraintKind, phrase: str) -> tuple[int, int, int] | None:
    """Bind one constraint to exactly one unambiguous objective."""
    span = _unique_span(plan.goal, phrase, kind)
    if span is None:
        return None
    start, end = span

    def overlaps(value: str) -> bool:
        # A match overlaps iff its first character lies in this interval.
        pos = plan.goal.find(value, max(0, start - len(value) + 1))
        return 0 <= pos < end

    if any(overlaps(value) for key, value in plan.constraints if (key, value) != (kind, phrase)):
        return None
    owner = None
    for index, node in enumerate(plan.steps, 1):
        if not overlaps(node.objective):
            continue
        offset = plan.goal.index(node.objective)
        if (owner is not None or offset > start or offset + len(node.objective) < end
                or plan.goal.find(node.objective, offset + 1) >= 0):
            return None
        owner = index
    return (start, end, owner) if owner is not None else None


def _amend(plan: TaskPlan, request: Correction) -> Advice:
    unclear = Advice(Decision.CLARIFY)
    if not isinstance(request.edits, tuple) or not 1 <= len(request.edits) <= len(plan.constraints):
        return unclear
    bounds = list(plan.constraints)
    spans = []
    replacements = []
    for edit in request.edits:
        if (not isinstance(edit, Edit) or not isinstance(edit.kind, ConstraintKind)
                or not isinstance(edit.old, str)
                or not isinstance(edit.new, str) or not edit.new.strip() or len(edit.new) > 160
                or edit.new == edit.old or (edit.kind, edit.old) not in plan.constraints):
            return unclear
        span = _owner(plan, edit.kind, edit.old)
        replacement = _unique_span(request.text, edit.new, edit.kind)
        if span is None or replacement is None:
            return unclear
        begin, finish = replacement
        if any(begin < right and finish > left for left, right in replacements):
            return unclear
        replacements.append(replacement)
        start, end, owner = span
        if any(start < right and end > left for left, right, _, _ in spans):
            return unclear
        spans.append((start, end, edit, owner))
        bounds[plan.constraints.index((edit.kind, edit.old))] = (edit.kind, edit.new)

    # Apply all replacements against original offsets. Never feed a replacement
    # back through another edit or rewrite a matching substring elsewhere.
    spans.sort(reverse=True)
    goal = plan.goal
    for start, end, edit, _ in spans:
        goal = goal[:start] + edit.new + goal[end:]
    steps = []
    # Adjacent edits can shift a constraint boundary without changing text.
    owners = {owner for _, _, _, owner in spans}
    affected = []
    for index, node in enumerate(plan.steps, 1):
        objective = node.objective
        offset = plan.goal.index(objective)
        for start, end, edit, owner in spans:
            if index != owner:
                continue
            objective = objective[:start - offset] + edit.new + objective[end - offset:]
        if index in owners or any(dep in affected for dep in node.needs):
            affected.append(index)
        steps.append([node.output, objective, node.needs])
    if any(effect.node in affected for effect in plan.results):
        return Advice(Decision.INSPECT, tuple(affected))
    try:
        payload = json.dumps([bounds, steps], ensure_ascii=False, separators=(",", ":"))
        # JSON already escapes ASCII line breaks. Keep the other splitlines()
        # separators escaped too, without expanding ordinary UTF-8 excerpts.
        for separator in ("\u0085", "\u2028", "\u2029"):
            payload = payload.replace(separator, f"\\u{ord(separator):04x}")
        candidate = TaskPlan.parse(goal, payload)
    except ValueError:
        return unclear
    for _, _, edit, owner in spans:
        binding = _owner(candidate, edit.kind, edit.new)
        if binding is None or binding[2] != owner:
            return unclear
    revised = replace(plan, goal=candidate.goal, constraints=candidate.constraints,
                      steps=candidate.steps, plan_revision=plan.plan_revision + 1)
    return Advice(Decision.RECHECK, tuple(affected), revised)


def reconcile(task_id: str, plan: TaskPlan, request: Correction, *,
              outstanding: tuple[Outstanding, ...], receipt_count: int) -> Advice:
    """Require an explicit owner snapshot. Never settle outstanding IDs here.

    Supply the full task receipt count, including work outside the graph.
    Count each settled journal effect without a receipt (e.g. late Mail)
    as an extra row or keep it in outstanding. Never derive the count from
    plan.results. Include every unresolved effect and native stopped-write
    fence in outstanding, even without a node, receipt or revision. Journal
    settlement alone cannot clear a native fence.

    Retire approvals independently of plan revision. During Wait and plain
    Continue, keep current_plan intact but do not resolve references until
    fresh validation. Expiry still runs. Stop, consent or provider changes
    and task teardown independently require purge.

    A stale or unbound in-flight command might have changed the same desktop.
    Freeze the entire run until its owner reconciles it, including on revisions
    that appear independent. A late result is not a reason to drop this fence.
    """
    nodes = tuple(range(1, len(plan.steps) + 1))
    if (not isinstance(task_id, str) or not task_id.strip() or request.task_id != task_id
            or type(request.plan_revision) is not int
            or request.plan_revision != plan.plan_revision):
        return Advice(Decision.STALE)
    if request.intent == Intent.STOP:
        return Advice(Decision.STOP, nodes, outstanding=outstanding, sent=plan.sent)
    if request.intent == Intent.PAUSE:
        return Advice(Decision.PAUSE, nodes, outstanding=outstanding, sent=plan.sent,
                      suspend_references=True)
    continuing = (request.intent == Intent.CONTINUE and request.edits == ()
                  and isinstance(request.text, str) and bool(request.text.strip()))
    if outstanding != () or plan.sent:
        return Advice(Decision.RECONCILE, nodes, outstanding=outstanding, sent=plan.sent,
                      suspend_references=continuing)
    # Like project(), require a continuous proven prefix. Even a settled
    # action beyond that prefix (e.g. Mail) might otherwise be repeated.
    if (type(receipt_count) is not int or receipt_count != len(plan.results)
            or any(effect.receipt != pos for pos, effect in enumerate(plan.results, 1))):
        return Advice(Decision.INSPECT, nodes, suspend_references=continuing)
    if request.intent == Intent.UNDO:
        return Advice(Decision.UNSUPPORTED)
    if not isinstance(request.text, str) or not request.text.strip():
        return Advice(Decision.CLARIFY)
    if continuing:
        return Advice(Decision.RECHECK, proposal=plan, suspend_references=True)
    if request.intent != Intent.EDIT:
        return Advice(Decision.CLARIFY)
    return _amend(plan, request)
