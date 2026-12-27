"""Interrupted strokes and drags reported by the Mac. No desktop input."""
import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import Envelope, MediaRequirement

if __package__:
    from .test_general_act import APP, GeneralActFixture, button, sent
else:
    from test_general_act import APP, GeneralActFixture, button, sent

PARTIAL = dict(ok=False, verified=False, retryable=False, partial_change=True,
               dispatch_certainty="possibly_sent", message="Stopped partway after 5 input steps.")
STROKES = [("canvas", {"canvas_op": "draw"}), ("cross_drag", {}), ("visual_act", {"operation": "drag"})]


class PartialInputTests(unittest.IsolatedAsyncioTestCase):
    async def dispatch(self, kind, args, **data):
        async def send(_):
            asyncio.get_running_loop().call_soon(
                desktop.receive, Envelope("action.result", {"cmd_id": "a", **data}, session="s"))
        desktop = DesktopDispatch("s", send, 1)
        desktop.general = True
        return await desktop.execute({"cmd_id": "a", "kind": kind, "args": args}, {"target_app": "com.example"})

    async def test_interrupted_stroke_is_partial_and_never_retryable(self):
        for kind, args in STROKES:
            for claimed in (False, True):
                with self.subTest(kind=kind, claimed=claimed):
                    result = await self.dispatch(kind, args, **{**PARTIAL, "retryable": claimed})
                    self.assertEqual(result, {
                        "ok": False, "status": "failed", "partial_change": True, "retryable": False,
                        "reason": PARTIAL["message"], "dispatch_certainty": "possibly_sent"})

    async def test_contradictory_or_unrelated_partial_is_still_rejected(self):
        cases = [(kind, args, bad) for kind, args in STROKES for bad in (
            {"ok": True}, {"verified": True}, {"partial_change": 1}, {"partial_change": "true"},
            {"dispatch_certainty": "not_sent"}, {"dispatch_certainty": "observed_effect"},
            {"dispatch_certainty": None})]
        cases += [("visual_act", {"operation": "click"}, {}), ("type", {"text": "x"}, {}),
                  ("open_url", {"target": "https://example.com"}, {})]
        for kind, args, bad in cases:
            with self.subTest(kind=kind, bad=bad):
                result = await self.dispatch(kind, args, **{**PARTIAL, **bad})
                self.assertEqual((result["status"], result["retryable"]), ("unverified", False))
                self.assertNotIn("partial_change", result)


class PartialInputSessionTests(GeneralActFixture):
    """The whole session: planner step, signed command, Mac result, then the next write."""

    async def step(self, goal, plan, *outcome):
        self.setUp()
        # Everything a signed image step needs. Set as a fresh observation would.
        self.s.media_requirement = MediaRequirement.IMAGE_REQUIRED
        self.s.screen_authorized = True
        self.s.bound_window_id = 51
        self.s.bound_display_id = 101
        self.s.bound_display_scale = 2.0
        self.s.capture_generation = 1
        self.s.latest_frame_seq = 1
        self.s.latest_frame_jpeg = b"image"
        self.s.latest_frame_time = asyncio.get_running_loop().time()
        self.s.frame_observation = self.s.observation_id
        self.s.image_size_px = (600, 500)
        return await self.run_goal([plan], [outcome], goal)

    async def test_interrupted_input_keeps_the_write_fence_and_adds_no_undo(self):
        rows = [("Draw a short stroke on the canvas", "canvas draw 80 100 100 125 230 240"),
                ("Drag into the other Finder window and check New Item",
                 'cross_drag -410 100 90 150 Finder Finder expect="New Item"')]
        for goal, plan in rows:
            # With and without the fresh, matching observation that settles a placement.
            for observed in ([button()], APP, 51), (None,):
                with self.subTest(plan=plan, observed=len(observed) > 1):
                    results = []
                    execute = DesktopDispatch.execute

                    async def record(desktop, *args):
                        results.append(await execute(desktop, *args))
                        return dict(results[-1])

                    with patch.object(DesktopDispatch, "execute", record):
                        task = await self.step(goal, plan, PARTIAL, *observed)
                    self.assertEqual(len(self.commands), 1, task)
                    self.assertIs(results[0]["partial_change"], True)
                    self.assertIs(results[0]["retryable"], False)
                    self.assertEqual(task["commands_verified"], 0)
                    self.assertEqual(self.s.pending_effect.command_id, self.commands[0]["cmd_id"])
                    self.assertFalse(self.s.undo_stack)
                    self.outcomes = [(sent(), None)]
                    blocked = await self.s.process_command(parse_command("ax_press #1"))
                    self.assertEqual((blocked["ok"], blocked["status"]), (False, "handoff"), blocked)
                    self.assertEqual(len(self.commands), 1)

    async def test_partial_placement_still_settles_and_can_be_undone(self):
        for plan in ("move_window Finder left", "maximize Finder"):
            with self.subTest(plan=plan):
                self.setUp()
                self.outcomes = [(PARTIAL, [button()])]
                result = await self.s.process_command(parse_command(plan))
                self.assertIs(result["partial_change"], True)
                self.assertIsNone(self.s.pending_effect)
                self.assertEqual([(e.cmd_id, e.bundle) for e in self.s.undo_stack], [(result["cmd_id"], APP)])


if __name__ == "__main__":
    unittest.main()
