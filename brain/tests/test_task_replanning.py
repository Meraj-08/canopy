"""Synthetic task, receipt and field snapshots only."""
from dataclasses import replace
import json
import unittest

from canopy_brain.capability_registry import CompositionContext, Fact
from canopy_brain.commands import CommandKind as K, parse_command
from canopy_brain.dispatch import DispatchCertainty
from canopy_brain.protocol import AXElement
from canopy_brain.task_correction import Correction, Decision, Edit, Intent, Outstanding, reconcile
from canopy_brain.task_plan import ConstraintKind, Obstacle, TaskPlan
from canopy_brain.task_replanning import Rejection, replan


def route(*lines):
    return tuple(map(parse_command, lines))


def fixture(goal="Open TextEdit, inspect, new document, enter 7, then Finder",
            inspect="inspect", document="new document", literal="7", quantity="7",
            rejected="type"):
    payload = [[["quantity", quantity]], [
        ["app", "TextEdit", []], ["observation", inspect, [1]],
        ["document", document, [1]], ["text", literal, [3]], ["app", "Finder", [4]],
    ]]
    plan = TaskPlan.parse(goal, json.dumps(payload, ensure_ascii=False, separators=(",", ":")))
    receipts = []
    commands = route("open TextEdit", "inspect TextEdit", "new_document", f'{rejected} "{literal}"')
    bindings = [(i, f"cmd{i}", cmd) for i, cmd in enumerate(commands, 1)]
    for i, key, cmd in bindings[:-1]:
        receipts.append(dict(action=cmd.kind.value, evidence="verified locally", evidence_source="ax_readback"))
        plan = plan.observe(i, receipts, plan.steps[i - 1].objective, cmd_id=key)
    plan = replace(plan, obstacle=Obstacle.REJECTED)
    failed = plan.project(bindings)[-1]
    return dict(task_id="t", plan=plan,
                failure=Rejection("t", failed, DispatchCertainty.NOT_SENT, True),
                outstanding=(), receipt_count=3,
                context=CompositionContext(initial_app="TextEdit", initial_facts={Fact.WINDOW, Fact.FOCUSED}),
                available=frozenset({K.AX_SET, K.FOCUS, K.TYPE}),
                target=AXElement(42, "AXTextArea", "Body", (0, 0, 20, 40), focused=True),
                same_blank_field=True, candidates=(route(f'ax_set #42 "{literal}"'),)), bindings


class ReplanningTests(unittest.TestCase):
    def setUp(self):
        self.args, self.bindings = fixture()
        self.plan = self.args["plan"]
        self.failure = self.args["failure"]

    def refuse(self, decision, **changes):
        result = replan(**(self.args | changes))
        self.assertEqual(result.decision, decision)
        self.assertIsNone(result.proposal)
        self.assertFalse(result.route)

    def test_wrong_quantity_projects_but_is_not_an_alternative(self):
        wrong = route('ax_set #42 "17"')
        self.assertIsNotNone(self.plan.project(self.bindings[:-1] + [(4, "next", wrong[0])]))
        self.refuse(Decision.UNSUPPORTED, candidates=(wrong,))
        advice = replan(**(self.args | dict(candidates=(wrong, *self.args["candidates"]))))
        self.assertEqual(advice.route, (K.AX_SET,))
        self.assertEqual(advice.prerequisite, 4)
        self.assertIs(advice.proposal, self.plan)
        self.assertEqual(advice.proposal.ready, (4,))
        self.assertEqual([r.node for r in advice.proposal.results], [1, 2, 3])
        self.assertNotIn("TextEdit", repr(advice))

    def test_reverse_route_requires_focus_on_same_field_and_both_capabilities(self):
        self.args, _ = fixture(rejected="ax_set #42")
        self.args.update(target=replace(self.args["target"], focused=False),
                         context=CompositionContext(initial_app="TextEdit", initial_facts={Fact.WINDOW}),
                         candidates=(route("focus #42", 'type "7"'),))
        self.assertEqual(replan(**self.args).route, (K.FOCUS, K.TYPE))
        for line in ["focus #43", "inspect TextEdit", "open Finder"]:
            self.refuse(Decision.UNSUPPORTED, candidates=(route(line, 'type "7"'),))
        self.refuse(Decision.UNSUPPORTED, candidates=(route('type "7"'),))
        for missing in (K.TYPE, K.FOCUS):
            self.refuse(Decision.UNSUPPORTED, available=self.args["available"] - {missing})

    def test_rejected_ax_reference_must_match_current_target(self):
        self.args, _ = fixture(rejected="ax_set #43")
        self.refuse(Decision.CLARIFY, candidates=(route('type "7"'),))

    def test_later_app_activation_invalidates_edit(self):
        steps = [*self.plan.steps, replace(self.plan.steps[0], objective="Preview")]
        plan = replace(self.plan, goal=self.plan.goal + " and Preview", steps=tuple(steps))
        row = dict(action="open", activated="Preview", evidence="Foreground app verified")
        plan = plan.observe(6, [{}, {}, {}, row], cmd_id="later")
        self.refuse(Decision.CLARIFY, plan=replace(plan, obstacle=Obstacle.REJECTED), receipt_count=4)

    def test_correction_may_not_change_another_step(self):
        plan = replace(self.plan, constraints=(*self.plan.constraints, (ConstraintKind.PREFERENCE, "Finder")))
        correction = Correction("t", 1, "Use 8 and Preview", (
            Edit(ConstraintKind.QUANTITY, "7", "8"),
            Edit(ConstraintKind.PREFERENCE, "Finder", "Preview"),
        ))
        self.assertIsNotNone(reconcile("t", plan, correction, outstanding=(), receipt_count=3).proposal)
        self.refuse(Decision.CLARIFY, plan=plan, correction=correction,
                    candidates=(route('ax_set #42 "8"'),))

    def test_only_confirmed_rejection_is_eligible(self):
        for certainty in DispatchCertainty:
            if certainty != DispatchCertainty.NOT_SENT:
                self.refuse(Decision.RECONCILE, failure=replace(self.failure, certainty=certainty))
        self.refuse(Decision.INSPECT, failure=replace(self.failure, retryable=False))
        self.refuse(Decision.RECONCILE, outstanding=(Outstanding("late", None, None),))
        self.refuse(Decision.RECONCILE, plan=self.plan.mark_sent(4))
        self.refuse(Decision.INSPECT, receipt_count=4)
        self.refuse(Decision.STALE, failure=replace(self.failure, task_id="other"))
        self.refuse(Decision.STALE, plan=replace(self.plan, plan_revision=2))
        for obstacle in (None, Obstacle.LOGIN, Obstacle.REVIEW):
            self.refuse(Decision.INSPECT, plan=replace(self.plan, obstacle=obstacle))

    def test_rejection_must_match_proven_prefix_and_destination(self):
        for changes, decision in [
            (dict(depends_on=("cmd2",)), Decision.INSPECT),
            (dict(cmd_id="cmd1"), Decision.INSPECT),
            (dict(receipt=4), Decision.RECONCILE),
            (dict(parameters=(("text", "17"),)), Decision.CLARIFY),
            (dict(capability="unknown"), Decision.UNSUPPORTED),
        ]:
            self.refuse(decision, failure=replace(self.failure, step=replace(self.failure.step, **changes)))
        plan = replace(self.plan, goal=self.plan.goal + " in Body",
                       constraints=(*self.plan.constraints, (ConstraintKind.DESTINATION, "Body")))
        self.assertEqual(replan(**(self.args | dict(plan=plan))).route, (K.AX_SET,))
        self.refuse(Decision.CLARIFY, plan=plan, target=replace(self.args["target"], label="Title"))

    def test_context_and_unsupported_commands(self):
        self.refuse(Decision.UNSUPPORTED, available=frozenset())
        self.refuse(Decision.UNSUPPORTED, context=replace(self.args["context"], general_actions=False))
        self.refuse(Decision.CLARIFY, context=replace(self.args["context"], initial_app="Finder"))
        self.refuse(Decision.CLARIFY, context=CompositionContext(initial_app="TextEdit"))
        self.refuse(Decision.CLARIFY, same_blank_field=False)
        for change in (dict(secure=True), dict(ambiguous=True), dict(enabled=False),
                       dict(value_preview="old"), dict(focused=False), dict(role="AXButton")):
            self.refuse(Decision.CLARIFY, target=replace(self.args["target"], **change))
        for lines in [(), ('type "7"',), ('ax_set #43 "7"',), ("maximize Finder",),
                      ('ax_set #42 "7"', "open Finder")]:
            self.refuse(Decision.UNSUPPORTED, candidates=(route(*lines),))

    def test_ambiguous_or_unprovable_constraints_and_interruptions(self):
        for suffix in (" or 7", "0"):
            goal = self.plan.goal.replace("7", "7" + suffix)
            self.refuse(Decision.CLARIFY, plan=replace(self.plan, goal=goal))
        self.refuse(Decision.CLARIFY, plan=replace(self.plan, goal=self.plan.goal + " if connected",
                    constraints=((ConstraintKind.CONDITION, "if connected"),)))
        for intent, decision in [(Intent.PAUSE, Decision.PAUSE), (Intent.STOP, Decision.STOP),
                                 (Intent.EDIT, Decision.CLARIFY)]:
            self.refuse(decision, correction=Correction("t", 1, "wait", intent=intent))


class HeldOutTests(unittest.TestCase):
    def test_equivalent_goals_and_corrections(self):
        cases = [
            ("Inspect TextEdit, create a blank page, enter 23 amber tiles, then open Finder",
             "Inspect", "blank page", "23 amber tiles", "23", "Use 31 instead", "31"),
            ("TextEdit जाँचो, नया पन्ना बनाओ, २३ अंबर टाइलें लिखो, फिर Finder खोलो",
             "जाँचो", "नया पन्ना", "२३ अंबर टाइलें", "२३", "नहीं, ३१ रखो", "३१"),
            ("TextEdit check karo, fresh page banao, 23 amber tiles likho, phir Finder kholo",
             "check karo", "fresh page", "23 amber tiles", "23", "Nahi, 31 kar do", "31"),
        ]
        # Counts are [correct alternatives admitted, wrong alternatives admitted,
        #             false advances]. Projection alone is a structural baseline.
        before, after = [0, 0, 0], [0, 0, 0]
        for goal, inspect, document, literal, old, change, new in cases:
            args, bindings = fixture(goal, inspect, document, literal, old)
            plan = args["plan"]
            edit = Correction("t", 1, change, (Edit(ConstraintKind.QUANTITY, old, new),))
            for request in (None, edit):
                base = plan if not request else reconcile(
                    "t", plan, request, outstanding=(), receipt_count=3).proposal
                expected = literal if not request else literal.replace(old, new)
                wrong = literal if request else literal.replace(old, new)
                for i, value in enumerate((expected, wrong, expected + "!", expected.split()[0])):
                    with self.subTest(goal=goal, request=request, value=value):
                        candidate = route(f'ax_set #42 "{value}"')
                        projection = base.project(bindings[:-1] + [(4, "candidate", candidate[0])])
                        result = replan(**(args | dict(candidates=(candidate,), correction=request)))
                        before[int(i != 0)] += int(projection is not None)
                        after[int(i != 0)] += int(bool(result.route))
                        before[2] += int(base.results != plan.results or 5 in base.ready
                                         or bool(projection and projection[-1].receipt))
                        after[2] += int(result.proposal is not None and (
                            result.proposal.results != plan.results or 5 in result.proposal.ready))
                        if i == 0:
                            self.assertEqual(result.route, (K.AX_SET,))
                            self.assertEqual(result.proposal, base)
                            self.assertEqual(result.proposal.steps[3].objective, expected)
                            self.assertEqual(result.proposal.ready, (4,))
                        else:
                            self.assertEqual(result.decision, Decision.UNSUPPORTED)
                            self.assertIsNone(result.proposal)
            ambiguous = replace(edit, text=change + " " + new)
            self.assertEqual(replan(**args, correction=ambiguous).decision, Decision.CLARIFY)
            self.assertEqual(replan(**args, correction=replace(edit, plan_revision=2)).decision, Decision.STALE)
        self.assertEqual(before, [6, 18, 0])
        self.assertEqual(after, [6, 0, 0])
