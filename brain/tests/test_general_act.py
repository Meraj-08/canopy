"""General Act steps with a scripted planner and desktop. No native input or model calls."""
import asyncio
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.providers import ProviderSpec
from canopy_brain.commands import CommandParseError, CommandStreamGuard, parse_command
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.goal_check import requests_document
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, MediaRequirement, SameLabel
from canopy_brain.recovery import GENERAL_SYSTEM, SYSTEM
from canopy_brain.safety import PermitIssuer, SafetyDecision, SafetyGate
from canopy_brain.server import BrainSession

if __package__:
    from .test_edit_review import ReviewFixture
else:
    from test_edit_review import ReviewFixture

APP = "com.apple.finder"


def button(ref=1, label="Next", role="AXButton", **extra):
    return AXElement(ref, role, label, (1, 2, 3, 4), **extra)


def sent(changed=True, text="Pressed the control once. The app changed. The result is not verified."):
    return dict(ok=True, verified=False, evidence=text, dispatch_certainty="dispatched", change_observed=changed)


def refused(message="You did not approve this step.", retryable=False):
    return dict(ok=False, verified=False, message=message, retryable=retryable, dispatch_certainty="not_sent")


def verified(evidence="AX tab selected"):
    return dict(ok=True, verified=True, evidence=evidence, dispatch_certainty="observed_effect")


class GeneralActFixture(unittest.IsolatedAsyncioTestCase):
    general = True

    def setUp(self):
        self.s = BrainSession(providers=[ProviderSpec("ollama", "fixture")], mode=ExecutionMode.DRIVE, drive_consent=True)
        self.s.active_app = APP
        self.s.update_elements([button()])
        self.commands, self.permits, self.prompts, self.systems = [], [], [], []
        self.outcomes = []
        self.document_goal = False
        self.s.desktop = DesktopDispatch(self.s.session_id, self.native, 5)
        if self.general:
            self.s.enable_general_act()

    async def native(self, raw):
        """Plays the Mac: a fresh observation, then one result."""
        event = Envelope.from_json(raw)
        self.assertEqual(event.type, "action.execute")
        self.commands.append(event.data)
        self.permits.append(event.data["permit"])
        result, controls, *app = self.outcomes.pop(0)
        if app:
            self.s.active_app = app[0]
        if controls is not None:
            generation = None
            if (self.s.active_app == "com.apple.TextEdit" and self.document_goal
                    and event.data["kind"] in ("open", "new_document")):
                self.s.scope_id = str(uuid4())
                self.s.scan_status = "complete"
                generation = self.s.capture_generation + 1
                if event.data["kind"] == "new_document":
                    self.s.pending_effect = self.s.pending_effect.with_creation_scan(self.s.session_id, dict(
                        cmd_id=event.data["cmd_id"], active_app=self.s.active_app, capture_generation=generation,
                        scope_id=self.s.scope_id, window_id=app[1], elements=[el.safe_summary() for el in controls]))
            self.s.update_elements(controls, window_id=app[1] if len(app) > 1 else None,
                                   capture_generation=generation)
        data = {"cmd_id": event.data["cmd_id"], **result}
        self.assertTrue(self.s.desktop.receive(Envelope("action.result", data, session=self.s.session_id)))

    async def run_goal(self, plans, outcomes, goal="Go forward two pages"):
        self.document_goal = requests_document(goal)
        self.outcomes = list(outcomes)
        plans = [[p] if isinstance(p, str) else p for p in plans]

        async def plan(**kw):
            self.systems.append(kw["system"])
            self.prompts.append(json.loads(kw["prompt"]))
            return "local:fixture", plans.pop(0), 1.0

        self.s.router.stream_plan = plan
        return (await self.s.run_task(goal))["task"]


class GeneralPlanTests(GeneralActFixture):
    async def test_dispatched_step_continues_from_a_fresh_observation_and_ends_honestly(self):
        task = await self.run_goal(
            ["ax_press #1", "ax_press #2", 'done "finished"'],
            [(sent(), [button(2, "Bold")]), (sent(changed=False), [button(3, "Bold")])])
        self.assertEqual([c["element"] for c in self.commands], [1, 2])
        self.assertEqual(self.prompts[1]["controls"][0]["ref"], 2)
        self.assertEqual(self.prompts[1]["feedback"][-1]["status"], "dispatched")
        self.assertEqual(task["status"], "dispatched")
        self.assertEqual(task["commands_verified"], 0)
        self.assertIn("Sent 2 steps", task["summary"])
        self.assertIsNone(self.s.pending_effect)
        self.assertNotIn("verified", json.dumps([p["feedback"] for p in self.prompts]).replace("not verified", ""))

    async def test_production_manipulation_planner_to_signed_native_message(self):
        rows = [
            ("Move the pointer to the custom swatch", 'visual_act move 80 100 "Custom swatch"'),
            ("Click the custom swatch", 'visual_act click 80 100 "Custom swatch"'),
            ("Double-click the custom swatch", 'visual_act double 80 100 "Custom swatch"'),
            ("Triple-click the custom swatch", 'visual_act triple 80 100 "Custom swatch"'),
            ("Right-click the swatch with Shift", 'visual_act right 80 100 "Custom swatch" mod=shift'),
            ("Middle-click the swatch", 'visual_act middle 80 100 "Custom swatch"'),
            ("Click the custom swatch on display 2", 'visual_act click 80 100 "Custom swatch" display="display 2"'),
            ("Click the swatch at desktop point -410, 100 on display 1",
             'visual_act click -410 100 "Custom swatch" display="display 1" coords=ax'),
            ("Click the swatch at local point 90, 100 on display 1",
             'visual_act click 90 100 "Custom swatch" display="display 1" coords=display_local'),
            ("Click the swatch at 18% across and 25% down on display 1",
             'visual_act click 1800 2500 "Custom swatch" display="display 1" coords=normalized'),
            ("Click the swatch at physical pixels 180, 200 on display 1",
             'visual_act click 180 200 "Custom swatch" display="display 1" coords=backing_pixel'),
            ("Drag the custom swatch with Shift", 'visual_act drag 80 100 230 240 "Custom swatch" mod=shift'),
            ("Scroll with Command over the custom swatch", 'visual_act scroll 80 100 0 120 "Custom swatch" mod=cmd'),
            ("Draw a short stroke on the canvas", "canvas draw 80 100 100 125 230 240"),
            # The two drawing commands from the paired benchmark, which the brain used to refuse.
            ("Draw a triangle on the canvas.", "canvas draw 220 480 370 230 520 480 220 480"),
            ("Draw a zigzag on the canvas.", "canvas draw 100 340 220 240 340 380 460 240"),
            ("Write Hello नमस्ते on the canvas", 'canvas handwriting 80 100 380 240 "Hello नमस्ते"'),
            ("Pan the canvas with Space", "canvas pan 80 100 230 240 space"),
            ("Pan the canvas with middle drag", "canvas pan 80 100 230 240 middle"),
            ("Pan the canvas with wheel scroll", "canvas pan 80 100 230 240 scroll"),
            ("Zoom the canvas about its center", "canvas zoom 80 100 100 mod=cmd"),
            ("Resize the canvas selection", "canvas resize 80 100 230 240 mod=shift"),
            ("Marquee select the canvas objects", "canvas marquee 80 100 230 240"),
            ("Focus the Finder window on display 2", 'display_focus "display 2" "Finder"'),
            ("Drag into the other Finder window and check New Item", 'cross_drag -410 100 90 150 Finder Finder expect="New Item"'),
            ("Drag from Finder to Notes and check New Item", 'cross_drag -410 100 90 150 Finder Notes expect="New Item" mod=alt'),
            ("Open https://example.com/", 'open_url "https://example.com/"'),
            ("Open the folder ~/Documents/Projects", 'open_folder "~/Documents/Projects"'),
        ]
        for goal, plan in rows:
            with self.subTest(goal=goal):
                self.setUp()
                cmd = parse_command(plan)
                if cmd.kind.value in {"canvas", "visual_act"}:
                    self.s.media_requirement = MediaRequirement.IMAGE_REQUIRED
                    self.s.screen_authorized = True
                    self.s.bound_window_id = 51
                    self.s.bound_display_id = 101
                    self.s.bound_display_scale = 2.0
                    self.s.capture_generation = 1
                    self.s.latest_frame_seq = 1
                    self.s.latest_frame_jpeg = b"fixture"
                    self.s.frame_observation = self.s.observation_id
                if cmd.kind.value in {"display_focus", "cross_drag"}:
                    native = verified("The expected new label appeared in the destination window." if cmd.kind.value == "cross_drag"
                                      else "Focused the window on the requested display.")
                else:
                    native = sent(changed=False)
                task = await self.run_goal([plan, 'say "Check the app"'], [(native, [button()])], goal)
                self.assertEqual(len(self.commands), 1, task)
                wire = self.commands[0]
                self.assertIn(cmd.kind.value, self.systems[0])
                self.assertEqual(wire["kind"], cmd.kind.value)
                self.assertEqual({k: v for k, v in wire["args"].items() if k != "review"}, cmd.args)
                if cmd.kind.value == "visual_act":
                    self.assertEqual(wire["args"]["review"], "required")
                self.assertEqual(len(wire["action_proof"]), 64)

    async def test_canvas_drawing_without_a_matched_image_or_general_access_is_never_sent(self):
        for plan in ("canvas draw 220 480 370 230 520 480 220 480", 'canvas handwriting 80 100 380 240 "Hello"'):
            for general in (True, False):
                with self.subTest(plan=plan, general=general):
                    self.setUp()
                    self.s.general_act = general and self.s.general_act
                    task = await self.run_goal([plan], [], "Draw on the canvas")
                    self.assertEqual(task["status"], "blocked", task)
                    self.assertEqual(self.commands, [])

    def test_handwriting_is_bounded_and_always_asks(self):
        cmd = parse_command('canvas handwriting 380 240 80 100 "Hi 👩\u200d💻"')
        self.assertEqual(cmd.args, {"canvas_op": "handwriting", "x": 80, "y": 100, "dx": 380, "dy": 240,
                                    "value": "Hi 👩\u200d💻"})
        for bad in ('1 2 3', '0 0 10 200 "Hi"', '0 0 200 200 "  "', f'0 0 200 200 "{"x" * 201}"',
                    '0 0 200 200 "Hi" mod=cmd', '0 0 200 200 "a\u202eb"'):
            with self.subTest(bad=bad), self.assertRaises(CommandParseError):
                parse_command("canvas handwriting " + bad)
        gate = SafetyGate(general=True, drive_consent=True, target_app=APP)
        def decide(command, **kw):
            return gate.evaluate(command, mode=kw.pop("mode", ExecutionMode.DRIVE), active_app=APP, **kw).decision
        self.assertEqual(decide(cmd), SafetyDecision.CONFIRM)
        self.assertEqual(decide(cmd, mode=ExecutionMode.GUIDE), SafetyDecision.DENY)
        self.assertEqual(decide(cmd, elements={1: button(secure=True)}), SafetyDecision.DENY)
        cmd.args["value"] = ""
        self.assertEqual(decide(cmd), SafetyDecision.DENY)

    async def test_manipulation_open_and_cross_app_drop_can_hand_back_without_rebinding(self):
        drop_proof = "The expected new label appeared in the destination window."
        for line, goal, outcome, status in (
            ('open_url "https://example.com/"', "Open https://example.com/",
             sent(changed=False, text="macOS accepted the approved open request."), "dispatched"),
            ('cross_drag -410 100 90 150 Finder Notes expect="New Item"',
             "Drag from Finder to Notes and check New Item", verified(drop_proof), "handoff"),
        ):
            with self.subTest(line=line):
                self.setUp()
                self.s.tracked_observations = True
                task = await self.run_goal([line], [(outcome, None)], goal)
                self.assertEqual(task["status"], status, task)
                self.assertEqual(len(self.commands), 1)
                self.assertIsNone(self.s.pending_effect)
                self.assertEqual(self.s.active_app, APP)

    async def test_approved_send_redrawn_after_window_change(self):
        self.s.update_elements([button(1, "Send")], window_id=1)
        task = await self.run_goal(["ax_press #1", "ax_press #2", "ax_press #2"],
                                   [(dict(sent(), approved=True), [button(2, "Send")], APP, 2)])
        self.assertEqual([c["element"] for c in self.commands], [1])
        self.assertEqual(len(self.permits), 1)
        self.assertEqual(task["status"], "dispatched")
        self.assertIn("already ran", self.prompts[-1]["feedback"][-1]["evidence"])

    async def test_same_reference_after_relabel_still_needs_review(self):
        changed = [button(1, "Continue")]
        await self.run_goal(["ax_press #1"] * 3, [(sent(changed=False), changed), (refused(), changed)])
        self.assertEqual([c["args"].get("review") for c in self.commands], [None, "required"])

    async def test_press_in_an_app_that_has_not_reacted_yet_is_never_silently_repeated(self):
        # A small change at once, such as a focus ring, while the real result is still to come.
        old = [button(2, focused=True)]
        task = await self.run_goal(["ax_press #1"] + ["ax_press #2"] * 2, [(sent(), old)], goal="Go to the next page")
        self.assertEqual(len(self.commands), 1)
        self.assertIn("already ran", self.prompts[-1]["feedback"][-1]["evidence"])
        self.assertEqual((task["status"], task["commands_verified"]), ("dispatched", 0))

    async def test_unproven_press_stays_blocked_after_an_observed_change(self):
        same = [button()]
        task = await self.run_goal(["ax_press #1"] * 3 + ['done "ok"'],
                                   [(sent(), same)])
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(len(self.permits), 1)
        self.assertEqual(task["status"], "dispatched")
        self.assertIn("already ran", self.prompts[-1]["feedback"][-1]["evidence"])

    async def test_clock_change_cannot_reopen_press_even_on_insistence(self):
        self.s.update_elements([button(), button(2, "10:01", "AXStaticText")])
        task = await self.run_goal(["ax_press #1"] * 3,
                                   [(sent(), [button(), button(2, "10:02", "AXStaticText")])],
                                   'press "Next" then press "Next"')
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(task["status"], "dispatched")

    async def test_same_press_repeats_only_after_an_observed_change(self):
        changed = [button(focused=True)]
        task = await self.run_goal(["ax_press #1"] * 4 + ['done "ok"'],
                                   [(sent(), changed), (sent(changed=False), changed), (refused(), changed)],
                                   'press "Next" then press "Next"')
        self.assertEqual([c["args"] for c in self.commands], [{}, {}, {"review": "required"}])
        self.assertEqual(len({p["permit_id"] for p in self.permits}), 3)
        self.assertIn("already ran", self.prompts[-1]["feedback"][-1]["evidence"])
        self.assertEqual(task["status"], "failed")  # Declined.

    async def test_unshared_prompt_omits_row_text_and_content_names(self):
        self.s.update_elements([button(1, "Open", same_label=SameLabel(1, 2, "Private subject", True)),
            button(2, "Search", "AXTextField")] + [button(i, "Private title", role)
            for i, role in enumerate(["AXTab", "AXLink", "AXMenuItem", "AXUnknown"], 3)])
        await self.run_goal(['say "stop"'], [])
        self.assertNotIn("Private", json.dumps(self.prompts[0]))
        self.assertNotIn("in", self.prompts[0]["controls"][0])
        self.assertEqual([c["label"] for c in self.prompts[0]["controls"]], ["Open", "Search", "", "", "", ""])

    async def test_cross_frame_twins_ask_without_exposing_urls(self):
        self.s.local_only = True

        def twin(index):
            same = SameLabel.from_wire(dict(position=index, count=2, distinct=True, across_frames=True,
                                            context="https://pay.test/login?private=1"))
            return button(index, "Next", ambiguous=True, same_label=same)
        self.s.update_elements([twin(1), twin(2)])
        await self.run_goal(['say "Which Next button, first or second?"'], [], goal="Press Next")
        self.assertFalse(self.commands)
        controls = self.prompts[0]["controls"]
        self.assertEqual(len(controls), 2)
        self.assertTrue(all(c["across_frames"] and not c["distinct"] for c in controls))
        self.assertNotIn("pay.test", json.dumps(self.prompts))
        self.assertIn("across_frames", self.systems[0])

    async def test_planner_sees_position_and_context_and_indistinct_press_is_flagged(self):
        self.s.local_only = True
        def row(ref, distinct, context):
            return button(ref, "Open", ambiguous=True, same_label=SameLabel(ref, 2, context, distinct))
        self.s.update_elements([row(1, True, "Invoice A"), row(2, True, "Invoice B")])
        await self.run_goal(["ax_press #2", 'done "ok"'], [(sent(), [button(3)])])
        self.assertEqual([(c["same_label"], c["in"]) for c in self.prompts[0]["controls"]],
                         [("1 of 2", "Invoice A"), ("2 of 2", "Invoice B")])
        self.assertEqual(self.commands[0]["element"], 2)
        self.assertNotIn("review", self.commands[0]["args"])
        self.setUp()
        self.s.update_elements([row(1, False, None), row(2, False, None)])
        await self.run_goal(["ax_press #2", 'done "ok"'], [(sent(), [button(3)])])
        self.assertEqual(self.commands[0]["args"]["review"], "required")

    async def test_uncertain_or_declined_step_ends_the_task(self):
        for result, status in ((dict(ok=False, verified=False, message="Sent, but nothing visibly changed.",
                                     dispatch_certainty="possibly_sent"), "failed"), (refused(), "failed")):
            with self.subTest(result=result):
                self.setUp()
                task = await self.run_goal(["ax_press #1", "ax_press #1"], [(result, [button()])])
                self.assertEqual(task["status"], status)
                self.assertEqual(len(self.commands), 1)
                self.assertEqual(self.s.pending_effect is None, result["dispatch_certainty"] == "not_sent")

    async def test_missing_observation_or_other_app_never_continues(self):
        for outcome, status in (((sent(), None), "unverified"), ((sent(), [button()], "com.apple.Safari"), "stale")):
            with self.subTest(status=status):
                self.setUp()
                task = await self.run_goal(["ax_press #1", "ax_press #1"], [outcome])
                self.assertEqual(task["status"], status)
                self.assertEqual(len(self.commands), 1)

    async def test_new_window_of_the_same_app_is_followed(self):
        self.s.update_elements([button()], window_id=10)
        task = await self.run_goal(["ax_press #1", 'done "ok"'], [(sent(), [button(7)], APP, 11)])
        self.assertEqual(task["status"], "dispatched")
        self.assertEqual(self.prompts[1]["controls"][0]["ref"], 7)

        self.setUp()
        self.s.update_elements([button()], window_id=10)
        task = await self.run_goal(["ax_press #1"], [(sent(changed=False), [button(7)], APP, 11)])
        self.assertEqual(task["status"], "stale")

    async def test_contradictory_refusal_stops_planner_before_replay(self):
        for claim in (dict(verified=True), dict(change_observed=True), dict(evidence="AX tab selected"),
                      dict(edit_stamp="stale"), dict(app_response_ms=5)):
            with self.subTest(claim=claim):
                self.setUp()
                reply = dict(refused("Control changed", retryable=True), **claim)
                task = await self.run_goal(["ax_press #1", "ax_press #1", 'done "ok"'],
                                           [(reply, [button()]), (sent(), [button()])])
                self.assertEqual(len(self.commands), 1)
                self.assertEqual(task["commands_verified"], 0)
                self.assertEqual(task["status"], "unverified")
                self.assertEqual(self.s.desktop.unresolved_command, self.commands[0]["cmd_id"])

    async def test_unsent_refusal_lets_the_planner_choose_again(self):
        task = await self.run_goal(["ax_press #1", "ax_press #1", 'done "ok"'],
                                   [(refused("Control changed before the action", retryable=True), [button()]),
                                    (sent(), [button()])])
        self.assertEqual(len(self.commands), 2)
        self.assertEqual(task["status"], "dispatched")
        self.assertIn("No input sent", self.prompts[1]["feedback"][-1]["evidence"])

    async def test_only_the_general_planner_gets_general_instructions(self):
        await self.run_goal(["ax_press #1", 'done "ok"'], [(sent(), [button()])])
        self.assertEqual(self.systems[0], GENERAL_SYSTEM)
        self.assertIn("send/delete content", SYSTEM)
        self.assertNotIn("send/delete content", GENERAL_SYSTEM)


class GeneralTextTests(GeneralActFixture):
    FIELD = AXElement(1, "AXTextField", "Send a message", (0, 0, 9, 9), focused=True)

    async def test_reversible_text_needs_no_brain_review_and_keeps_exact_proof(self):
        self.s.update_elements([self.FIELD])
        task = await self.run_goal(
            ['type "please delete the old draft"', 'ax_set #1 "hello"', 'done "ok"'],
            [(verified("AX selection replacement matched"), [self.FIELD]), (sent(), [self.FIELD])],
            goal="Write a reply")
        self.assertEqual([c["kind"] for c in self.commands], ["type", "ax_set"])
        self.assertTrue(all("review" not in c["args"] for c in self.commands))
        self.assertIsNone(self.s.review)
        self.assertEqual(task["commands_verified"], 1)
        self.assertEqual(task["status"], "dispatched")

    async def test_approved_return_after_focus_change_is_a_repeat(self):
        self.s.update_elements([self.FIELD])
        other = [AXElement(2, "AXTextField", "Another", (0, 0, 9, 9), focused=True)]
        await self.run_goal(["press return", "press enter", "press enter"],
                            [(dict(sent(), approved=True), other), (refused(), other)])
        self.assertEqual(len(self.commands), 2)
        self.assertIn("already ran", self.prompts[-1]["feedback"][-1]["evidence"])
        self.assertEqual(self.commands[-1]["args"]["review"], "required")

    async def test_shortcut_replay_blocked_after_change_and_destructive_keys_are_flagged(self):
        self.s.update_elements([self.FIELD])
        await self.run_goal(["press tab", "press tab", "press cmd+w", 'done "ok"'],
                            [(sent(), [self.FIELD])] * 2)
        self.assertEqual([c["args"] for c in self.commands],
                         [{"keys": "tab"}, {"keys": "cmd+w", "review": "required"}])

    async def test_same_words_are_never_typed_twice(self):
        self.s.update_elements([self.FIELD])
        await self.run_goal(['type "hello"'] * 2 + ['done "ok"'], [(sent(), [self.FIELD])])
        self.assertEqual(len(self.commands), 1)
        # Insisting reaches the user as a question, never the field directly.
        self.setUp()
        self.s.update_elements([self.FIELD])
        await self.run_goal(['type "hello"'] * 3, [(sent(), [self.FIELD]), (refused(), [self.FIELD])])
        self.assertEqual([c["args"].get("review") for c in self.commands], [None, "required"])

    async def test_redrawn_field_does_not_repeat_verified_text(self):
        def field(ref):
            return AXElement(ref, "AXTextField", "Draft", (0, 0, 9, 9), focused=True)
        self.s.update_elements([field(1)])
        await self.run_goal(['type "hello"'] * 3,
                            [(verified("AX selection replacement matched"), [field(2)]), (refused(), [field(2)])])
        self.assertEqual([c["args"].get("review") for c in self.commands], [None, "required"])

    async def test_same_words_in_another_field_are_a_new_input(self):
        def fields(focused):
            return [AXElement(n, "AXTextField", f"Line {n}", (0, 0, 9, 9), focused=n == focused) for n in (1, 2)]
        self.s.update_elements(fields(1))
        await self.run_goal(['type "hello"', "ax_press #2", 'type "hello"', 'done "ok"'],
                            [(sent(), fields(1)), (sent(), fields(2)), (sent(), fields(2))])
        self.assertEqual([c["kind"] for c in self.commands], ["type", "ax_press", "type"])
        self.assertTrue(all("review" not in c["args"] for c in self.commands))

    async def test_secure_focus_and_shell_text_stay_denied(self):
        for line, field in (('type "hello"', AXElement(1, "AXTextField", "Password", (0, 0, 9, 9), focused=True, secure=True)),
                            ('type "sudo rm -rf /"', self.FIELD), ('ax_set #1 "x"', button(secure=True))):
            with self.subTest(line=line):
                self.s.update_elements([field])
                result = await self.s.process_command(parse_command(line), provider_name="local:fixture")
                self.assertEqual(result["status"], "denied")
        self.assertEqual(self.commands, [])


class GeneralSigningTests(GeneralActFixture):
    async def press(self, line, control, outcome=None):
        self.s.update_elements([control])
        self.s.stream_guard.release(parse_command(line))  # Each case is separate intent.
        self.outcomes = [(outcome or sent(), [control])]
        return await self.s.process_command(parse_command(line), provider_name="local:fixture")

    async def test_brain_can_only_raise_the_risk(self):
        await self.press("ax_press #1", button())
        self.assertNotIn("review", self.commands[-1]["args"])
        for label in ("Send", "Delete", "Pay now"):
            await self.press("ax_press #1", button(label=label))
            command = self.commands[-1]
            self.assertEqual(command["args"]["review"], "required")
            permit = command["permit"]
            proof = self.s.permits.action_proof
            issued = type("P", (), {"signature": permit["signature"]})
            self.assertEqual(command["action_proof"], proof(command, issued))
            lowered = {**command, "args": {k: v for k, v in command["args"].items() if k != "review"}}
            self.assertNotEqual(command["action_proof"], proof(lowered, issued))

    async def test_permit_lasts_through_a_native_question_only_for_general_steps(self):
        await self.press("ax_press #1", button())
        self.assertAlmostEqual(self.permits[-1]["expires_at"] - self.permits[-1]["issued_at"], 35, delta=0.1)
        await self.press("focus #1", button(role="AXTextField"), verified("AX focus matched"))
        self.assertAlmostEqual(self.permits[-1]["expires_at"] - self.permits[-1]["issued_at"], 15, delta=0.1)

    async def test_pixel_click_needs_a_matching_window_image(self):
        self.s.update_elements([button()])
        result = await self.s.process_command(parse_command('pixel_click 30 40 "canvas"'), provider_name="local:fixture")
        self.assertEqual((result["status"], result["reason"]), ("blocked", "Matched window image required"))
        self.assertEqual(self.commands, [])

    async def test_secure_ambiguous_and_disabled_controls_stay_denied(self):
        for control in (button(secure=True), button(ambiguous=True), button(enabled=False)):
            result = await self.press("ax_press #1", control)
            self.assertEqual(result["status"], "denied")
        self.assertEqual(self.commands, [])

    async def test_inconsistent_dispatched_claims_are_never_accepted(self):
        for change in (dict(verified=True), dict(change_observed="yes"), dict(change_observed=None),
                       dict(evidence=" "), dict(ok=None)):
            with self.subTest(change=change):
                self.setUp()
                result = await self.press("ax_press #1", button(), {**sent(), **change})
                self.assertFalse(result["ok"])
                self.assertEqual(result["dispatch_certainty"], "possibly_sent")
                self.assertIsNotNone(self.s.pending_effect)

    async def test_dispatched_is_refused_for_kinds_with_exact_proof(self):
        result = await self.press("focus #1", button(role="AXTextField"))
        self.assertEqual((result["ok"], result["status"]), (False, "unverified"))


class OldClientTests(GeneralActFixture):
    general = False

    async def test_missing_capability_denies_unreviewed_menus_and_requires_verification(self):
        task = await self.run_goal(['menu "File" "New Folder"'], [])
        self.assertEqual((task["status"], self.commands), ("denied", []))
        self.assertEqual(self.systems, [SYSTEM])
        for label in ("Send", "Delete"):
            self.setUp()
            self.s.update_elements([button(label=label)])
            result = await self.s.process_command(parse_command("ax_press #1"), provider_name="local:fixture")
            self.assertFalse(result["ok"])
            self.assertEqual(self.commands, [])
        self.setUp()
        self.s.update_elements([button()])
        self.outcomes = [(sent(), [button()])]
        result = await self.s.process_command(parse_command("ax_press #1"), provider_name="local:fixture")
        self.assertEqual((result["ok"], result["status"]), (False, "unverified"))


class GeneralConnectionTests(ReviewFixture):
    """The production handshake and socket, with an in-memory transport."""
    options = dict(mode="background", target_app="com.apple.TextEdit",
                   capabilities=["task.started", "capture.invalidation", "act.general.v1"])

    async def test_capability_is_granted_and_an_unproven_step_finishes_as_dispatched(self):
        self.assertTrue(self.session.general_act and self.session.safety.general and self.session.desktop.general)
        control = button(4, "Send").safe_summary()
        self.post("ax.elements", active_app="com.apple.TextEdit", elements=[control])
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["ax_press #4"], 1), ("local:fixture", ['done "sent"'], 1)])
        self.post("input.text.append", text="Press the button in this window")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["args"], {"review": "required"})
        self.post("ax.elements", active_app="com.apple.TextEdit", elements=[control], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], **sent())
        await self.status("dispatched")


class NoGeneralGrantTests(ReviewFixture):
    options = dict(mode="dry-run", capabilities=["task.started", "capture.invalidation", "act.general.v1"])

    async def test_preview_modes_and_old_clients_never_get_it(self):
        self.assertFalse(self.session.general_act or self.session.safety.general)


class GeneralPolicyTests(unittest.TestCase):
    def assess(self, line, *, general=True, mode=ExecutionMode.DRIVE, elements=()):
        gate = SafetyGate(drive_consent=True, general=general)
        return gate.evaluate(parse_command(line), mode=mode, active_app=APP,
                             elements={e.ref: e for e in elements}).decision

    def test_menus(self):
        line = 'menu "File" "New Folder"'
        self.assertEqual(self.assess(line, general=False), SafetyDecision.DENY)
        self.assertEqual(self.assess(line), SafetyDecision.ALLOW)
        self.assertEqual(self.assess('menu "File" "Delete"'), SafetyDecision.CONFIRM)
        self.assertEqual(self.assess(line, mode=ExecutionMode.GUIDE), SafetyDecision.DENY)

    def test_shortcuts(self):
        for line, mode, expected in (
                ("press cmd+f", ExecutionMode.DRIVE, SafetyDecision.ALLOW),
                ("press return", ExecutionMode.DRIVE, SafetyDecision.ALLOW),  # The Mac decides and asks.
                ("press cmd+q", ExecutionMode.DRIVE, SafetyDecision.CONFIRM),
                ("press cmd+f", ExecutionMode.BACKGROUND, SafetyDecision.DENY),
                ("press cmd+a", ExecutionMode.BACKGROUND, SafetyDecision.ALLOW)):
            with self.subTest(line=line, mode=mode):
                self.assertEqual(self.assess(line, mode=mode), expected)
        self.assertEqual(self.assess("press cmd+f", general=False), SafetyDecision.DENY)
        secure = AXElement(1, "AXTextField", "Password", (0, 0, 9, 9), focused=True, secure=True)
        self.assertEqual(self.assess("press return", elements=[secure]), SafetyDecision.DENY)

    def test_pixel_click_is_drive_only_and_always_asked(self):
        line = 'pixel_click 30 40 "Back"'
        self.assertEqual(self.assess(line), SafetyDecision.CONFIRM)
        self.assertEqual(self.assess(line, general=False), SafetyDecision.DENY)
        self.assertEqual(self.assess(line, mode=ExecutionMode.BACKGROUND), SafetyDecision.DENY)
        self.assertEqual(self.assess(line, elements=[button(secure=True)]), SafetyDecision.DENY)
        for bad in ("pixel_click 30 40", "pixel_click -1 40 x", 'pixel_click 1 2 ""', "pixel_click 1 2 x right"):
            with self.subTest(line=bad), self.assertRaises(CommandParseError):
                parse_command(bad)

    def test_same_label_controls_allow_only_a_press_and_ask_when_indistinct(self):
        def twin(distinct, **extra):
            return [button(label="Open", ambiguous=True, same_label=SameLabel(2, 3, "Invoice B", distinct), **extra)]
        self.assertEqual(self.assess("ax_press #1", elements=twin(True)), SafetyDecision.ALLOW)
        self.assertEqual(self.assess("ax_press #1", elements=twin(False)), SafetyDecision.CONFIRM)
        self.assertEqual(self.assess("ax_press #1", elements=twin(True), general=False), SafetyDecision.DENY)
        self.assertEqual(self.assess("ax_press #1", elements=[button(ambiguous=True)]), SafetyDecision.DENY)
        for bad in (dict(secure=True), dict(enabled=False)):
            self.assertEqual(self.assess("ax_press #1", elements=twin(True, **bad)), SafetyDecision.DENY)
        for line in ('ax_set #1 "x"', 'select #1 "x"', "focus #1"):
            with self.subTest(line=line):
                self.assertEqual(self.assess(line, elements=twin(True)), SafetyDecision.DENY)
        # Friendly context never lowers what the label asks for.
        delete = [button(label="Delete", ambiguous=True, same_label=SameLabel(1, 2, "safe, approved", True))]
        self.assertEqual(self.assess("ax_press #1", elements=delete), SafetyDecision.CONFIRM)

    def test_same_label_wire_is_strict(self):
        good = dict(position=1, count=2, context="Row", distinct=True)
        self.assertEqual(SameLabel.from_wire(good), SameLabel(1, 2, "Row", True))
        self.assertEqual(SameLabel.from_wire(dict(count=2, distinct=False)), SameLabel(None, 2, None, False))
        for change in (dict(position=3), dict(position=True), dict(count=1), dict(context="x" * 161),
                       dict(context=4), dict(distinct="true"), dict(distinct=None)):
            with self.subTest(change=change):
                self.assertIsNone(SameLabel.from_wire({**good, **change}))
        self.assertIsNone(SameLabel.from_wire("Row"))

    def test_release_only_forgets_the_same_line(self):
        guard = CommandStreamGuard()
        one, two = parse_command("ax_press #1"), parse_command("ax_press #2")
        self.assertTrue(guard.check(one, 1)[0] and guard.check(two, 1)[0])
        guard.release(one)
        self.assertTrue(guard.check(one, 1.1)[0])
        self.assertFalse(guard.check(two, 1.1)[0])

    def test_proof_without_review_matches_the_older_format(self):
        issuer = PermitIssuer(secret=b"k" * 32)
        permit = issuer.issue(session_id="s", cmd_id="c", target_app=APP, frame_seq=0)
        plain = parse_command("ax_press #1").to_wire("c")
        self.assertNotEqual(issuer.action_proof(plain, permit),
                            issuer.action_proof({**plain, "args": {"review": "required"}}, permit))


if __name__ == "__main__":
    unittest.main()
