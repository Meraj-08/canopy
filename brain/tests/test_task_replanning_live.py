"""Synthetic commands and command-tagged observations through General Act."""
from dataclasses import replace
import json
from unittest.mock import patch

from canopy_brain.capability_registry import CompositionContext, Fact
from canopy_brain.commands import CommandKind as K, parse_command
from canopy_brain.task_correction import Decision
from canopy_brain.task_plan import Obstacle
from canopy_brain.task_replanning import Rejection, replan

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
else:
    from test_general_act import GeneralActFixture, button, refused, sent, verified

GOALS = (
    'Open TextEdit then put "23 amber tiles" in Body then open Finder',
    'TextEdit खोलो फिर Body में "23 amber tiles" लिखो फिर Finder खोलो',
    'TextEdit kholo phir Body mein "23 amber tiles" likho phir Finder kholo',
)


class AmberTests(GeneralActFixture):
    async def amber(self, goal, *, candidate="31 amber tiles", reject=True, first='type "23 amber tiles"',
                    after=None, constraints=True, result=None, preview=None):
        self.s.scan_status = "complete"
        self.s.scope_id = "1" * 36
        field = button(42, "Body", "AXTextArea", focused=True, value_preview=preview)
        window = ("com.apple.TextEdit", 51)
        bounds = [["quantity", "23"], ["destination", "Body"]] if constraints else []
        payload = json.dumps([bounds, [
            ["app", "TextEdit", []], ["text", "23 amber tiles", [1]], ["app", "Finder", [2]],
        ]])
        plans = [f"plan 1 {payload} :: open TextEdit", f"node 2 :: {first}"]
        outcomes = [(verified("Foreground app verified"), [field, replace(field, ref=43, label="Other", focused=False)], *window)]
        if reject:
            plans.append(f'node 2 :: ax_set #42 "{candidate}"')
            outcomes.append((result or refused("Moved", retryable=True), after or [field], *window))
            outcomes.append((verified("AX field value matched"), [field], *window))
        else:
            outcomes.append((verified("AX selection replacement matched"), [field], *window))
            plans.append("open Finder")
            outcomes.append((verified("Foreground app verified"), [button()], "com.apple.finder", 52))
        return await self.run_goal([*plans, 'say "Check the field"'], outcomes, goal)

    async def test_unchanged_first_attempt_no_replay(self):
        for goal in GOALS:
            with self.subTest(goal=goal):
                self.setUp()
                task = await self.amber(goal, reject=False)
                self.assertEqual([c["kind"] for c in self.commands], ["open", "type", "open"], task)
                self.assertEqual(self.commands[1]["args"]["text"], "23 amber tiles")
                self.assertEqual(self.commands[-1]["args"]["target"], "Finder")
                self.assertEqual(task["commands_verified"], 3)
                self.assertEqual(task["status"], "handoff")

    async def test_plain_edit_after_planned_open_can_retry_clean_refusal(self):
        field = button(42, "Body", "AXTextArea", focused=True)
        window = ("com.apple.TextEdit", 51)
        payload = json.dumps([[], [["app", "TextEdit", []], ["text", "23 amber tiles", [1]]]])
        edit = 'type "23 amber tiles"'
        task = await self.run_goal(
            [f"plan 1 {payload} :: open TextEdit", edit, edit, 'say "Check the field"'],
            [(verified("Foreground app verified"), [field], *window),
             (refused("Moved", retryable=True), [field], *window),
             (verified("AX selection replacement matched"), [field], *window)],
            'Open TextEdit then put "23 amber tiles" in Body')
        self.assertEqual([c["kind"] for c in self.commands], ["open", "type", "type"], task)
        self.assertEqual(self.commands[1]["args"], self.commands[2]["args"])
        self.assertEqual(task["commands_verified"], 2)
        self.assertIsNone(self.s.pending_effect)

    async def test_no_alternative_without_owner_proof_even_for_same_literal(self):
        for goal in GOALS:
            for literal in ("23 amber tiles", "31 amber tiles"):
                with self.subTest(goal=goal, candidate=literal):
                    self.setUp()
                    task = await self.amber(goal, candidate=literal)
                    self.assertEqual([c["kind"] for c in self.commands], ["open", "type"], task)
                    self.assertEqual(task["commands_verified"], 1)
                    self.assertEqual(task["status"], "blocked")
                    self.assertIsNone(self.s.pending_effect)
                    self.assertEqual(len(self.prompts), 2)
                    self.assertIn("edit was not sent", task["summary"])
                    self.assertNotIn("amber", task["summary"])

    async def test_preview_is_never_blankness_proof(self):
        for preview in ("", "private existing text"):
            with self.subTest(preview=preview):
                self.setUp()
                task = await self.amber(GOALS[0], preview=preview, candidate="23 amber tiles")
                self.assertEqual(task["status"], "blocked")
                self.assertEqual(len(self.prompts), 2)
                self.assertEqual(len(self.permits), 2)
                self.assertNotIn("private existing text", task["summary"])

    async def test_negation_condition_and_missing_constraints(self):
        for goal, negate, condition in zip(GOALS, ("do not ", "मत ", "mat "),
                                           (" if connected", " अगर जुड़े हों", " agar connected ho")):
            for changed in (goal.replace("Body", negate + "Body"), goal + condition, goal):
                with self.subTest(goal=changed):
                    self.setUp()
                    task = await self.amber(changed, constraints=changed != goal)
                    self.assertEqual([c["kind"] for c in self.commands], ["open", "type"], task)
                    self.assertEqual(task["status"], "blocked")

    async def test_no_replay_on_uncertain_delivery_or_denial(self):
        for outcome in (sent(), refused(), dict(refused(retryable=True), dispatch_certainty="possibly_sent")):
            with self.subTest(outcome=outcome):
                self.setUp()
                task = await self.amber(GOALS[0], result=outcome)
                self.assertEqual([c["kind"] for c in self.commands], ["open", "type"], task)
                self.assertNotEqual(task["status"], "completed")

    async def test_stop_after_rescan_prevents_replanning(self):
        original = self.s.desktop.send

        async def stop_after_rejection(raw):
            await original(raw)
            if len(self.commands) == 2:
                self.s.stopped = True

        self.s.desktop.send = stop_after_rejection
        task = await self.amber(GOALS[0])
        self.assertEqual(task["status"], "stopped")
        self.assertEqual(len(self.permits), 2)

    async def test_only_bound_rejection_survives_rescan_and_never_implies_blankness(self):
        goal = 'Open TextEdit, create a new blank document, and type "23 amber tiles"'
        payload = json.dumps([[["quantity", "23"]], [
            ["app", "TextEdit", []], ["document", "create a new blank document", [1]],
            ["text", "23 amber tiles", [2]],
        ]])
        for before, after, preview in ((42, 42, None), (43, 42, None), (42, 42, "existing")):
            with self.subTest(before=before, preview=preview):
                self.setUp()
                self.s.scan_status = "complete"
                self.s.scope_id = "1" * 36
                field = button(before, "", "AXTextArea", focused=True)
                app = "com.apple.TextEdit"
                captured = []
                capture = Rejection.capture

                def record(*args):
                    captured.append((args[1], capture(*args)))
                    return captured[-1]

                with patch.object(Rejection, "capture", side_effect=record):
                    task = await self.run_goal(
                        [f"plan 1 {payload} :: open TextEdit", "node 2 :: new_document",
                         f'node 3 :: ax_set #{before} "23 amber tiles"',
                         'node 3 :: type "23 amber tiles"', 'node 3 :: ax_set #42 "23 amber tiles"'],
                        [(verified("Foreground app verified"), [button(1)], app, 50),
                         (verified("AX verified a new focused blank unsaved TextEdit document"), [field], app, 51),
                         (refused("Moved", retryable=True), [replace(field, ref=after, value_preview=preview)], app, 51)], goal)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual([c["kind"] for c in self.commands], ["open", "new_document", "ax_set"])
                self.assertEqual(task["commands_verified"], 2)
                self.assertEqual(self.prompts[-1]["task_plan"]["ready"], [3])
                if before != after or preview:
                    self.assertFalse(captured)
                    continue
                (plan, rejection), = captured
                self.assertEqual(rejection.task_id, task["task_id"])
                self.assertEqual(rejection.step.cmd_id, self.commands[-1]["cmd_id"])
                self.assertEqual(rejection.step.depends_on, (self.commands[1]["cmd_id"],))
                self.assertEqual(rejection.step.plan_revision, 1)
                self.assertIsNone(rejection.step.receipt)
                self.assertNotIn("amber", repr(rejection))

                # The native observation does not expose blankness. Exercise
                # both owner answers independently of the production caller.
                rejected = replace(plan, obstacle=Obstacle.REJECTED)
                for blank, value, decision in (
                    (False, "23 amber tiles", Decision.CLARIFY),
                    (True, "31 amber tiles", Decision.UNSUPPORTED),
                    (True, "23 amber tiles", Decision.RECHECK),
                ):
                    advice = replan(
                        task["task_id"], rejected, rejection, outstanding=(), receipt_count=2,
                        context=CompositionContext(initial_app="TextEdit", initial_facts={Fact.WINDOW, Fact.FOCUSED}),
                        available=frozenset({K.TYPE}), target=field, same_blank_field=blank,
                        candidates=((parse_command(f'type "{value}"'),),),
                    )
                    self.assertEqual(advice.decision, decision)
                    self.assertEqual(advice.route, (K.TYPE,) if decision == Decision.RECHECK else ())
                    self.assertEqual(rejected.ready, (3,))
                    self.assertEqual(len(self.permits), 3)

    async def test_unstructured_new_document_does_not_retry_in_general_act(self):
        goal = 'Open TextEdit, create a new blank document, and type "23 amber tiles"'
        field = button(42, "", "AXTextArea", focused=True)
        app = "com.apple.TextEdit"
        commands = ('type "23 amber tiles"', 'ax_set #42 "23 amber tiles"')
        for first, alternative in (commands, commands[::-1]):
            with self.subTest(first=first):
                self.setUp()
                task = await self.run_goal(
                    ["open TextEdit", "new_document", first, alternative],
                    [(verified("Foreground app verified"), [button(1)], app, 50),
                     (verified("AX verified a new focused blank unsaved TextEdit document"), [field], app, 51),
                     (refused("Moved", retryable=True), [field], app, 51)], goal)
                self.assertEqual(task["status"], "blocked", task)
                self.assertIn("blank", task["summary"])
                self.assertEqual(task["commands_verified"], 2)
                self.assertEqual(len(self.prompts), 3)
                self.assertEqual(len(self.permits), 3)
                self.assertEqual(self.commands[-1]["args"]["expect"], "new_document")
                self.assertIsNone(self.s.pending_effect)
