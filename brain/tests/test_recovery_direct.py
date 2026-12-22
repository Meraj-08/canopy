"""Only the scripted desktop may receive these commands."""
from unittest.mock import AsyncMock, patch

if __package__:
    from .test_general_act import GeneralActFixture, button, sent, verified, refused
else:
    from test_general_act import GeneralActFixture, button, sent, verified, refused

from canopy_brain.instant import direct_request, match_instant_command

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

    def test_languages_and_app_chain(self):
        for text in ('"Load more" dabao', '"Load more" दबाओ', 'press “Load more”'):
            self.assertEqual(direct_request(text).label, "Load more")
        self.assertIsNone(direct_request('press "Send" then press "Send"'))
        self.assertEqual([c.args["target"] for c in match_instant_command("open Notes then Calendar").commands],
                         ["Notes", "Calendar"])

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

    async def test_planner_scroll_requires_new_content_and_directional_proof(self):
        for first, controls, expected in [(MOVED, page(1), 2), (MOVED, page(0), 1), (verified(), page(1), 1)]:
            self.setUp()
            task = await self.run_goal([SCROLL, SCROLL, 'say "Check page"'],
                                       [(first, controls), (MOVED, page(2))], "Read the page")
            self.assertEqual(len(self.commands), expected, task)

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

    def test_installed_app_names_preserve_spelling(self):
        for goal, name in [('open "Visual Studio Code"', "Visual Studio Code"),
                           ("Zéd kholo", "Zéd"), ("चित्र खोलो", "चित्र")]:
            match = match_instant_command(goal)
            self.assertEqual(match.intent, "open_app")
            self.assertEqual(match.commands[0].args, {"target": name})

    def test_display_name_is_not_a_path_or_compound_goal(self):
        from canopy_brain.instant import installed_app_name
        for value in ("/Applications/Mail.app", "file:///somewhere", "example.com", "Foo --help",
                      "some.dmg", "App; exit", "Sample\nopen Notes", "a new blank document",
                      "Mail then type Hello", "Safari and send", "localhost", "com.example.App"):
            self.assertIsNone(installed_app_name("open " + value), value)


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

    async def test_direct_and_unrecognized_requests_without_admissible_planner(self):
        from canopy_brain.providers import parse_provider_spec
        from canopy_brain.protocol import ExecutionMode
        for providers, code in [([], "no_model"),
                                ([parse_provider_spec("openai:unknown-model")], "price_unknown"),
                                ([parse_provider_spec("openai:gpt-5")], "model_unavailable")]:
            for goal, outcomes in [
                    ('press "Load more" 2 times', [(sent(), page(1)), (sent(), page(2))]),
                    ("keep scrolling", [(MOVED, []), (END, [])]),
                    ("open Notes", [(verified("Foreground app verified"), [], "com.apple.Notes")]),
                    ("open Zéd", [(verified("Frontmost application verified") | {
                        "open": dict(requested="Zéd", bundle_id="org.example.Zed",
                                     state="opened", came_forward=True)}, [], "org.example.Zed")])]:
                self.configure(providers)
                self.outcomes = outcomes.copy()
                with patch("canopy_brain.server.direct_request", wraps=direct_request) as parse:
                    out = await self.s.run_task(goal)
                if not goal.startswith("open"):
                    parse.assert_called_once_with(goal)
                self.assertEqual(out["route"], "instant", out)
                self.assertEqual(len(self.commands), len(outcomes))
                self.assertEqual(self.s.budget.calls, 0)
                self.assertEqual(self.s.budget.spent_usd, 0)
                self.s.router.stream_plan.assert_not_awaited()
            self.configure(providers)
            for goal in ('Please explain how to press "Load more" 2 times', "keep scrolling if online",
                         'press "Load more" 2 times then wait', 'press "Load more" 2 times?'):
                self.assertEqual((await self.s.run_task(goal))["provider_error"], code)
            self.s.mode = ExecutionMode.BACKGROUND
            self.assertEqual((await self.s.run_task("keep scrolling"))["provider_error"], code)
            self.assertFalse(self.commands)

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
