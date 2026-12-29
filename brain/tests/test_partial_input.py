"""Interrupted strokes and drags reported by the Mac. No desktop input."""
import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.server import CanopyBrainServer, TaskRecord
from canopy_brain.goal_check import task_steps
from canopy_brain.task_progress import target_context
from canopy_brain.protocol import Envelope, MediaRequirement

if __package__:
    from .test_general_act import APP, GeneralActFixture, button, sent
    from .test_voice_session import VoiceSessionFixture
else:
    from test_general_act import APP, GeneralActFixture, button, sent
    from test_voice_session import VoiceSessionFixture

PARTIAL = dict(ok=False, verified=False, retryable=False, partial_change=True,
               dispatch_certainty="possibly_sent", message="Stopped partway after 5 input steps.")
STROKES = [("canvas", {"canvas_op": "draw"}), ("cross_drag", {}), ("visual_act", {"operation": "drag"})]


def bind_image(session):
    """Everything a signed image step needs, set as a fresh observation would."""
    session.media_requirement = MediaRequirement.IMAGE_REQUIRED
    session.screen_authorized = True
    session.bound_window_id = 51
    session.bound_display_id = 101
    session.bound_display_scale = 2.0
    session.capture_generation = 1
    session.latest_frame_seq = 1
    session.latest_frame_jpeg = b"image"
    session.frame_observation = session.observation_id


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
        bind_image(self.s)
        return await self.run_goal([plan], [outcome], goal)

    async def test_verified_navigation_can_resume_but_ink_blocks_unrelated_remaining_steps(self):
        pan = "canvas pan 80 100 230 240 space"
        draw = "canvas draw 80 100 100 125 230 240"
        for commands in [(pan,), ("canvas zoom 80 100 100 mod=cmd",), ("canvas resize 80 100 230 240",),
                         ("canvas marquee 80 100 230 240",), (draw,), (draw, pan)]:
            with self.subTest(commands=commands):
                self.setUp()
                self.s.scope_id = "original"
                self.s.scan_status = "complete"
                self.s.update_elements([button()], window_id=51)
                goal = 'first type "blue" then type "green"'
                task = TaskRecord("canvas", goal, mode="drive", checkpoint_target=(APP, 51),
                                  checkpoint_context=target_context(self.s.elements), steps=task_steps(goal))
                # Incidental navigation does not count as proof of either remaining step.
                for command in commands:
                    bind_image(self.s)
                    self.outcomes = [(dict(ok=True, verified=True, dispatch_certainty="observed_effect",
                                           evidence="Canvas changed"), [button()], APP, 51)]
                    receipt = await self.s.process_command(
                        parse_command(command), task=task,
                        gesture_frame=(self.s.latest_frame_seq, self.s.latest_frame_jpeg),
                        gesture_deadline=asyncio.get_running_loop().time() + 60)
                    self.assertEqual(receipt["status"], "verified", receipt)
                self.assertEqual(len(self.permits), len(commands))
                self.assertIsNone(self.s.pending_effect)
                self.assertEqual(len(task.steps), 2)
                server = CanopyBrainServer(providers=[])
                self.assertEqual(server._pause(self.s, task), draw not in commands)
                saved = server._resume_checkpoint(task.resume_id, False)
                self.setUp()
                self.s.scope_id = "fresh"
                self.s.scan_status = "complete"
                self.s.update_elements([button()], window_id=51)
                self.outcomes = [(dict(ok=True, verified=True, dispatch_certainty="observed_effect",
                                       evidence="Inspected"), [button()], APP, 51)]
                self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check"'], 1))
                result = await self.s.resume_task(saved, "resume")
                if draw in commands:
                    self.assertEqual(result["task"]["status"], "blocked")
                    self.assertFalse(self.commands)
                    self.s.router.stream_plan.assert_not_awaited()
                else:
                    self.assertEqual([c["kind"] for c in self.commands], ["inspect"])
                    self.s.router.stream_plan.assert_awaited_once()
                    self.assertIsNone(server._resume_checkpoint(task.resume_id, True))

    async def test_signed_draw_cannot_issue_generic_resume_even_after_verified_receipt(self):
        bind_image(self.s)
        result = await self.run_goal(
            ["canvas draw 80 100 100 125 230 240", 'say "Check"'],
            [(dict(ok=True, verified=True, dispatch_certainty="observed_effect",
                   evidence="Stroke verified"), [button()], APP, 51)],
            "Draw a short stroke on the canvas")
        self.assertEqual(len(self.permits), 1)
        task = self.s.tasks[result["task_id"]]
        self.assertTrue(task.canvas_dispatched)
        self.assertNotIn("canvas_dispatched", result)
        self.assertIsNone(self.s.pending_effect)
        server = CanopyBrainServer(providers=[])
        task.resumable = True  # Simulate recovery restoring its previous checkpoint eligibility.
        self.assertFalse(server._pause(self.s, task))
        self.assertNotIn(task.resume_id, server.paused)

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


class MissingObservationTests(VoiceSessionFixture):
    """Real connection framing, with a fresh server and journal for each case."""
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started"]}
    canvas_stroke = "canvas draw 80 100 100 125 230 240"

    async def result(self, plan, **data):
        s = self.session
        s.enable_general_act()
        s.active_app = APP
        s.update_elements([button()])
        bind_image(s)
        running = asyncio.create_task(s.process_command(parse_command(plan)))
        command = (await self.read("action.execute")).data
        self.submit("action.result", cmd_id=command["cmd_id"], **{**PARTIAL, "retryable": True, **data})
        return command["cmd_id"], await asyncio.wait_for(running, 2)

    async def assert_partial_stroke(self, plan):
        cmd_id, result = await self.result(plan)
        self.assertIs(result.get("partial_change"), True, result)
        self.assertEqual((result["ok"], result["status"], result["retryable"], result["dispatch_certainty"]),
                         (False, "failed", False, "possibly_sent"))
        self.assertIn("No matching window observation", result["reason"])
        self.assertIn(PARTIAL["message"], result["reason"])
        self.assertEqual(self.session.pending_effect.command_id, cmd_id)
        self.assertFalse(self.session.undo_stack)
        blocked = await self.session.process_command(parse_command("ax_press #1"))
        self.assertEqual(blocked["status"], "handoff", blocked)

    async def test_canvas_stroke_is_reported(self):
        await self.assert_partial_stroke(self.canvas_stroke)

    async def test_cross_drag_is_reported(self):
        await self.assert_partial_stroke('cross_drag -410 100 90 150 Finder Finder expect="New Item"')

    async def test_visual_drag_is_reported(self):
        await self.assert_partial_stroke('visual_act drag 80 100 230 240 "Custom swatch"')

    async def test_partial_stroke_is_reported_and_journal_blocks_next_write(self):
        _, result = await self.result(self.canvas_stroke)
        self.assertIs(result.get("partial_change"), True, result)
        self.assertIn("No matching window observation", result["reason"])
        journal_id = self.session.pending_effect.journal_id
        # Drop the session-local fence to exercise the retained journal entry.
        self.session.pending_effect = None
        blocked = await self.session.process_command(parse_command("ax_press #1"))
        self.assertEqual((blocked["ok"], blocked["status"]), (False, "handoff"), blocked)
        self.assertIsNotNone(self.session.history_offer)
        self.assertEqual(self.session.history_offer.action_id, journal_id)
        self.assertTrue(self.socket.sent.empty())

    async def assert_rejected_partial(self, plan, **bad):
        _, result = await self.result(plan, **bad)
        self.assertFalse(result["ok"])
        self.assertNotIn("partial_change", result)
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertIsNotNone(self.session.pending_effect)

    async def test_contradiction_gains_nothing(self):
        await self.assert_rejected_partial(self.canvas_stroke, ok=True, verified=True)

    async def test_plain_click_gains_nothing(self):
        await self.assert_rejected_partial('visual_act click 80 100 "Custom swatch"')

    async def assert_placement_rewritten(self, plan):
        _, result = await self.result(plan)
        self.assertNotIn("partial_change", result)
        self.assertEqual(result["reason"], "No correlated window observation")
        self.assertFalse(self.session.undo_stack)

    async def test_move_window_is_still_rewritten(self):
        await self.assert_placement_rewritten("move_window Finder left")

    async def test_maximize_is_still_rewritten(self):
        await self.assert_placement_rewritten("maximize Finder")


if __name__ == "__main__":
    unittest.main()
