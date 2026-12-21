"""Authenticated in-memory action framing and synthetic AX updates, no Mac input."""
if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture

from canopy_brain.safety import DispatchPermit


class PartialUndoTests(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started"]}
    app = "com.apple.TextEdit"

    async def begin(self, text="move TextEdit left"):
        if text:
            self.submit("ax.elements", active_app=self.app, elements=[])
            self.submit("input.text.append", text=text)
        else:
            origin = self.session.undo_stack[-1].cmd_id
            self.submit("undo.request")
        await self.read("task.started")
        command = (await self.read("action.execute")).data
        self.assertTrue(command["action_proof"])
        self.assertEqual(command["permit"]["target_app"], self.app)
        if not text:
            self.assertEqual(command["kind"], "move_window")
            self.assertEqual(command["args"], {"app": "TextEdit", "position": "undo", "value": origin})
            permit = DispatchPermit(**command["permit"])
            self.assertEqual(command["action_proof"], self.session.permits.action_proof(command, permit))
            changed = dict(command, args=dict(command["args"], value="wrong-origin"))
            self.assertNotEqual(command["action_proof"], self.session.permits.action_proof(changed, permit))
        return command["cmd_id"]

    async def finish(self, cmd, status="failed", *, observe=True, app=None, **overrides):
        if observe:
            self.submit("ax.elements", cmd_id=cmd, active_app=app or self.app, elements=[])
        result = dict(cmd_id=cmd, ok=False, verified=False, partial_change=True, retryable=True,
                      message="Incomplete change")
        self.submit("action.result", **{**result, **overrides})
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["task"]["status"], status, outcome)
        await self.read("budget.update")
        self.assertIsNone(self.session.desktop.pending)
        return outcome

    async def no_undo(self):
        self.assertFalse(self.session.undo_stack)
        self.submit("undo.request")
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "undo_empty")
        await self.read("budget.update")

    async def test_voice_partial_placement_allows_checked_undo(self):
        self.session.voice_v1 = True
        await self.finish(await self.begin("maximize TextEdit"))
        self.assertIsNone(self.session.pending_effect)
        await self.finish(await self.begin(None), "verified", ok=True, verified=True,
                          partial_change=False, retryable=False, evidence="Restored")
        self.assertFalse(self.session.undo_stack)

    async def test_voice_unobserved_placement_stays_uncertain(self):
        self.session.voice_v1 = True
        cmd = await self.begin()
        await self.finish(cmd, observe=False)
        self.assertEqual(self.session.pending_effect.command_id, cmd)
        self.assertFalse(self.session.undo_stack)

    async def test_partial_move_and_partial_restore_need_two_explicit_undos(self):
        move = await self.begin()
        outcome = await self.finish(move)
        self.assertEqual(outcome["task"]["commands_dispatched"], 1)
        self.assertEqual(outcome["task"]["commands_verified"], 0)
        result, = outcome["results"]
        self.assertIs(result["partial_change"], True)
        self.assertIs(result["retryable"], False)
        self.assertEqual([entry.cmd_id for entry in self.session.undo_stack], [move])
        first = await self.begin(None)
        await self.finish(first)
        self.assertEqual([entry.cmd_id for entry in self.session.undo_stack], [move])
        second = await self.begin(None)
        self.assertEqual(len({move, first, second}), 3)
        await self.finish(second, "verified", ok=True, verified=True, partial_change=False,
                          retryable=False, evidence="AX original window position and size restored")
        await self.no_undo()

    async def test_partial_maximize_preserves_previous_verified_placement(self):
        first = await self.begin()
        await self.finish(first, "completed", ok=True, verified=True, partial_change=False,
                          retryable=False, evidence="AX position and size matched")
        second = await self.begin("maximize TextEdit")
        await self.finish(second)
        self.assertEqual([e.cmd_id for e in self.session.undo_stack], [first, second])
        await self.finish(await self.begin(None), "verified", ok=True, verified=True,
                          partial_change=False, retryable=False, evidence="Restored")
        self.assertEqual([e.cmd_id for e in self.session.undo_stack], [first])

    async def test_already_satisfied_placement_preserves_existing_undo(self):
        first = await self.begin()
        await self.finish(first, "completed", ok=True, verified=True, partial_change=False,
                          retryable=False, evidence="AX position and size matched")
        for request in ("move TextEdit left", "maximize TextEdit"):
            outcome = await self.finish(await self.begin(request), "completed", ok=True, verified=True,
                                        partial_change=False, retryable=False, dispatch_certainty="not_sent",
                                        evidence="AX placement already matched")
            self.assertEqual(outcome["results"][0]["dispatch_certainty"], "not_sent")
            self.assertIsNone(self.session.pending_effect)
            self.assertEqual([e.cmd_id for e in self.session.undo_stack], [first])
        await self.finish(await self.begin(None), "verified", ok=True, verified=True, partial_change=False,
                          retryable=False, evidence="AX original window position and size restored")
        self.assertFalse(self.session.undo_stack)

    async def test_arbitrary_no_write_evidence_cannot_verify_placement(self):
        outcome = await self.finish(await self.begin(), "unverified", ok=True, verified=True,
                                    partial_change=False, retryable=False, dispatch_certainty="not_sent",
                                    evidence="AX position and size matched")
        self.assertEqual(outcome["results"][0]["dispatch_certainty"], "possibly_sent")
        self.assertFalse(self.session.undo_stack)

    async def test_missing_wrong_or_replayed_observation_cannot_arm_undo(self):
        first = await self.begin()
        await self.finish(first, "failed", observe=False)
        await self.no_undo()
        second = await self.begin()
        self.submit("ax.elements", cmd_id=first, active_app=self.app, elements=[])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        await self.finish(second, "failed", observe=False)
        await self.no_undo()
        await self.finish(await self.begin(), "stale", app="com.apple.Notes")
        await self.no_undo()

    async def test_partial_restore_without_readback_does_not_offer_another_undo(self):
        await self.finish(await self.begin())
        await self.finish(await self.begin(None), "failed", observe=False)
        await self.no_undo()

    async def test_contradictory_or_ill_typed_flags_never_arm_undo(self):
        for invalid in [dict(partial_change="true"), dict(partial_change=1),
                        dict(verified=True), dict(ok=True, verified=True, evidence="Matched")]:
            with self.subTest(invalid=invalid):
                response = await self.finish(await self.begin(), "unverified", **invalid)
                self.assertIs(response["results"][0]["retryable"], False)
                await self.no_undo()

    async def test_unrelated_command_and_message_only_failure_cannot_arm_undo(self):
        await self.finish(await self.begin("scroll down"), "unverified")
        await self.no_undo()
        await self.finish(await self.begin(), partial_change=False, retryable=False,
                          message="Partial placement recorded for undo.")
        await self.no_undo()


class LegacyUndoTests(VoiceSessionFixture):
    async def test_uncorrelated_legacy_snapshot_cannot_arm_undo(self):
        self.submit("input.text.append", text="move TextEdit left")
        command = (await self.read("action.execute")).data
        self.submit("ax.elements", active_app="com.apple.TextEdit", elements=[])
        self.submit("action.result", cmd_id=command["cmd_id"], ok=False, verified=False,
                    partial_change=True, retryable=True)
        result, = (await self.read("task.updated")).data["results"]
        self.assertFalse(result["ok"])
        self.assertFalse(result["retryable"])
        self.assertFalse(self.session.undo_stack)
