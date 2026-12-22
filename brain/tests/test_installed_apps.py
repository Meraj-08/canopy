"""Exact launch requests and native receipts, with no real applications."""
import json
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, verified
else:
    from test_general_act import GeneralActFixture, verified

from canopy_brain.protocol import Envelope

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
