"""S24 integration checks with scripted providers and no desktop input."""
import unittest
import json
from unittest.mock import AsyncMock, Mock

from canopy_brain.providers import ProviderSpec
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, SameLabel
from canopy_brain.server import BrainSession
from canopy_brain.routines import Routine, RoutineStep
from canopy_brain.safety import PrivacyShield


CARDS = ("type 4111 1111 1111 1111", "type card 4111 1111 1111 1111 please")


APP = "com.apple.finder"


def button(ref=1, label="Next", role="AXButton", **extra):
    return AXElement(ref, role, label, (1, 2, 3, 4), **extra)


def verified(evidence="AX tab selected"):
    return dict(ok=True, verified=True, evidence=evidence, dispatch_certainty="observed_effect")


class GeneralActFixture(unittest.IsolatedAsyncioTestCase):

    def setUp(self):
        self.s = BrainSession(providers=[ProviderSpec("ollama", "fixture")], mode=ExecutionMode.DRIVE, drive_consent=True)
        self.s.active_app = APP
        self.s.update_elements([button()])
        self.commands, self.permits, self.prompts, self.systems = [], [], [], []
        self.outcomes = []
        self.s.desktop = DesktopDispatch(self.s.session_id, self.native, 5)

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
            self.s.update_elements(controls, window_id=app[1] if len(app) > 1 else None)
        data = {"cmd_id": event.data["cmd_id"], **result}
        self.assertTrue(self.s.desktop.receive(Envelope("action.result", data, session=self.s.session_id)))

    async def run_goal(self, plans, outcomes, goal="Go forward two pages"):
        self.outcomes = list(outcomes)
        plans = [[p] if isinstance(p, str) else p for p in plans]

        async def plan(**kw):
            self.systems.append(kw["system"])
            self.prompts.append(json.loads(kw["prompt"]))
            return "local:fixture", plans.pop(0), 1.0

        self.s.router.stream_plan = plan
        return (await self.s.run_task(goal))["task"]


class RequestStops(GeneralActFixture):
    def watch(self):
        self.s.router.stream_plan = AsyncMock()
        self.s.on_progress = AsyncMock()
        self.s.telemetry = Mock()
        self.s.process_command = AsyncMock()
        self.s.privacy.record_egress = Mock()

    def stopped(self, result):
        self.assertEqual(result["task"], dict(status="blocked", resumable=False,
                                              summary=PrivacyShield.REQUEST_BLOCKED))
        self.assertFalse(self.s.tasks)
        self.assertFalse(self.commands)
        self.assertFalse(self.s.telemetry.mock_calls)
        self.s.privacy.record_egress.assert_not_called()
        self.s.router.stream_plan.assert_not_called()
        self.s.on_progress.assert_not_called()
        self.s.process_command.assert_not_called()

    async def test_stop_before_task_or_routine_lookup(self):
        self.watch()
        self.s.routines.get = Mock()
        for text in (*CARDS, "type my password is blue horse 42", "OTP 123456"):
            with self.assertNoLogs(level="DEBUG"):
                self.stopped(await self.s.run_task(text))
                self.stopped(await self.s.run_task("my routine", routine_param=text))
        self.s.routines.get.assert_not_called()

    async def test_routine_substitution(self):
        self.watch()
        self.s.routines.register(Routine("my routine", self.s.active_app, "type {{input}}",
                                        [RoutineStep("type", text="password: {{input}}")]))
        self.stopped(await self.s.run_task("my routine", routine_param="sample"))

    async def test_invoices_are_preserved(self):
        for text in ("open invoice 123456", "type invoice 1234-5678-1234-5678"):
            self.setUp()
            self.s.scan_status = "complete"
            self.s.update_elements([button(1, "Editor", "AXTextArea", focused=True)])
            self.outcomes = [(verified("AX selection replacement matched"), [], self.s.active_app)]
            self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check"'], 0))
            await self.s.run_task(text)
            self.assertEqual(next(iter(self.s.tasks.values())).text, text)
            if text.startswith("type"):
                self.assertEqual(self.commands[0]["args"]["text"], text[5:])


class WindowStops(GeneralActFixture):
    async def test_dispatch_checks_complete_feedback_before_clipping(self):
        self.s.desktop.general = True
        for status, limit in (("verified", 500), ("dispatched", 500), ("failed", 300), ("partial", 300)):
            with self.subTest(status=status):
                text = "x" * (limit - 10) + " 4111 1111 1111 1111"
                response = {
                    "verified": verified(text),
                    "dispatched": dict(ok=True, verified=False, evidence=text, change_observed=True,
                                       dispatch_certainty="dispatched"),
                    "failed": dict(ok=False, verified=False, message=text, retryable=True,
                                   dispatch_certainty="not_sent"),
                    "partial": dict(ok=False, verified=False, message=text, partial_change=True),
                }[status]
                self.outcomes = [(response, [])]
                kind = "move_window" if status == "partial" else "ax_press"
                result = await self.s.desktop.execute(dict(cmd_id=status, kind=kind), {})
                self.assertFalse(result["ok"] or result.get("retryable"))
                self.assertNotIn("4111", str(result))
                self.assertEqual(result["dispatch_certainty"], response.get("dispatch_certainty", "possibly_sent"))
                self.assertEqual(bool(result.get("partial_change")), status == "partial")

    async def test_whole_window_checked_before_egress_or_clipping(self):
        from canopy_brain.recovery import describe
        for controls in (
            [button(2, "PIN 4821")],
            [button(2, "Open", same_label=SameLabel(1, 2, "PIN 4821", True))],
            [button(2, "Your code is", same_label=SameLabel(1, 2, "123456", True))],
            [button(2, "Your code is", same_label=SameLabel(1, 2, "Public", True)), button(3, "123456")],
            [button(i, "Public") for i in range(2, 164)]
            + [button(164, "Open", same_label=SameLabel(1, 2, "OTP 987654", True))],
            [button(2, "Public " * 50 + "password: example")],
            [button(2, "Public"), button(3, "Your code is"), button(4, "123456")],
            [button(2, "123456"), button(3, "आपका कोड")],
            [button(2, "Your code is", value_preview="123456")],
            [button(2, "Pass"), button(3, "word"), button(4, "example")],
            [button(i, "Public") for i in range(2, 164)] + [button(164, "OTP 987654")],
        ):
            for mode in (ExecutionMode.DRIVE, ExecutionMode.DRY_RUN):
                self.setUp()
                self.s.mode = mode
                self.s.update_elements([button(1, "Public context"), *controls])
                self.s.latest_frame_jpeg = b"private frame"
                self.s.frame_observation = self.s.observation_id
                self.s.router.stream_plan = AsyncMock()
                self.s.privacy.record_egress = Mock()
                self.assertIsNone(describe(self.s, [{"evidence": "public"}], "Check my draft"))
                result = await self.s.run_task("Check my draft")
                self.assertEqual(result["task"]["status"], "blocked")
                self.s.router.stream_plan.assert_not_called()
                self.s.privacy.record_egress.assert_not_called()
                self.assertFalse(self.commands)

    def test_safe_duplicate_context_survives(self):
        self.s.local_only = True
        from canopy_brain.recovery import describe
        self.s.update_elements([button(1, "Open", same_label=SameLabel(1, 2, "Invoices", True))])
        control = json.loads(describe(self.s, [], "Check my draft"))["controls"][0]
        self.assertEqual((control["same_label"], control["in"]), ("1 of 2", "Invoices"))

    async def test_bare_label_and_separate_private_memory(self):
        from canopy_brain.recovery import describe
        for label in ("Verification code", "PIN"):
            self.s.update_elements([button(1, label)])
            self.s.memory_text = "Public prefix " * 180 + "password: example"
            prompt = json.loads(describe(self.s, [], "open password settings"))
            self.assertEqual(prompt["controls"][0]["label"], label)
            self.assertEqual(prompt["preferences"], "")
            self.assertEqual(prompt["goal"], "open password settings")
            self.assertIsNone(describe(self.s, [{"evidence": "code 123456"}], "Check"))

    async def test_secret_after_action_stops_before_another_prompt(self):
        task = await self.run_goal(["ax_press #1"], [(verified(), [button(2, "PIN 4821")])], "Check my draft")
        self.assertEqual(task["status"], "blocked")
        self.assertEqual(len(self.prompts), 1)
        self.assertEqual(len(self.commands), 1)

    async def test_sensitive_feedback_does_not_reach_history_or_next_turn(self):
        task = await self.run_goal(["ax_press #1"], [(verified("Public " * 33 + "OTP 987654"), [button(2)])],
                                   "Check my draft")
        self.assertEqual(task["status"], "blocked")
        self.assertNotIn("987654", str(task))
        self.assertEqual(len(self.prompts), 1)

    async def test_generated_secrets_never_written_or_displayed(self):
        for line in ('type "PIN 4821"', 'say "Your code is 123456"'):
            self.setUp()
            self.s.update_elements([button(1, "Editor", "AXTextArea", focused=True)])
            task = await self.run_goal([line], [], "Check my draft")
            self.assertFalse(self.commands)
            self.assertEqual(task["status"], "blocked")
            self.assertNotIn("4821", str(task))
            self.assertNotIn("123456", str(task))

    async def test_decision_and_edit_review_refuse_areas(self):
        from canopy_brain.commands import parse_command
        from canopy_brain.decider import DecisionKind, _projection
        from canopy_brain.review import reviewable_editor
        with self.assertRaises(ValueError):
            _projection(DecisionKind.VERIFY_EVIDENCE, {"expect": "Your code is", "actual": "123456"}, self.s.privacy)
        self.s.update_elements([button(1, "Editor", "AXTextArea", focused=True)])
        self.assertIsNone(reviewable_editor(self.s, parse_command('type "PIN 4821"'), self.s.active_app))

    async def test_private_window_keeps_decision_local_for_one_command(self):
        from canopy_brain.commands import parse_command
        from canopy_brain.decider import DecisionConfig, DecisionEngine, direct_only

        self.s.mode = ExecutionMode.DRY_RUN
        engine = DecisionEngine(DecisionConfig("structured:vllm:fixture/model", allow_text=True))
        decisions = []

        async def decide(kind, context):
            decisions.append((direct_only.get(), await engine.decide(kind, context)))
            return decisions[-1][1]

        self.s.decider.decide = decide
        for control in (button(1, "PIN 4821"),
                        button(1, "Your code is", same_label=SameLabel(1, 2, "123456", True)),
                        button(1, "Public")):
            self.s.update_elements([control])
            await self.s.process_command(parse_command("open Notes"))
            self.assertFalse(direct_only.get())
        self.assertEqual([private for private, _ in decisions], [True, True, False])
        self.assertEqual(decisions[0][1].reason, "direct_command_requires_local_review")
