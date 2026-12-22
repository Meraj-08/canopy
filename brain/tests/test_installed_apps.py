"""Exact launch requests and native receipts, with no real applications."""
import json
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, verified
else:
    from test_general_act import GeneralActFixture, verified

from canopy_brain.protocol import Envelope, ExecutionMode

BUNDLE = "org.example.Zed"


def launch(name="Zéd", state="opened", bundle=BUNDLE, front=True):
    return verified("Frontmost application verified") | {
        "open": dict(requested=name, state=state, bundle_id=bundle, came_forward=front)}


class InstalledApps(GeneralActFixture):
    async def request(self, reply, observed=BUNDLE, text="open Zéd"):
        self.s.router.stream_plan = AsyncMock(side_effect=AssertionError("unexpected planner"))
        self.outcomes = [(reply, [], observed)]
        out = await self.s.run_task(text)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(self.commands[0]["kind"], "open")
        self.assertEqual(out["route"], "instant")
        return out

    async def test_launch_requires_a_matching_fresh_observation(self):
        for state in ("opened", "already_open"):
            self.setUp()
            out = await self.request(launch(state=state), text="Zéd kholo")
            self.assertEqual(out["task"]["status"], "completed", out)
            self.assertEqual(self.commands[0]["args"], {"target": "Zéd"})
            self.assertEqual(self.s.last_app, "Zéd")
        for reply, app in [(launch(name="Different"), BUNDLE), (launch(), "org.example.Other"),
                           (launch(front=False), BUNDLE), (launch(front=1), BUNDLE),
                           (launch(bundle=""), BUNDLE), (verified(), BUNDLE)]:
            self.setUp()
            out = await self.request(reply, app)
            self.assertNotEqual(out["task"]["status"], "completed")
            self.assertFalse(self.s.last_app)

    async def test_known_app_cannot_be_redirected(self):
        out = await self.request(launch(name="Notes"), text="open Notes")
        self.assertNotEqual(out["task"]["status"], "completed")

    async def test_no_match_or_ambiguity_ends_a_chain(self):
        for state in ("ambiguous", "not_found"):
            self.setUp()
            reply = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                         open=dict(requested="Zéd", state=state, bundle_id=None, came_forward=None))
            if state == "ambiguous":
                reply["open"]["candidates"] = ["Private Choice", "Other Choice"]
            out = await self.request(reply, self.s.active_app, 'open "Zéd" then open Notes')
            self.assertEqual(out["task"]["status"], "response", out)
            self.assertEqual(out["task"]["commands_verified"], 0)
            self.assertNotIn("Private Choice", json.dumps(out))
            self.assertIsNone(self.s.pending_effect)

    async def test_no_new_observation_is_not_success(self):
        async def no_update(raw):
            event = Envelope.from_json(raw)
            self.commands.append(event.data)
            self.s.active_app = BUNDLE
            self.s.desktop.receive(Envelope("action.result", dict(cmd_id=event.data["cmd_id"], **launch()),
                                            session=self.s.session_id))
        self.s.desktop.send = no_update
        out = await self.request(launch())
        self.assertNotEqual(out["task"]["status"], "completed")

    async def test_bad_candidate_lists_are_not_returned(self):
        for choices in (["Secret"] * 6, ["Secret\ntext"], ["Secret", 2]):
            self.setUp()
            reply = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                         open=dict(requested="Zéd", state="ambiguous", candidates=choices))
            out = await self.request(reply, self.s.active_app)
            self.assertEqual(out["task"]["status"], "unverified")
            self.assertNotIn("Secret", json.dumps(out))

    async def test_planner_cannot_request_dynamic_launch(self):
        task = await self.run_goal(['open "Zéd"'], [], "Prepare my workspace")
        self.assertEqual(task["status"], "blocked")
        self.assertFalse(self.commands)

    async def test_question_is_not_a_local_launch(self):
        from canopy_brain.instant import match_instant_command
        for goal in ("open Notes?", "Notes kholo?", "नोट्स खोलो?", "open Zéd?",
                     "open Notes?!", "Notes kholo?!", "नोट्स खोलो?।"):
            self.assertIsNone(match_instant_command(goal))

    async def test_miss_plans_whole_goal_once_and_restricts_open(self):
        for goal, name in (("open Zéd Studio", "Zéd Studio"),
                           ("Zéd Studio खोलो", "Zéd Studio"),
                           ("Zéd Studio kholo", "Zéd Studio")):
            with self.subTest(goal=goal):
                await self.check_miss(goal, name)

    async def check_miss(self, goal, name):
        missing = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                       open=dict(requested=name, state="not_found"))
        for proposal in ('open "Notes"', 'open "Zé"', 'open "Zéd"'):
            self.setUp()
            second = dict(missing, open=dict(requested="Zéd", state="not_found"))
            task = await self.run_goal([proposal], [(missing, []), (second, [])], goal)
            self.assertEqual([p["goal"] for p in self.prompts], [goal])
            self.assertEqual(self.commands[0]["args"]["target"], name)
            allowed = proposal == 'open "Zéd"'
            self.assertEqual(len(self.commands), 2 if allowed else 1, task)
            self.assertEqual(task["status"], "response" if allowed else "blocked", task)

    async def test_unquoted_qualifiers_go_to_planner_without_lookup(self):
        from canopy_brain.instant import match_instant_command
        words = "mat मत nahi नहीं na not never don't baad बाद later if unless when after agar अगर jab जब"
        for goal in ["open Zéd if I say yes", *(f"Zéd {w} kholo" for w in words.split())]:
            with self.subTest(goal=goal):
                self.setUp()
                self.assertIsNone(match_instant_command(goal))
                await self.run_goal(['say "Please clarify"'], [], goal)
                self.assertEqual([p["goal"] for p in self.prompts], [goal])
                self.assertFalse(self.commands)
        for goal in ('open "Never Sleep"', '"Zéd बाद" खोलो', '"Zéd mat" kholo'):
            self.assertEqual(match_instant_command(goal).intent, "open_app")

    async def test_negative_open_is_refused_even_when_planner_proposes_it(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for goal, name in (("Zed mat kholo", "Zed"), ("Zed मत खोलो", "Zed"),
                               ("never open Notes", "Notes"), ("नोट्स मत खोलो", "Notes"),
                               ("don't open Notes, open Safari", "Notes"), ("don't open it", "Notes"),
                               ("do not open Notes, open Notes", "Notes"),
                               ('do not open "Notes", open Notes', "Notes"),
                               ('the message says "open Notes", do not open it', "Notes")):
                with self.subTest(goal=goal, mode=mode):
                    self.setUp()
                    self.s.mode = mode
                    task = await self.run_goal([f'open "{name}"'], [], goal)
                    self.assertEqual([p["goal"] for p in self.prompts], [goal])
                    self.assertFalse(self.commands)
                    self.assertEqual(task["status"], "blocked")
                    self.assertIn("Which app", task["summary"])

    async def test_separate_positive_clause_remains_available(self):
        for goal in ("don't open Zed, open Notes", "Zed mat kholo, Notes kholo",
                     "Zed मत खोलो, नोट्स खोलो", "open Notes, not Safari",
                     "do not send, open Notes", 'never open "Zed", open "Notes"'):
            with self.subTest(goal=goal):
                self.setUp()
                await self.run_goal(['open "Notes"', 'say "Check Notes"'],
                                    [(verified("Foreground app verified"), [], "com.apple.Notes")], goal)
                self.assertEqual([c["args"]["target"] for c in self.commands], ["Notes"])

    async def test_combining_marks_are_part_of_the_app_name(self):
        for name, proposal in (("नोट्स Plus", "नोट"), ("Cafe\u0301 Plus", "Cafe")):
            self.setUp()
            missing = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                           open=dict(requested=name, state="not_found"))
            second = dict(missing, open=dict(requested=proposal, state="not_found"))
            task = await self.run_goal([f'open "{proposal}"'], [(missing, []), (second, [])], f'open "{name}"')
            self.assertEqual([cmd["args"]["target"] for cmd in self.commands], [name])
            self.assertEqual(task["status"], "blocked")

    async def test_disconnected_miss_has_no_fallback(self):
        from canopy_brain.providers import ModelRouter
        self.s.router = ModelRouter([])
        reply = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                     open=dict(requested="Zéd", state="not_found"))
        out = await self.request(reply, self.s.active_app)
        self.assertEqual(out["task"]["status"], "response")
        self.assertIn("can't find an app called Zéd", out["task"]["summary"])
