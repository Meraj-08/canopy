"""No app, capture, model provider or input device is used here."""
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.providers import ProviderSpec
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.recovery import MAX_WAITS, run_live_plan
from canopy_brain.server import BrainSession, TaskRecord


def control(ref, name="Search", **options):
    return AXElement(ref, "AXTextField", name, (1, 2, 3, 4), **options)


class RefreshTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        s = self.session = BrainSession(providers=[ProviderSpec("ollama", "fixture")], mode=ExecutionMode.DRIVE, drive_consent=True)
        s.active_app = "com.apple.TextEdit"
        s.update_elements([control(1)])
        s.desktop = AsyncMock()
        self.actions = []
        self.prompts = []

        async def inspect(command, permit):
            self.assertEqual(permit["target_app"], "com.apple.TextEdit")
            self.assertTrue(command["action_proof"])
            self.actions.append(command)
            s.update_elements([control(8)])
            return dict(ok=True, status="verified", evidence="AX refreshed")
        s.desktop.execute.side_effect = inspect

    async def exercise(self, *plans, **kwargs):
        async def plan(**params):
            self.prompts.append(json.loads(params["prompt"]))
            return "test:planner", plans[len(self.prompts) - 1].splitlines(), 1
        self.session.router.stream_plan = plan
        return await run_live_plan(self.session, TaskRecord("task", "test"), "Find a field", {}, **kwargs)

    async def test_loading_refresh_discards_suffix_and_replans(self):
        result = await self.exercise("wait 50\nfocus #1", "focus #8", "done ok", "complete")
        self.assertEqual([a["kind"] for a in self.actions], ["inspect", "focus"])
        self.assertEqual(self.actions[0]["args"], {"app": "com.apple.TextEdit"})
        self.assertEqual(self.prompts[1]["controls"][0]["ref"], 8)
        self.assertEqual([r["action"] for r in self.prompts[-1]["receipts"]], ["focus"])
        self.assertEqual(result["task"]["status"], "completed")
        self.assertEqual(result["task"]["commands_verified"], 1)
        self.assertEqual(result["turns"], 3)

    async def test_limits_and_budget(self):
        for ms in [0, 49, 1501, 30000]:
            self.prompts.clear()
            result = await self.exercise(f"wait {ms}")
            self.assertEqual(result["task"]["status"], "blocked")
        self.assertFalse(self.actions)
        self.prompts.clear()
        async def expire(event, _):
            event.close()
            raise TimeoutError
        with patch("canopy_brain.recovery.asyncio.wait_for", side_effect=expire) as wait:
            result = await self.exercise(*["wait 1500"] * MAX_WAITS, "wait 50")
        self.assertEqual([a.args[1] for a in wait.await_args_list], [1.5] * MAX_WAITS)
        self.assertEqual([a["kind"] for a in self.actions], ["inspect"] * MAX_WAITS)
        self.assertEqual((result["task"]["status"], result["task"]["summary"]), ("blocked", "Wait limit exceeded"))
        self.assertEqual(result["task"]["commands_verified"], 0)

    async def test_a_change_that_takes_several_waits_is_still_acted_on(self):
        async def later(command, permit):
            self.actions.append(command)
            self.session.update_elements([control(9, "Ready") if len(self.actions) >= 8 else control(8)])
            return dict(ok=True, status="verified", evidence="AX refreshed")
        self.session.desktop.execute.side_effect = later
        result = await self.exercise(*["wait 50"] * 8, "focus #9", 'say "Focused"')
        self.assertEqual([a["kind"] for a in self.actions], ["inspect"] * 8 + ["focus"])
        self.assertEqual(result["task"]["commands_verified"], 1)

    async def test_waiting_does_not_hide_a_stuck_planner(self):
        # Replies that are not waits still count, however many waits come between them.
        plans = [step for _ in range(8) for step in ("wait 50", "focus #99")]
        result = await self.exercise(*plans)
        self.assertEqual(result["task"]["status"], "stale")
        self.assertLess(len(self.prompts), 8)
        self.assertEqual({a["kind"] for a in self.actions}, {"inspect"})

    async def test_wait_is_never_a_receipt(self):
        result = await self.exercise("wait 50", "done success")
        self.assertEqual(result["task"]["status"], "unverified")
        self.assertEqual(result["task"]["commands_verified"], 0)

    async def test_no_observation_no_success(self):
        self.session.desktop.execute.side_effect = None
        self.session.desktop.execute.return_value = dict(ok=True, status="verified", evidence="AX refreshed")
        result = await self.exercise("wait 50")
        self.assertEqual(result["task"]["status"], "unverified")
        self.assertEqual(result["task"]["commands_verified"], 0)

    async def test_stop_target_or_challenge_preempts_refresh(self):
        for status, change in [
            ("stale", lambda: setattr(self.session, "active_app", "com.apple.Notes")),
            ("stale", lambda: self.session.set_mode(ExecutionMode.GUIDE)),
            ("handoff", lambda: self.session.update_elements([control(9, "Verify you are human")])),
            ("stopped", lambda: setattr(self.session, "stopped", True)),
        ]:
            with self.subTest(status=status):
                self.session.active_app = "com.apple.TextEdit"
                self.session.set_mode(ExecutionMode.DRIVE)
                self.session.update_elements([control(1)])
                self.prompts.clear()
                async def wake(event, _):
                    event.close()
                    change()
                with patch("canopy_brain.recovery.asyncio.wait_for", side_effect=wake):
                    result = await self.exercise("wait 500")
                self.assertEqual(result["task"]["status"], status)
                self.assertFalse(self.actions)

    async def test_deadline_interrupts_delay(self):
        result = await self.exercise("wait 500", deadline=.02)
        self.assertEqual(result["task"]["status"], "timeout")
        self.assertFalse(self.actions)

    async def test_challenge_before_planning_suppresses_egress_and_input(self):
        for label in ["Human verification", "Verify you’re a human", "मैं रोबोट नहीं हूँ",
                      "hCaptcha", "Confirm that   you are human", "I'm not a robot"]:
            self.session.update_elements([control(8, label, enabled=False)])
            outcome = await self.exercise("focus #8")
            self.assertEqual(outcome["task"]["status"], "handoff")
        self.assertFalse(self.prompts)
        self.assertFalse(self.actions)

    async def test_no_guessed_hidden_disabled_or_truncated_controls(self):
        # Verify disabled controls are refused even when offered in an untruncated window.
        self.session.update_elements([control(1, secure=True), control(2, enabled=False), control(3)])
        small = await self.exercise("focus #1", "focus #2", "focus #2")
        self.assertEqual(small["task"]["status"], "stale")
        self.assertIn(2, {c["ref"] for c in self.prompts[0]["controls"]})
        self.assertFalse(self.actions)

        # With >160 enabled controls, #163 is truncated and #1/#2 remain refused.
        self.session.update_elements([control(1, secure=True), control(2, enabled=False)]
                                     + [control(i) for i in range(3, 164)])
        self.prompts.clear()
        result = await self.exercise("focus #1", "focus #2", "focus #163")
        self.assertEqual(result["task"]["status"], "stale")
        self.assertNotIn(163, {c["ref"] for c in self.prompts[0]["controls"]})
        self.assertFalse(self.actions)
