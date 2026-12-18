"""Combined P0 contracts. Signed in-memory envelopes, synthetic AX, no model or sockets."""
from unittest.mock import AsyncMock

if __package__:
    from .test_edit_review import APP, ReviewFixture
else:
    from test_edit_review import APP, ReviewFixture

from canopy_brain.commands import parse_command
from canopy_brain.goal_check import receipt, verify_goal
from canopy_brain.protocol import AXElement
from canopy_brain.safety import DispatchPermit, PermitIssuer


GOAL = "Set the Zoom slider to 50% of its range"
PROOF = "AX slider Zoom at 50% of range"
ZOOM = AXElement(7, "AXSlider", "Zoom", (0, 0, 100, 24))
MARKER = AXElement(8, "AXStaticText", "Human verification", (0, 0, 0, 0), enabled=False)


class CombinedGuards(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, capabilities=["task.started"])

    def plan(self, *lines):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:synthetic", [line], 1) for line in lines
        ])

    async def signed_action(self, kind):
        event = await self.read("action.execute")
        command = event.data
        permit = DispatchPermit(**command["permit"])
        self.assertEqual((event.session, permit.session_id, permit.cmd_id, permit.target_app),
                         (self.sid, self.sid, command["cmd_id"], APP))
        self.assertEqual(command["kind"], kind)
        verifier = PermitIssuer(b"test-token")
        # Reconstruct exactly what the issuer signed before transport wrapping.
        payload = {k: v for k, v in command.items() if k not in ("permit", "action_proof")}
        self.assertEqual(command["action_proof"], verifier.action_proof(payload, permit))
        self.assertTrue(verifier.consume(permit)[0])
        self.assertFalse(verifier.consume(permit)[0])
        return command["cmd_id"]

    async def begin_slider(self, goal=GOAL):
        self.plan("drag #7 50", "done ok", "complete")
        self.post("ax.elements", active_app=APP, elements=[ZOOM.safe_summary()])
        self.post("input.text.append", text=goal)
        await self.read("task.started")
        return await self.signed_action("drag")

    async def test_interrupted_slider_rejects_late_readback_and_selection(self):
        cmd = await self.begin_slider()
        self.post("live.stop")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual((task["status"], task["interrupted_cmd_id"]), ("stopped", cmd))
        await self.read("live.state")
        self.post("ax.elements", cmd_id=cmd, active_app=APP, elements=[self.field])
        self.post("action.result", cmd_id=cmd, ok=True, verified=True, evidence=PROOF)
        self.post("input.text.append", text="Select all text")
        for code in ("unexpected_observation", "unexpected_result", "inactive"):
            self.assertEqual((await self.read("error")).data["code"], code)
        self.session.router.stream_plan.assert_awaited_once()
        self.assertFalse(self.session.elements)

    async def test_correlated_challenge_preempts_slider_completion_and_review(self):
        cmd = await self.begin_slider()
        self.post("ax.elements", cmd_id=cmd, active_app=APP, elements=[MARKER.safe_summary()])
        self.post("action.result", cmd_id=cmd, ok=True, verified=True, evidence=PROOF)
        await self.status("handoff")
        self.session.router.stream_plan.assert_awaited_once()

    async def test_instant_slider_cannot_report_completion_over_a_challenge(self):
        cmd = await self.begin_slider("drag #7 50")
        self.post("ax.elements", cmd_id=cmd, active_app=APP, elements=[MARKER.safe_summary()])
        self.post("action.result", cmd_id=cmd, ok=True, verified=True, evidence=PROOF)
        await self.status("handoff")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_challenge_appearing_during_selection_decision_blocks_permit(self):
        decide = self.session.decider.decide

        async def challenge(*args):
            self.session.update_elements([MARKER])
            return await decide(*args)

        self.session.decider.decide = challenge
        self.plan("press cmd+a")
        self.post("input.text.append", text="Select all text")
        await self.read("task.started")
        await self.status("handoff")
        self.assertEqual(next(iter(self.session.tasks.values())).commands_dispatched, 0)

    async def test_verified_selection_then_challenge_cannot_approve_edit(self):
        self.plan("press cmd+a", "type hello", "done ok", "complete")
        self.post("input.text.append", text='Select all text and replace the selection with "hello"')
        await self.read("task.started")
        cmd = await self.signed_action("press")
        self.post("ax.elements", cmd_id=cmd, active_app=APP, elements=[self.field])
        self.post("action.result", cmd_id=cmd, ok=True, verified=True, evidence="AX selection range matched")
        request = (await self.read("confirm.request")).data
        self.approve(request["review_id"], elements=[self.field, MARKER.safe_summary()])
        await self.status("stale")
        self.assertEqual(self.session.router.stream_plan.await_count, 2)
        self.assertEqual(self.session.tasks[request["task_id"]].commands_dispatched, 1)

    async def test_wrong_range_evidence_cannot_be_repaired_by_extra_metadata(self):
        cmd = await self.begin_slider()
        self.post("ax.elements", cmd_id=cmd, active_app=APP, elements=[ZOOM.safe_summary()])
        self.post("action.result", cmd_id=cmd, ok=True, verified=True, retryable=True,
                  evidence="AX slider Icon Size at 50% of range", edit_effect="append",
                  windows={APP: ["private", "visible", "display 1", "left"]})
        await self.status("unverified")
        self.session.router.stream_plan.assert_awaited_once()

    async def test_unsupported_slider_goal_cannot_fall_back_to_selection(self):
        self.plan("press cmd+a")
        self.post("ax.elements", active_app=APP, elements=[self.field, ZOOM.safe_summary()])
        for goal in ("Set zoom to 75%", GOAL + " then select all", "Set zoom to 75% then set zoom to 25%"):
            self.post("input.text.append", text=goal)
            await self.read("task.started")
            await self.status("blocked")
            await self.read("budget.update")
        self.session.router.stream_plan.assert_not_awaited()
        self.assertFalse(any(t.commands_dispatched for t in self.session.tasks.values()))

    async def test_quoted_slider_instruction_stays_literal(self):
        self.plan("press cmd+a")
        self.post("input.text.append", text='type "Set zoom to 75%"')
        await self.read("task.started")
        cmd = await self.signed_action("type")
        self.post("ax.elements", cmd_id=cmd, active_app=APP, elements=[self.field])
        self.post("action.result", cmd_id=cmd, ok=True, verified=True, evidence="AX text matched")
        await self.status("completed")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_case_variant_duplicate_cannot_receive_a_permit(self):
        other = AXElement(9, "AXSlider", "zoom", ZOOM.frame)
        self.post("ax.elements", active_app=APP, elements=[ZOOM.safe_summary(), other.safe_summary()])
        self.post("input.text.append", text="drag #7 50")
        await self.read("task.started")
        await self.status("denied")
        self.assertEqual(next(iter(self.session.tasks.values())).commands_dispatched, 0)

    async def test_perfect_readback_cannot_substitute_for_unique_original_control(self):
        self.plan("complete")
        command = parse_command("drag #7 50")
        for controls in ({}, {7: AXElement(7, "AXSlider", "Icon Size", ZOOM.frame)},
                         {7: ZOOM, 8: AXElement(8, "AXSlider", "Zoom", ZOOM.frame)},
                         {7: ZOOM, 8: AXElement(8, "AXSlider", "zoom", ZOOM.frame)},
                         {7: AXElement(8, "AXSlider", "Zoom", ZOOM.frame)}):
            row = receipt(command, APP, APP, PROOF, GOAL, controls=controls)
            self.assertEqual(await verify_goal(self.session, GOAL, [row], {}), (False, 0))
        self.session.router.stream_plan.assert_not_awaited()
