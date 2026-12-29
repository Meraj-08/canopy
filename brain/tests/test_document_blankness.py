"""Authenticated in-memory review and refusal. No native calls or planner retries."""
from dataclasses import replace
from unittest.mock import patch
from uuid import uuid4

from canopy_brain.document_blankness import BlanknessCheck
from canopy_brain.commands import CommandKind
from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame

if __package__:
    from . import test_document_protocol as protocol
else:
    import test_document_protocol as protocol


class BlanknessTests(protocol.ReviewFixture):
    options = dict(mode="drive", drive_consent=True, local_only=True, capabilities=["task.started"])
    action = protocol.DocumentProtocolTests.action
    launch = protocol.DocumentProtocolTests.launch
    create = protocol.DocumentProtocolTests.create
    review = protocol.DocumentProtocolTests.review

    def observed(self, action, elements, evidence):
        self.post("ax.elements", active_app=protocol.APP, elements=elements, cmd_id=action["cmd_id"],
                  scan_status="complete", scope_id=str(uuid4()), window_id=42 if action["kind"] == "open" else 43,
                  capture_generation=self.session.capture_generation + 1)
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence=evidence,
                  dispatch_certainty="observed_effect", partial_change=False)

    async def reviewed(self, kind="type"):
        await self.create(protocol.TYPE if kind == "type" else 'ax_set #2 "Canopy test"', "done ok", "complete")
        request = (await self.read("confirm.request")).data
        self.assertEqual(request["editor_ref"], 2)
        self.assertEqual(request["command"]["kind"], kind)
        self.assertIsNone(self.session.desktop.pending)
        self.approve(request["review_id"], elements=[self.draft], window_id=43,
                     capture_generation=self.session.capture_generation + 1)
        action = await self.action(kind)
        effect = self.session.pending_effect
        self.assertEqual(action["cmd_id"], "review-" + request["review_id"])
        self.assertIsNotNone(effect.blankness)
        proof = dict(task_id=request["task_id"], creation_cmd_id=effect.blankness.origin.command_id,
                     rejected_cmd_id=action["cmd_id"], scope_id=self.session.scope_id, window_id=43,
                     capture_generation=effect.capture_generation + 1, field_ref=3, observation_binding=str(uuid4()))
        self.scan = dict(active_app=protocol.APP, cmd_id=action["cmd_id"], scan_status="complete",
                         elements=[dict(self.draft, ref=3)], scope_id=proof["scope_id"], window_id=43,
                         capture_generation=proof["capture_generation"], document_blankness=proof)
        self.refusal = dict(cmd_id=action["cmd_id"], ok=False, verified=False, retryable=True,
                            partial_change=False, evidence="", dispatch_certainty="not_sent", message="Field moved")
        return effect

    async def test_consumed_but_withheld_proof_cannot_retry(self):
        effect = await self.reviewed()
        self.assertIsNone(self.session._document_origin)
        check = effect.blankness
        actual = check.consume
        results = []

        def consume(*args):
            results.append(actual(*args))
            self.assertFalse(actual(*args))

        with patch.object(BlanknessCheck, "consume", side_effect=consume):
            self.post("ax.elements", **self.scan)
            self.post("action.result", **self.refusal)
            await self.status("blocked")
        self.assertEqual(results, [True])
        self.assertIsNone(self.session.pending_effect)
        self.assertEqual(self.session.router.stream_plan.await_count, 3)
        self.assertEqual(self.session.tasks[effect.document_task].commands_verified, 2)

    def event(self, data, kind="ax.elements"):
        return Envelope(kind, data, session=self.sid)

    async def test_each_binding_field_is_required_and_exact(self):
        effect = await self.reviewed()
        original = self.scan["document_blankness"]
        for name, invalid in dict(task_id="other", creation_cmd_id="other", rejected_cmd_id="other",
                                  scope_id=str(uuid4()), window_id=True, capture_generation=1.0,
                                  field_ref=True, observation_binding="invalid", approved=True).items():
            for remove in (False, True):
                if remove and name not in original:
                    continue
                with self.subTest(name=name, remove=remove):
                    proof = dict(original, observation_binding=str(uuid4()))
                    if remove:
                        del proof[name]
                    else:
                        proof[name] = invalid
                    data = dict(self.scan, document_blankness=proof)
                    self.assertFalse(effect.blankness.receive(self.session, effect, self.event(data)))

    async def test_invalid_envelope_or_scan_cannot_attest(self):
        effect = await self.reviewed()
        field, = self.scan["elements"]
        bad = [dict(cmd_id="late"), dict(window_id=44), dict(scope_id=str(uuid4())),
               dict(capture_generation=effect.capture_generation), dict(scan_status="truncated"),
               dict(active_app="other"), dict(capture_held=True), dict(scope_revoked=True),
               dict(omission_reason="hidden"), dict(transient_layer="AXSheet"), dict(elements=[field, dict(field, ref=4)])]
        bad.extend(dict(elements=[dict(field, **change)]) for change in (
            dict(ref=4), dict(focused=False), dict(ambiguous=True), dict(enabled=False),
            dict(secure=True), dict(role="AXTextField"), dict(value="existing"), dict(value_preview="existing")))
        for i, change in enumerate(bad):
            with self.subTest(case=i):
                data = dict(self.scan, document_blankness=dict(self.scan["document_blankness"],
                                                              observation_binding=str(uuid4())), **change)
                self.assertFalse(effect.blankness.receive(self.session, effect, self.event(data)))
        wrong = Envelope("ax.elements", self.scan, session="another")
        self.assertFalse(effect.blankness.receive(self.session, effect, wrong))

    async def test_generation_and_binding_cannot_be_reused(self):
        effect = await self.reviewed()
        proof = self.scan["document_blankness"]
        for generation in (False, effect.capture_generation, effect.capture_generation - 1, 2**64):
            data = dict(self.scan, capture_generation=generation, document_blankness=dict(
                proof, capture_generation=generation, observation_binding=str(uuid4())))
            self.assertFalse(effect.blankness.receive(self.session, effect, self.event(data)))
        second = replace(effect.blankness)
        self.assertTrue(effect.blankness.receive(self.session, effect, self.event(self.scan)))
        repeated = dict(self.scan, document_blankness=dict(proof, observation_binding=proof["observation_binding"].upper()))
        self.assertFalse(second.receive(self.session, effect, self.event(repeated)))

    async def test_only_clean_refusal_matches_staged_scan(self):
        effect = await self.reviewed()
        check = effect.blankness
        self.assertFalse(check.receive(self.session, effect, self.event(self.refusal, "action.result")))
        self.assertTrue(check.receive(self.session, effect, self.event(self.scan)))
        for key, value in dict(ok=True, verified=True, retryable=1, partial_change=True, approved=True,
                               change_observed=True, evidence="changed", dispatch_certainty="possibly_sent",
                               cmd_id="other").items():
            with self.subTest(key=key):
                raw = dict(self.refusal, **{key: value})
                self.assertFalse(replace(check).receive(self.session, effect, self.event(raw, "action.result")))
        check.deadline = 0
        self.assertFalse(check.receive(self.session, effect, self.event(self.refusal, "action.result")))

    async def test_duplicate_scan_invalidates_first_before_result(self):
        await self.reviewed()
        with patch.object(BlanknessCheck, "consume") as consume:
            self.post("ax.elements", **self.scan)
            self.post("ax.elements", **self.scan)
            self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
            self.post("action.result", **self.refusal)
            await self.status("blocked")
            consume.assert_not_called()

    async def test_stop_after_staging_drops_late_refusal(self):
        await self.check_stop_after_staging(late_scan=False)

    async def test_stop_drops_late_scan_and_refusal(self):
        await self.check_stop_after_staging(late_scan=True)

    async def check_stop_after_staging(self, *, late_scan):
        effect = await self.reviewed()
        task = self.session.tasks[effect.document_task]
        dispatched = task.commands_dispatched
        plans = self.session.router.stream_plan.await_count
        with patch.object(BlanknessCheck, "consume") as consume:
            self.post("ax.elements", **self.scan)
            self.post("task.dismiss")
            await self.status("stopped")
            if late_scan:
                self.post("ax.elements", **self.scan)
                await self.read("error")
            self.post("action.result", **self.refusal)
            await self.read("error")
            consume.assert_not_called()
            self.assertEqual(task.status, "stopped")
            self.assertEqual(task.commands_dispatched, dispatched)
            self.assertEqual(self.session.router.stream_plan.await_count, plans)
            self.assertIsNone(self.session._plan_observation)
            self.assertIsNone(self.session._task_lifecycle)
            self.assertIsNone(self.session._verified_command)
            self.assertIsNone(self.session._document_origin)

    async def retry_review(self):
        first = await self.reviewed()
        self.post("ax.elements", **self.scan)
        self.post("action.result", **self.refusal)
        new = (await self.read("confirm.request")).data
        self.assertEqual(new["task_id"], first.document_task)
        self.assertEqual(new["editor_ref"], 3)
        self.assertEqual(new["command"]["args"], dict(text="Canopy test", expect="new_document"))
        self.assertNotIn("permit", new["command"])
        self.assertEqual(self.session.router.stream_plan.await_count, 3)
        return first, new

    async def retry_action(self):
        first, new = await self.retry_review()
        self.approve(new["review_id"], elements=self.scan["elements"], window_id=43,
                     capture_generation=self.session.capture_generation + 1)
        action = await self.action("type")
        self.assertNotEqual(action["cmd_id"], first.command_id)
        self.assertIsNone(self.session.pending_effect.blankness)
        return action

    async def completed_retry(self, kind, evidence):
        await self.reviewed(kind)
        self.post("ax.elements", **self.scan)
        self.post("action.result", **self.refusal)
        request = (await self.read("confirm.request")).data
        self.assertEqual(request["editor_ref"], 3)
        if kind == "ax_set":
            self.assertEqual(request["command"]["element"], 3)
            self.assertIn("#3", request["command"]["line"])
        self.approve(request["review_id"], elements=self.scan["elements"], window_id=43,
                     capture_generation=self.session.capture_generation + 1)
        action = await self.action(kind)
        self.assertEqual(action["args"].get("value", action["args"].get("text")), "Canopy test")
        self.post("ax.elements", active_app=protocol.APP, elements=self.scan["elements"], cmd_id=action["cmd_id"],
                  scan_status="complete", scope_id=self.session.scope_id, window_id=43,
                  capture_generation=self.session.capture_generation + 1)
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence=evidence,
                  dispatch_certainty="observed_effect", partial_change=False)
        await self.status("completed")
        task = self.session.tasks[request["task_id"]]
        self.assertEqual((task.commands_dispatched, task.commands_verified), (4, 3))
        self.assertIsNone(self.session.pending_effect)

    async def test_type_retry(self):
        await self.completed_retry("type", "AX selection replacement matched")

    async def test_set_retry(self):
        await self.completed_retry("ax_set", "AX field value matched")

    async def test_retry_needs_exact_readback(self):
        action = await self.retry_action()
        self.post("ax.elements", **{**self.scan, "cmd_id": action["cmd_id"],
                  "capture_generation": self.session.capture_generation + 1, "document_blankness": None})
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="AX field value matched", dispatch_certainty="observed_effect", partial_change=False)
        await self.status("unverified")

    async def test_failed_refusal_settlement_keeps_fence(self):
        effect = await self.reviewed()
        with patch.object(self.session, "_record_effect", return_value=False), patch.object(
                BlanknessCheck, "consume") as consume:
            self.post("ax.elements", **self.scan)
            self.post("action.result", **self.refusal)
            await self.status("handoff")
            consume.assert_not_called()
        self.assertIs(self.session.pending_effect, effect)

    async def test_uncertain_retry_keeps_fence(self):
        action = await self.retry_action()
        self.post("ax.elements", active_app=protocol.APP, elements=self.scan["elements"], cmd_id=action["cmd_id"],
                  scan_status="complete", scope_id=self.session.scope_id, window_id=43,
                  capture_generation=self.session.capture_generation + 1)
        self.post("action.result", **dict(self.refusal, cmd_id=action["cmd_id"], dispatch_certainty="possibly_sent"))
        await self.status("failed")
        self.assertEqual(self.session.pending_effect.command_id, action["cmd_id"])
        self.assertEqual(self.session.router.stream_plan.await_count, 3)

    async def test_second_refusal_terminal(self):
        action = await self.retry_action()
        self.post("ax.elements", **{**self.scan, "cmd_id": action["cmd_id"],
                  "capture_generation": self.session.capture_generation + 1})
        self.post("action.result", **dict(self.refusal, cmd_id=action["cmd_id"]))
        await self.status("blocked")
        self.assertEqual(self.session.router.stream_plan.await_count, 3)

    async def test_changed_intent_during_retry(self):
        first, new = await self.retry_review()
        self.session.tasks[first.document_task].text = "type something else"
        self.approve(new["review_id"], elements=self.scan["elements"], window_id=43,
                     capture_generation=self.session.capture_generation + 1)
        await self.status("stale")

    async def test_changed_step_during_retry(self):
        first, new = await self.retry_review()
        self.session.tasks[first.document_task].steps[-1]["state"] = "verified"
        self.approve(new["review_id"], elements=self.scan["elements"], window_id=43,
                     capture_generation=self.session.capture_generation + 1)
        await self.status("stale")

    async def test_revoked_consent_during_retry(self):
        _, new = await self.retry_review()
        self.session.safety.drive_consent = False
        self.approve(new["review_id"], elements=self.scan["elements"], window_id=43,
                     capture_generation=self.session.capture_generation + 1)
        await self.status("stale")

    async def test_missing_retry_generation(self):
        _, new = await self.retry_review()
        self.approve(new["review_id"], elements=self.scan["elements"], window_id=43)
        await self.status("stale")

    async def test_previous_approval_cannot_decide_a_fresh_edit(self):
        first, new = await self.retry_review()
        old = first.command_id.removeprefix("review-")
        self.assertNotEqual(new["review_id"], old)
        self.approve(old, elements=self.scan["elements"], window_id=43)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.assertIsNone(self.session.desktop.pending)
        self.approve(new["review_id"], approved=False)
        await self.status("declined")

    async def test_no_proof_without_local_review_and_active_consent(self):
        effect = await self.reviewed()
        for name, value in (("general_act", True), ("local_only", False), ("stopped", True),
                            ("scope_revoked", True), ("capture_held", True), ("tracked_observations", False),
                            ("integration_mode", "external_agent_uses_canopy")):
            with self.subTest(name=name), patch.object(self.session, name, value):
                self.assertFalse(effect.blankness.current(self.session, effect))
        with patch.object(self.session.safety, "drive_consent", False):
            self.assertFalse(effect.blankness.current(self.session, effect))
        for change in (dict(document_task="other"), dict(command_id="other"), dict(document_edit=False),
                       dict(interrupted=True), dict(timed_out=True), dict(editor=None), dict(revision=0),
                       dict(scope=str(uuid4())), dict(window=44), dict(editor=replace(effect.editor, ref=99)),
                       dict(kind=CommandKind.NEW_DOCUMENT)):
            self.assertFalse(effect.blankness.current(self.session, replace(effect, **change)))

    async def test_duplicate_field_ref_cannot_be_hidden_by_installing_snapshot(self):
        await self.reviewed()
        field, = self.scan["elements"]
        self.scan["elements"].append(dict(field, focused=False))
        with patch.object(BlanknessCheck, "consume") as consume:
            self.post("ax.elements", **self.scan)
            self.post("action.result", **self.refusal)
            await self.status("blocked")
            consume.assert_not_called()

    async def test_sanitized_result_cannot_confirm_staged_observation(self):
        effect = await self.reviewed()
        check = effect.blankness
        actual = check.consume
        results = []

        def consume(*args):
            results.append(actual(*args))

        original = self.session.privacy.scrub_area

        def scrub(text):
            return ("", True) if text == "Field moved" else original(text)

        with patch.object(BlanknessCheck, "consume", side_effect=consume), patch.object(
                self.session.privacy, "scrub_area", side_effect=scrub):
            self.post("ax.elements", **self.scan)
            self.post("action.result", **self.refusal)
            await self.status("failed")
        self.assertEqual(results, [False])

    async def check_owner_loss(self, name, value):
        await self.reviewed()
        with patch.object(self.server, name, value), patch.object(BlanknessCheck, "consume") as consume:
            self.post("ax.elements", **self.scan)
            self.post("action.result", **self.refusal)
            await self.status("blocked")
            consume.assert_not_called()

    async def test_missing_owner_token_drops_proof(self):
        await self.check_owner_loss("owner_token", None)

    async def test_non_loopback_drops_proof(self):
        await self.check_owner_loss("host", "example.invalid")

    async def test_stop_clears_unspent_creation(self):
        effect = await self.reviewed()
        self.session._document_origin = effect.blankness.origin
        disconnect = self.session.router.close_connections

        def check_disconnect():
            self.assertIsNone(self.session._document_origin)
            return disconnect()

        with patch.object(self.session.router, "close_connections", side_effect=check_disconnect) as close:
            self.session.stop_all()
            close.assert_called_once()
        self.assertIsNone(self.session._document_origin)

    async def test_creation_requires_exactly_one_focused_editor(self):
        effect = await self.reviewed()
        origin = effect.blankness.origin
        field = self.session.elements[origin.editor]
        self.assertIsNotNone(origin.verified(self.session, effect))
        with patch.dict(self.session.elements, {99: replace(field, ref=99)}):
            self.assertIsNone(origin.verified(self.session, effect))

    async def test_consumption_rechecks_installed_scan_and_authority(self):
        effect = await self.reviewed()
        original = BlanknessCheck.consume
        outcomes = []

        def consume(check, session, pending, result):
            field = session.elements[check.field_ref]
            for name, value in (
                ("scope_revoked", True),
                ("observation_id", pending.revision + 2),
                ("capture_generation", check.generation + 1),
                ("elements", {field.ref: replace(field, focused=False)}),
            ):
                with self.subTest(name=name), patch.object(session, name, value):
                    copy = replace(check)
                    self.assertFalse(original(copy, session, pending, result))
                    self.assertFalse(copy.refused)
            outcomes.append(original(check, session, pending, result))

        with patch.object(BlanknessCheck, "consume", consume):
            self.post("ax.elements", **self.scan)
            self.post("action.result", **self.refusal)
            await self.status("blocked")
        self.assertEqual(outcomes, [True])

    async def check_review_binding(self, mismatch):
        from canopy_brain import server

        process = self.session.process_command
        review = server.review_edit

        async def command(cmd, **kwargs):
            origin = self.session._document_origin
            if origin and cmd.args.get("expect") == "new_document":
                if mismatch == "task":
                    self.session._document_origin = replace(origin, task_id="other")
                if mismatch == "expect":
                    cmd = replace(cmd, args={k: v for k, v in cmd.args.items() if k != "expect"})
            return await process(cmd, **kwargs)

        async def decision(*args):
            status, detail = await review(*args)
            return status, detail.removeprefix("review-") if mismatch == "identifier" else detail

        with patch.object(self.session, "process_command", command), patch.object(server, "review_edit", decision):
            await self.create(protocol.TYPE)
            request = (await self.read("confirm.request")).data
            self.approve(request["review_id"], elements=[self.draft], window_id=43,
                         capture_generation=self.session.capture_generation + 1)
            await self.action("type")
            self.assertIsNone(self.session.pending_effect.blankness)
            self.assertIsNone(self.session._document_origin)

    async def test_creation_cannot_cross_tasks(self):
        await self.check_review_binding("task")

    async def test_regular_edit_cannot_inherit_creation(self):
        await self.check_review_binding("expect")

    async def test_unprefixed_decision_cannot_bind(self):
        await self.check_review_binding("identifier")

    async def test_scan_requires_original_session_pending_effect_and_revision(self):
        effect = await self.reviewed()
        check = effect.blankness
        with patch.object(self.session, "session_id", "other"):
            self.assertFalse(check.current(self.session, effect))
        for name, value in (("pending_effect", replace(effect)), ("observation_id", effect.revision + 1)):
            with self.subTest(name=name), patch.object(self.session, name, value):
                self.assertFalse(check.receive(self.session, effect, self.event(self.scan)))
        proof = dict(self.scan["document_blankness"], observation_binding=effect.scope)
        self.assertFalse(check.receive(self.session, effect, self.event(dict(self.scan, document_blankness=proof))))
        self.assertTrue(check.receive(self.session, effect, self.event(self.scan)))

    async def check_interleaving(self, message, *, before_scan=False, error=None):
        await self.reviewed()
        with patch.object(BlanknessCheck, "consume") as consume:
            if before_scan:
                self.incoming.put_nowait(message)
            self.post("ax.elements", **self.scan)
            if not before_scan:
                self.incoming.put_nowait(message)
            self.post("action.result", **self.refusal)
            if error:
                self.assertEqual((await self.read("error")).data["code"], error)
            await self.status("blocked")
            consume.assert_not_called()

    async def test_binary_before_scan_invalidates_proof(self):
        await self.check_interleaving(encode_media_frame(MediaKind.SCREEN_FRAME, b"synthetic", 1), before_scan=True)

    async def test_binary_after_scan_invalidates_proof(self):
        await self.check_interleaving(encode_media_frame(MediaKind.AUDIO_IN, b"synthetic", 1))

    async def test_invalid_frame_after_scan_invalidates_proof(self):
        await self.check_interleaving(b"bad", error="bad_frame")

    async def test_invalid_json_before_scan_invalidates_proof(self):
        await self.check_interleaving("{", before_scan=True, error="bad_envelope")

    async def test_invalid_json_after_scan_invalidates_proof(self):
        await self.check_interleaving("{", error="bad_envelope")
