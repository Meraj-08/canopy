"""Only the scripted desktop may receive these commands."""
from unittest.mock import AsyncMock, patch

if __package__:
    from .test_general_act import GeneralActFixture, button, sent, verified, refused
else:
    from test_general_act import GeneralActFixture, button, sent, verified, refused

from canopy_brain.instant import direct_request

MOVED = verified("AX scrollbar moved in requested direction")
END = refused("Already at the scroll boundary")
SCROLL = "scroll 640 400 0 -420"


def page(n, label="Load more"):
    return [button(i + 10, f"Item {i}", "AXStaticText") for i in range(n)] + [button(n + 1, label)]


class DirectTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scan_status = "complete"
        self.s.update_elements(page(0))

    async def direct(self, goal, outcomes):
        task = await self.run_goal([], outcomes, goal)
        self.assertFalse(self.prompts)
        self.assertEqual(len(self.permits), len({p["permit_id"] for p in self.permits}))
        return task

    def test_languages_and_constraints(self):
        for text in ('"Load more" dabao', '"Load more" दबाओ', 'press “Load more”'):
            self.assertEqual(direct_request(text).label, "Load more")
        self.assertIsNone(direct_request('press "Send" then press "Send"'))
        for goal in ('press "Send" 2 times?', 'keep scrolling if online', 'press "Send" 2 times then wait'):
            self.assertIsNone(direct_request(goal), goal)

    async def test_five_distinct_fresh_permits(self):
        task = await self.direct("Press Load more 5 times", [(sent(), page(i)) for i in range(1, 6)])
        self.assertEqual([c["element"] for c in self.commands], [1, 2, 3, 4, 5])
        self.assertEqual(task["status"], "dispatched")
        self.assertIn("Pressed 5 of 5", task["summary"])
        self.assertEqual(task["commands_verified"], 0)
        self.assertTrue(all(c["args"].get("review") == "required" for c in self.commands[1:]))

    async def test_send_asks_each_time_decline_stops(self):
        self.s.update_elements(page(0, "Send"))
        task = await self.direct('press "Send" 3 times', [(sent(), page(1, "Send")), (refused(), [])])
        self.assertEqual(task["status"], "failed")
        self.assertEqual([c["args"].get("review") for c in self.commands], ["required", "required"])

    async def test_stop_when_gone_or_unchanged(self):
        for result, controls, message in [(sent(), [], "button is gone"), (sent(False), page(2), "No change"),
                                          (sent(), page(0), "No change"),
                                          (sent(), page(0) + [button(8, "10:02")], "No change")]:
            self.setUp()
            task = await self.direct('press "Load more" 5 times', [(result, controls)])
            self.assertIn(message, task["summary"])
            self.assertEqual(len(self.commands), 1)

    async def test_ambiguous_incomplete_and_bad_count(self):
        for count, scan, controls in [(21, "complete", page(0)), (0, "complete", page(0)),
                                      (2, "truncated", page(0)), (2, "complete", page(0) + [button(9, "Load more")])]:
            self.setUp()
            self.s.scan_status = scan
            self.s.update_elements(controls)
            await self.direct(f'press "Load more" {count} times', [])
            self.assertFalse(self.commands)

    async def test_stop_and_dialog(self):
        for stop in (True, False):
            self.setUp()
            original = self.native

            async def interrupt(raw):
                await original(raw)
                if stop:
                    self.s.stop_all()
                else:
                    self.s.transient_layer = "dialog"

            self.s.desktop.send = interrupt
            task = await self.direct('press "Load more" 5 times', [(sent(), page(1))])
            self.assertEqual(task["status"], "stopped" if stop else "stale")
            self.assertEqual(len(self.commands), 1)

    async def test_scroll_end_cap_and_wrong_proof(self):
        for outcomes, expected in [([(MOVED, [])] * 3 + [(END, [])], "Reached the end."),
                                   ([(MOVED, [])] * 30, "Stopped after 30"),
                                   ([(verified(), [])], "Could not verify")]:
            self.setUp()
            task = await self.direct("scroll to the bottom", outcomes)
            self.assertIn(expected, task["summary"])
            self.assertEqual(len(self.commands), len(outcomes))

    async def test_private_direct_request_never_starts(self):
        self.s.router.stream_plan = AsyncMock()
        with patch("canopy_brain.server.direct_request") as direct:
            outcome = await self.s.run_task('press "PIN 4821"')
            self.assertEqual(outcome, self.s.private_request_stop())
            direct.assert_not_called()
        self.assertFalse(self.commands or self.s.tasks)
        self.s.router.stream_plan.assert_not_called()

    async def test_private_direct_feedback_stops_repeats_without_echo(self):
        for response in (sent(text="PIN 4821"), refused("PIN 4821")):
            self.setUp()
            self.outcomes = [(response, page(1)), (sent(), page(2))]
            outcome = await self.s.run_task("Press Load more 2 times")
            self.assertNotIn("4821", str(outcome))
            self.assertIn("Private feedback withheld", outcome["task"]["summary"])
            if response["ok"]:
                self.assertEqual(outcome["task"]["status"], "dispatched")
            self.assertEqual(len(self.commands), 1)
            self.assertEqual(outcome["task"]["commands_verified"], 0)

    async def test_private_feedback_crossing_clip_boundary(self):
        prefix = "4111 1111"
        def crossing(limit):
            return "x" * (limit - len(prefix) - 1) + " " + prefix + " 1111 1111"

        for response in (sent(text=crossing(500)), verified(crossing(500)), refused(crossing(300), True)):
            with self.subTest(certainty=response["dispatch_certainty"]):
                self.setUp()
                self.outcomes = [(response, page(1)), (sent(), page(2))]
                outcome = await self.s.run_task("Press Load more 2 times")
                self.assertEqual(len(self.commands), 1)
                self.assertNotIn(prefix, str(outcome))
                self.assertEqual(outcome["task"]["commands_verified"], 0)
                self.assertEqual(outcome["results"][0]["dispatch_certainty"], response["dispatch_certainty"])
                self.assertFalse(outcome["results"][0].get("retryable"))
                self.assertIn("Private feedback withheld", outcome["task"]["summary"])

    async def test_public_feedback_still_clips_and_preserves_retry(self):
        for response, key, limit in ((verified("x" * 501), "evidence", 500),
                                     (refused("x" * 301, True), "reason", 300)):
            self.outcomes = [(response, page(1))]
            result = await self.s.desktop.execute({"cmd_id": "public", "kind": "inspect"}, {})
            self.assertEqual(result[key], "x" * limit)
            self.assertEqual(result["ok"], response["ok"])
            if not result["ok"]:
                self.assertTrue(result["retryable"])

    async def test_contradictory_placement_cannot_claim_a_settled_inverse(self):
        self.outcomes = [(dict(refused(retryable=True), partial_change=True), page(1))]
        result = await self.s.desktop.execute({"cmd_id": "partial", "kind": "move_window"}, {})
        self.assertEqual(result["status"], "unverified")
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertFalse(result["retryable"])
        self.assertNotIn("partial_change", result)
        self.assertEqual(self.s.desktop.unresolved_command, "partial")

    async def test_private_partial_placement_preserves_uncertainty(self):
        message = "x" * 290 + " 4111 1111 1111 1111"
        self.outcomes = [(dict(refused(message), partial_change=True, dispatch_certainty="possibly_sent"), page(1))]
        result = await self.s.desktop.execute({"cmd_id": "partial", "kind": "move_window"}, {})
        self.assertTrue(result["partial_change"])
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertFalse(result["retryable"])
        self.assertNotIn("4111", str(result))

    async def test_no_model_call_even_with_remote_decider(self):
        from canopy_brain.decision_adapters import DecisionConfig
        from canopy_brain.decider import DecisionEngine, direct_only
        self.s.decider = DecisionEngine(DecisionConfig("structured:vllm:test", allow_text=True),
                                        budget=self.s.budget, egress=self.s.router.egress)
        with patch("canopy_brain.decider.ask", new_callable=AsyncMock) as remote:
            await self.direct('press "Load more"', [(sent(), page(1))])
            remote.assert_not_called()
        self.assertFalse(direct_only.get())
        self.assertEqual(self.commands[0]["args"]["review"], "required")

class DirectAdmission(GeneralActFixture):
    def configure(self, providers):
        from canopy_brain.dispatch import DesktopDispatch
        from canopy_brain.protocol import ExecutionMode
        from canopy_brain.server import BrainSession
        self.setUp()
        self.s = BrainSession(providers=providers, mode=ExecutionMode.DRIVE, drive_consent=True)
        self.s.active_app = "com.apple.finder"
        self.s.scan_status = "complete"
        self.s.update_elements(page(0))
        self.s.desktop = DesktopDispatch(self.s.session_id, self.native, 5)
        self.s.enable_general_act()
        self.s.router.stream_plan = AsyncMock(side_effect=AssertionError("unexpected planner"))

    async def test_no_desktop_stop_secure_scope_and_pending(self):
        for case in ("desktop", "stop", "secure", "consent", "scope", "pending", "takeover"):
            self.configure([])
            if case == "desktop":
                self.s.desktop = None
            elif case == "stop":
                self.s.stop_all()
            elif case == "secure":
                self.s.update_elements([button(1, "Load more"), button(2, secure=True)])
            elif case == "consent":
                self.s.safety.drive_consent = False
            elif case == "scope":
                self.s.scope_revoked = True
            elif case == "pending":
                self.s.pending_effect = object()
            else:
                self.s.invalidate_observation()
            out = await self.s.run_task('press "Load more" 2 times')
            self.assertNotIn("provider_error", out, case)
            self.assertFalse(self.commands, case)
            self.assertEqual(self.s.budget.calls, 0)

    async def test_disconnected_send_asks_and_never_falls_through(self):
        self.configure([])
        self.s.update_elements(page(0, "Send"))
        self.outcomes = [(sent(), page(1, "Send")), (refused(), [])]
        out = await self.s.run_task('press "Send" 4 times')
        self.assertEqual(out["task"]["status"], "failed")
        self.assertEqual([c["args"]["review"] for c in self.commands], ["required", "required"])
        self.s.router.stream_plan.assert_not_awaited()
