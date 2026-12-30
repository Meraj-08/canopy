"""Ordinary scripted planner, real signed dispatch, no live input."""
import asyncio
from contextlib import AsyncExitStack
from unittest.mock import AsyncMock, patch

if __package__:
    from .test_preliminary_voice import Socket
    from .test_general_act import GeneralActFixture, MediaRequirement, ReviewFixture, refused
else:
    from test_preliminary_voice import Socket
    from test_general_act import GeneralActFixture, MediaRequirement, ReviewFixture, refused


from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame, make_owner_proof
from canopy_brain.server import CanopyBrainServer


class MotionRefusalTests(GeneralActFixture):
    async def move(self, *, window=51, certainty="not_sent", retryable=False):
        self.s.media_requirement = MediaRequirement.IMAGE_REQUIRED
        self.s.screen_authorized = True
        self.s.observed_window_id = window
        self.s.bound_window_id = 51
        self.s.bound_display_id = 101
        self.s.bound_display_scale = 2.0
        self.s.capture_generation = self.s.latest_frame_seq = 1
        self.s.latest_frame_jpeg = b"fixture"
        self.s.frame_observation = self.s.observation_id

        async def plan(**kwargs):
            self.prompts.append(kwargs)
            return "local:fixture", ['visual_act move 80 100 "Custom swatch"'], 1.0

        self.s.router.stream_plan = plan
        native = dict(refused("Stopped", retryable), approved=True, partial_change=False, evidence="",
                      dispatch_certainty=certainty)
        self.outcomes = [(native, None)]
        outcome = await self.s.run_task("Move the pointer to the custom swatch")
        task = outcome["task"]
        self.assertEqual(len(self.prompts), 1)
        self.assertEqual(len(self.commands), 1)
        command, = self.commands
        self.assertEqual(command["cmd_id"], command["permit"]["cmd_id"])
        self.assertTrue(command["cmd_id"].startswith(f"move-{task['task_id']}-"), command["cmd_id"])
        self.assertFalse(self.s.tasks[task["task_id"]].resumable)
        return outcome

    async def test_unsent_move_is_terminal_and_bound_to_the_task(self):
        outcome = await self.move()
        self.assertEqual((outcome["route"], outcome["task"]["status"]), ("planner", "failed"))
        receipt, = outcome["results"]
        self.assertEqual(receipt, dict(cmd_id=self.commands[0]["cmd_id"], dispatched=True, status="failed",
                                      ok=False, retryable=False, dispatch_certainty="not_sent", reason="Stopped"))
        self.assertIsNone(self.s.pending_effect)

    async def test_disconnect_during_cleanup_cannot_checkpoint_refused_move(self):
        cleanup = AsyncExitStack()
        self.s.on_progress = AsyncMock()

        async def disconnect():
            self.assertIsNone(self.s.pending_effect)
            raise asyncio.CancelledError

        async def deliver(raw):
            await self.native(raw)
            cleanup.push_async_callback(disconnect)

        self.s.desktop.send = deliver
        with patch("canopy_brain.recovery.AsyncExitStack", return_value=cleanup):
            with self.assertRaises(asyncio.CancelledError):
                await self.move()

        self.s.on_progress.assert_awaited()
        task, = self.s.tasks.values()
        self.assertTrue(task.steps and task.checkpoint_target)
        self.assertEqual(task.commands_dispatched, 1)
        server = CanopyBrainServer()
        self.assertFalse(server._pause(self.s, task))
        self.assertNotIn(task.resume_id, server.paused)
        self.assertFalse(task.resumable)
        self.assertEqual((len(self.prompts), len(self.commands)), (1, 1))

    async def test_changed_window_stays_stale(self):
        self.assertEqual((await self.move(window=52))["task"]["status"], "stale")

    async def test_uncertain_move_keeps_write_fence(self):
        receipt, = (await self.move(certainty="possibly_sent"))["results"]
        self.assertEqual(receipt["dispatch_certainty"], "possibly_sent")
        self.assertIsNotNone(self.s.pending_effect)

    async def test_retry_flag_cannot_reopen_move_or_become_clean_receipt(self):
        receipt, = (await self.move(retryable=True))["results"]
        self.assertTrue(receipt["retryable"])


class MotionConnectionTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, screen_authorized=True,
                   capabilities=["task.started", "capture.invalidation", "act.general.v1"])

    async def start_move(self, target="Custom swatch"):
        self.post("ax.elements", active_app="com.apple.finder", elements=[], capture_generation=11,
                  window_id=33, display_id=7, display_scale=2.0, window_bounds=[100, 50, 500, 300],
                  scope_id="230f10b8-f113-4d62-9654-4b66244d221c", scan_status="complete",
                  media_requirement="image_required")
        self.incoming.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, b"fixture", 5))
        self.session.router.stream_plan = AsyncMock(return_value=(
            "local:fixture", [f'visual_act move 80 100 "{target}"'], 1.0))
        self.post("input.text.append", text=f"Move the pointer to the {target}")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertTrue(action["action_proof"])
        self.assertEqual(action["cmd_id"], action["permit"]["cmd_id"])
        return dict(refused("Stopped"), approved=True, partial_change=False, evidence="", cmd_id=action["cmd_id"])

    async def finish(self, reply, status="failed"):
        self.post("action.result", **reply)
        return await self.terminal(status)

    async def terminal(self, status="failed"):
        data = (await self.read("task.updated")).data
        self.assertEqual(data["task"]["status"], status)
        task = self.session.tasks[data["task"]["task_id"]]
        self.assertFalse(task.resumable)
        self.assertEqual((task.commands_dispatched, task.commands_verified), (1, 0))
        self.session.router.stream_plan.assert_awaited_once()
        self.assertIsNone(self.session._motion_refusal)
        self.assertTrue(data["task"]["summary"])
        row, = data["results"]
        return row

    async def stage_check(self):
        reply = await self.start_move()
        self.post("action.result", **reply)
        terminal = (await self.read("task.updated")).data
        await self.read("budget.update")
        return dict(request_id=terminal["motion_check"], task_id=terminal["task"]["task_id"],
                    cmd_id=reply["cmd_id"])

    async def check(self, request, matched):
        self.post("motion.check", **request)
        self.assertEqual((await self.read("motion.checked")).data,
                         dict(request_id=request["request_id"], matched=matched))
        task = next(reversed(self.session.tasks.values()))
        self.assertEqual(task.status, "failed")
        self.assertFalse(task.resumable)
        self.session.router.stream_plan.assert_awaited_once()

    async def test_move_once_requires_a_distinct_command_and_spends_request(self):
        request = await self.stage_check()
        await self.check(request, True)
        move = dict(request, check_id=request["request_id"], request_id="00000000-0000-4000-8000-000000000001")
        self.post("motion.move", **move)
        signed = (await self.read("motion.signed")).data
        self.assertNotEqual(signed["command"], request["cmd_id"])
        self.assertTrue(signed["proof"])
        self.post("motion.move", **move)
        self.assertEqual((await self.read("motion.signed")).data, {})
        self.session.router.stream_plan.assert_awaited_once()

    async def rejected_move(self, *, change=None, **fields):
        request = await self.stage_check()
        await self.check(request, True)
        move = dict(request, check_id=request["request_id"], request_id="00000000-0000-4000-8000-000000000001")
        if change:
            original = getattr(self.session, change)
            setattr(self.session, change, None)
        self.post("motion.move", **(move | fields))
        self.assertEqual((await self.read("motion.signed")).data, {})
        if change:
            setattr(self.session, change, original)
        self.post("motion.move", **move)
        self.assertEqual((await self.read("motion.signed")).data, {})
        await self.check(request, False)

    async def test_move_scope_change(self):
        await self.rejected_move(change="scope_id")

    async def test_move_generation_change(self):
        await self.rejected_move(change="capture_generation")

    async def test_move_wrong_task(self):
        await self.rejected_move(task_id="task_00000000")

    async def test_move_wrong_command(self):
        await self.rejected_move(cmd_id="move-task_00000000-other")

    async def test_move_extra_operation(self):
        await self.rejected_move(operation="click")

    async def test_move_requires_fresh_evidence(self):
        await self.rejected_move(request_id="")

    async def test_move_expired_after_check(self):
        request = await self.stage_check()
        await self.check(request, True)
        with patch("canopy_brain.server.time.time", return_value=10**12):
            self.post("motion.move", **dict(request, check_id=request["request_id"],
                                             request_id="00000000-0000-4000-8000-000000000001"))
            self.assertEqual((await self.read("motion.signed")).data, {})

    async def test_motion_check_is_consumed_once(self):
        request = await self.stage_check()
        await self.check(request, True)
        await self.check(request, False)

    async def test_peer_join_and_disconnect_spends_motion_check(self):
        request = await self.stage_check()
        peer = Socket()
        handler = asyncio.create_task(self.server.handle_connection(peer))
        try:
            nonce = "second-motion-owner"
            options = dict(self.options, owner_nonce=nonce, owner_proof=make_owner_proof(self.owner_token, nonce))
            peer.inbox.put_nowait(Envelope("session.create", options).to_json())
            created = await asyncio.wait_for(peer.sent.get(), 1)
            self.assertEqual(created.type, "session.created")
            self.assertEqual(set(self.server.sessions), {self.sid, created.session})
        finally:
            peer.inbox.put_nowait(None)
            await asyncio.wait_for(handler, 1)
        self.assertEqual(set(self.server.sessions), {self.sid})
        await self.check(request, False)
        await self.check(request, False)

    async def test_wrong_command_spends_check(self):
        request = await self.stage_check()
        await self.check(dict(request, cmd_id=request["cmd_id"] + "-other"), False)
        await self.check(request, False)

    async def test_wrong_task_spends_check(self):
        request = await self.stage_check()
        await self.check(dict(request, task_id="task_00000000"), False)
        await self.check(request, False)

    async def test_wrong_request_spends_check(self):
        request = await self.stage_check()
        await self.check(dict(request, request_id="00000000-0000-4000-8000-000000000000"), False)
        await self.check(request, False)

    async def test_malformed_id_is_not_echoed(self):
        request = await self.stage_check()
        self.post("motion.check", **dict(request, request_id="x" * 36))
        self.assertEqual((await self.read("motion.checked")).data, dict(request_id=None, matched=False))
        await self.check(request, False)

    async def test_no_extra_fields(self):
        request = await self.stage_check()
        await self.check(dict(request, approved=True), False)
        await self.check(request, False)

    async def test_recheck_after_expiry(self):
        request = await self.stage_check()
        with patch("canopy_brain.server.time.time", return_value=10**12):
            await self.check(request, False)

    async def test_recheck_after_generation_change(self):
        request = await self.stage_check()
        self.session.capture_generation += 1
        await self.check(request, False)

    async def test_recheck_after_window_change(self):
        request = await self.stage_check()
        self.session.observed_window_id += 1
        await self.check(request, False)

    async def test_recheck_stop_clears_pending(self):
        await self.stage_check()
        timer = self.session._motion_timer
        self.session.stop_all()
        self.assertTrue(timer.cancelled())
        self.assertIsNone(self.session._motion_check)

    async def test_recheck_after_monotonic_expiry(self):
        request = await self.stage_check()
        self.session._motion_check[1].deadline = 0
        await self.check(request, False)

    async def test_recheck_after_scope_change(self):
        request = await self.stage_check()
        self.session.scope_id = "other"
        await self.check(request, False)

    async def test_recheck_after_revoke_and_restore(self):
        request = await self.stage_check()
        self.session.set_mode(self.session.mode, drive_consent=False)
        self.session.set_mode(self.session.mode, drive_consent=True)
        await self.check(request, False)

    async def test_wrong_session_spends_check(self):
        request = await self.stage_check()
        self.incoming.put_nowait(Envelope("motion.check", request, session="other").to_json())
        await self.read("error")
        await self.check(request, False)

    async def test_clean_move_retains_native_correlation(self):
        reply = await self.start_move()
        self.assertEqual(await self.finish(reply), dict(cmd_id=reply["cmd_id"], dispatched=True,
                         status="failed", ok=False, retryable=False, dispatch_certainty="not_sent", reason="Stopped"))
        self.assertIsNone(self.session.pending_effect)

    async def test_unapproved_move_cannot_acknowledge(self):
        reply = await self.start_move()
        del reply["approved"]
        self.assertNotIn("cmd_id", await self.finish(reply))

    async def test_non_boolean_approval_cannot_acknowledge(self):
        reply = await self.start_move()
        self.assertNotIn("cmd_id", await self.finish(dict(reply, approved=1)))

    async def test_unexpected_decision_cannot_acknowledge(self):
        reply = await self.start_move()
        self.assertNotIn("cmd_id", await self.finish(dict(reply, decision="other")))

    async def test_clipped_message_cannot_acknowledge(self):
        reply = await self.start_move()
        self.assertNotIn("cmd_id", await self.finish(dict(reply, message="x" * 301)))

    async def test_privacy_rewrite_cannot_acknowledge(self):
        reply = await self.start_move()
        with patch.object(self.session.privacy, "scrub_area", return_value=("", True)):
            row = await self.finish(reply)
        self.assertNotIn("cmd_id", row)
        self.assertNotEqual(row["reason"], "Stopped")

    async def test_contradiction_preserves_uncertain_id_and_fence(self):
        reply = await self.start_move()
        row = await self.finish(dict(reply, evidence="Change observed"))
        self.assertEqual(row["dispatch_certainty"], "possibly_sent")
        self.assertEqual(row["cmd_id"], self.session.pending_effect.command_id)
        self.assertEqual(row["cmd_id"], reply["cmd_id"])

    async def test_duplicate_before_terminal_spends_receipt(self):
        reply = await self.start_move()
        self.post("action.result", **reply)
        self.post("action.result", **reply)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertNotIn("cmd_id", await self.terminal())

    async def test_wrong_connection_cannot_prime_a_later_result(self):
        reply = await self.start_move()
        self.incoming.put_nowait(Envelope("action.result", reply, session="other").to_json())
        await self.read("error")
        self.assertNotIn("cmd_id", await self.finish(reply))

    async def test_old_reply_during_replacement_is_only_an_error(self):
        old = await self.start_move()
        await self.finish(old)
        await self.read("budget.update")
        current = await self.start_move("Blue swatch")
        self.assertNotEqual(current["cmd_id"], old["cmd_id"])
        self.post("action.result", **old)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertEqual(self.session.pending_effect.command_id, current["cmd_id"])
        row = await self.finish(dict(current, message="Current refusal"))
        self.assertEqual(row["reason"], "Current refusal")
        self.assertNotIn("cmd_id", row)

    async def test_permit_expired(self):
        reply = await self.start_move()
        self.session._motion_refusal.expires = 0
        self.assertNotIn("cmd_id", await self.finish(reply))

    async def test_wrong_window(self):
        reply = await self.start_move()
        self.session.observed_window_id = 34
        self.assertEqual((await self.finish(reply, "stale"))["cmd_id"], reply["cmd_id"])

    async def test_consent_cannot_be_restored_for_old_command(self):
        reply = await self.start_move()
        self.session.set_mode(self.session.mode, drive_consent=False)
        self.session.set_mode(self.session.mode, drive_consent=True)
        self.assertNotIn("cmd_id", await self.finish(reply))

    async def test_revoke_during_cleanup(self):
        cleanup = AsyncExitStack()
        with patch("canopy_brain.recovery.AsyncExitStack", return_value=cleanup):
            reply = await self.start_move()
            cleanup.callback(self.session.revoke_capture_scope)
            self.assertEqual((await self.finish(reply, "stale"))["cmd_id"], reply["cmd_id"])
        self.assertTrue(self.session.scope_revoked)

    async def test_stop_then_late_result_cannot_publish_failure(self):
        reply = await self.start_move()
        self.post("task.dismiss")
        await self.status("stopped")
        self.assertIsNone(self.session._motion_refusal)
        self.post("action.result", **reply)
        await self.read("error")
        self.assertFalse(next(iter(self.session.tasks.values())).resumable)

    async def test_idless_terminal_send_blocks_replacement(self):
        reply = await self.start_move()
        sending, release = asyncio.Event(), asyncio.Event()
        send = self.send

        async def delayed(wire):
            if Envelope.from_json(wire).type == "task.updated":
                sending.set()
                await release.wait()
            await send(wire)

        self.send = delayed
        self.post("action.result", **dict(reply, approved=False))
        await asyncio.wait_for(sending.wait(), 1)
        self.post("input.text.append", text="Move the pointer again")
        self.assertEqual((await self.read("error")).data["code"], "busy")
        release.set()
        self.assertNotIn("cmd_id", await self.terminal())

    async def test_superseded_after_settlement_cannot_emit_old_terminal(self):
        run = self.session.run_task

        async def supersede(*args, **kwargs):
            outcome = await run(*args, **kwargs)
            task = self.session.tasks[outcome["task"]["task_id"]]
            self.session.tasks["task_12345678"] = type(task)("task_12345678", "Replacement")
            return outcome

        self.session.run_task = supersede
        reply = await self.start_move()
        self.post("action.result", **reply)
        await self.read("budget.update")
        self.assertIsNone(self.session._motion_refusal)
        self.assertEqual(len(self.session.tasks), 2)

    async def test_expiry_after_settlement_only_changes_wire_copy(self):
        run = self.session.run_task
        outcomes = []

        async def expire(*args, **kwargs):
            outcome = await run(*args, **kwargs)
            outcomes.append(outcome)
            self.session._motion_refusal.deadline = 0
            return outcome

        self.session.run_task = expire
        reply = await self.start_move()
        row = await self.finish(reply)
        self.assertNotIn("cmd_id", row)
        self.assertEqual(outcomes[0]["results"], [dict(row, cmd_id=reply["cmd_id"])])

    async def test_scope_replaced_after_settlement_in_same_window(self):
        run = self.session.run_task

        async def replace_scope(*args, **kwargs):
            outcome = await run(*args, **kwargs)
            self.session.scope_id = "230f10b8-f113-4d62-9654-4b66244d221d"
            return outcome

        self.session.run_task = replace_scope
        reply = await self.start_move()
        self.assertNotIn("cmd_id", await self.finish(reply))
