"""Authenticated lesson protocol, no desktop, provider, microphone or model."""
import uuid

from canopy_brain.protocol import ExecutionMode

from canopy_brain.lesson import APP, LABELS
from canopy_brain.audio.stt import STTResult
if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture

TEACH = "Pip, teach me how to remove the background in Photoshop."
HANDOFF = "Actually, you do it."


class TestLesson(VoiceSessionFixture):
    options = dict(mode="drive", drive_consent=True, target_app=APP,
                   capabilities=["task.started", "voice.observe", "lesson.v1"])
    scope = str(uuid.uuid4())
    generation = 0

    def snapshot(self, step, **changes):
        self.generation += 1
        el = dict(ref=step + 1, label=LABELS[step], role="AXStaticText" if step == 3 else "AXButton",
                  enabled=step != 3, secure=False, focused=False, frame=[5, 10, 100, 35])
        return dict(active_app=APP, scope_id=self.scope, window_id=5, scan_status="complete",
                    lesson_document_id="doc-a", lesson_status_verified=step == 3,
                    capture_generation=self.generation, elements=[el]) | changes

    async def scan(self, step, recheck=False, **changes):
        q = (await self.read("ax.query")).data
        self.assertEqual(q["purpose"], "lesson")
        self.assertIs(q["revalidate"], recheck)
        self.submit("ax.result", request_id=q["request_id"], **self.snapshot(step, **changes))

    async def begin(self, text, step, **changes):
        if text:
            self.submit("input.text.append", text=text)
        else:
            self.submit("lesson.check", lesson_id=self.id_)
        self.id_ = (await self.read("task.started")).data["lesson_id"]
        await self.scan(step, **changes)

    async def outcome(self, status):
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], status, task)
        await self.read("budget.update")
        return task

    async def teach(self, step):
        await self.begin(TEACH, step)
        self.assertEqual((await self.outcome("waiting_user"))["ref"], step + 1)

    async def test_teach_only_real_progress(self):
        await self.teach(0)
        for step in (0, 1, 2):
            await self.begin(None, step)
            self.assertEqual((await self.outcome("waiting_user"))["ref"], step + 1)
        enabled = self.snapshot(3)["elements"][0] | {"enabled": True}
        await self.begin(None, 3, elements=[enabled])
        await self.outcome("blocked")
        await self.begin(None, 3, lesson_status_verified=False)
        await self.outcome("blocked")
        await self.begin(None, 3)
        await self.outcome("completed")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_passive_skip_and_backtrack_never_assume_completion(self):
        await self.teach(0)
        for step in (2, 1, 0):
            await self.begin(None, step)
            self.assertEqual((await self.outcome("waiting_user"))["ref"], step + 1)
        await self.begin(None, 3)
        await self.outcome("blocked")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_passive_skip_does_not_weaken_approved_step(self):
        await self.teach(0)
        await self.begin(HANDOFF, 0)
        await self.approve(0)
        action = (await self.read("action.execute")).data
        self.submit("ax.elements", cmd_id=action["cmd_id"], **self.snapshot(2))
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                    dispatch_certainty="observed_effect", evidence="unexpected advance")
        self.assertEqual((await self.outcome("blocked"))["step"], "properties")

    async def test_bad_observations(self):
        await self.teach(0)
        for step, changes in [(3, {}), (1, dict(window_id=6)), (1, dict(scan_status="ambiguous")),
                              (1, dict(capture_generation=0)), (1, dict(elements=[])),
                              (1, dict(scope_id=str(uuid.uuid4()))), (1, dict(lesson_document_id="doc-b")),
                              (1, dict(active_app="wrong")), (1, dict(window_id=None))]:
            await self.begin(None, step, **changes)
            await self.outcome("blocked")

    async def approve(self, step, **changes):
        approval = (await self.read("lesson.approval")).data
        self.assertEqual(approval["label"], LABELS[step])
        self.submit("confirm.reply", review_id=approval["review_id"], approved=True)
        await self.scan(step, True, **changes)
        return approval

    async def test_handoff_remaining_steps_each_reviewed(self):
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        for step in (1, 2):
            if step == 2:
                await self.scan(step)
            approval = await self.approve(step)
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], "lesson_press")
            self.assertEqual(action["args"]["value"], approval["review_id"])
            self.assertEqual(action["permit"]["window_id"], 5)
            self.assertTrue(action["action_proof"])
            self.submit("ax.elements", cmd_id=action["cmd_id"], **self.snapshot(step + 1))
            self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                        dispatch_certainty="observed_effect", evidence="new control")
        await self.outcome("completed")

    async def test_drive_resume_is_observation_only_and_handoff_bound_to_new_id(self):
        self.submit("lesson.resume", ref=2)
        await self.read("error")
        self.submit("lesson.resume")
        start = (await self.read("task.started")).data
        self.assertEqual(start["origin"], "resume")
        self.assertFalse(start["handoff"])
        await self.scan(2)
        task = await self.outcome("waiting_user")
        self.submit("lesson.handoff", lesson_id=str(uuid.uuid4()))
        await self.read("error")
        self.submit("lesson.resume")
        await self.read("error")
        self.assertEqual(self.session._cmd_counter, 0)
        self.submit("lesson.handoff", lesson_id=task["lesson_id"])
        self.assertTrue((await self.read("task.started")).data["handoff"])
        await self.scan(2)
        review = await self.read("lesson.approval")
        self.submit("confirm.reply", review_id=review.data["review_id"], approved=False)
        await self.outcome("blocked")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_guide_handoff_only_requests_a_mode_switch(self):
        self.session.set_mode(ExecutionMode.GUIDE, drive_consent=False)
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        self.assertTrue((await self.outcome("blocked"))["switch_required"])
        self.assertIsNone(self.session.review)
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_stale_guide_cannot_even_request_a_switch(self):
        self.session.set_mode(ExecutionMode.GUIDE, drive_consent=False)
        await self.teach(1)
        control = self.snapshot(1)["elements"][0]
        for change in (dict(window_id=6), dict(active_app="wrong"), dict(elements=[]),
                       dict(elements=[control | {"frame": [6, 10, 100, 35]}]),
                       dict(elements=[control | {"label": "Other"}])):
            await self.begin(HANDOFF, 1, **change)
            self.assertFalse((await self.outcome("blocked")).get("switch_required"))
            self.assertIsNone(self.session.review)
            self.assertEqual(self.session._cmd_counter, 0)

    async def test_guide_cannot_resume_as_drive(self):
        self.session.set_mode(ExecutionMode.GUIDE, drive_consent=False)
        self.submit("lesson.resume")
        await self.read("error")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_reverting_to_guide_during_recheck_blocks_dispatch(self):
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        approval = (await self.read("lesson.approval")).data
        self.submit("confirm.reply", review_id=approval["review_id"], approved=True)
        query = (await self.read("ax.query")).data
        self.assertTrue(query["revalidate"])
        self.session.set_mode(ExecutionMode.GUIDE, drive_consent=False)
        self.submit("ax.result", request_id=query["request_id"], **self.snapshot(1))
        await self.outcome("blocked")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_handoff_cannot_change_target(self):
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        await self.approve(1, lesson_document_id="different")
        await self.outcome("blocked")

    async def test_stop_revokes_approval(self):
        await self.teach(2)
        await self.begin(HANDOFF, 2)
        review = await self.read("lesson.approval")
        self.submit("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.submit("confirm.reply", review_id=review.data["review_id"], approved=True)
        await self.read("error")

    async def test_voice_handoff(self):
        await self.listen()
        for seq, text in enumerate((TEACH, HANDOFF), 1):
            self.stt.transcribe.return_value = STTResult(text, "en", 0, "fake", confidence=.99)
            self.feed(seq)
            self.assertEqual((await self.read("task.started")).data["origin"], "voice")
            await self.scan(2)
            if seq == 1:
                await self.outcome("waiting_user")
        approval = await self.read("lesson.approval")
        self.submit("confirm.reply", review_id=approval.data["review_id"], approved=False)
        await self.outcome("blocked")

    async def test_same_generation_or_duplicate_label_cannot_advance(self):
        await self.teach(0)
        await self.begin(None, 1, capture_generation=self.generation)
        await self.outcome("blocked")
        element = self.snapshot(1)["elements"][0]
        await self.begin(None, 1, elements=[element, dict(element, ref=88)])
        await self.outcome("blocked")
        await self.begin(None, 1, elements=[dict(element, ambiguous=True)])
        await self.outcome("blocked")

    async def test_typed_stop_cancels_review(self):
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        await self.read("lesson.approval")
        self.submit("input.text.append", text="Stop.")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertTrue(self.session.stopped)

    async def test_unchanged_after_press_never_replayed(self):
        await self.teach(2)
        await self.begin(HANDOFF, 2)
        await self.approve(2)
        action = (await self.read("action.execute")).data
        self.submit("ax.elements", cmd_id=action["cmd_id"], **self.snapshot(2))
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                    evidence="reported success")
        await self.outcome("blocked")
        await self.begin(HANDOFF, 2)
        await self.outcome("blocked")

    async def test_revalidation_needs_new_generation(self):
        await self.teach(2)
        await self.begin(HANDOFF, 2)
        await self.approve(2, capture_generation=self.generation)
        await self.outcome("blocked")

    async def test_wrong_lesson_check_and_unrequested_handoff(self):
        self.submit("lesson.check", lesson_id=str(uuid.uuid4()))
        await self.read("error")
        self.submit("input.text.append", text=HANDOFF)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def test_guiding_or_missing_drive_consent_never_issues_permit(self):
        await self.teach(2)
        for mode in (ExecutionMode.GUIDE, ExecutionMode.DRIVE):
            self.session.set_mode(mode, drive_consent=False)
            await self.begin(HANDOFF, 2)
            task = await self.outcome("blocked")
            self.assertEqual(task.get("switch_required", False), mode == ExecutionMode.GUIDE)
            await self.begin(HANDOFF, 2, lesson_document_id="other")
            self.assertNotIn("switch_required", await self.outcome("blocked"))

    async def test_invalidation_cancels_approved_recheck_and_rejects_late_result(self):
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        review = await self.read("lesson.approval")
        self.submit("confirm.reply", review_id=review.data["review_id"], approved=True)
        query = (await self.read("ax.query")).data
        self.assertTrue(query["revalidate"])
        self.submit("ax.invalidated")
        await self.outcome("blocked")
        self.submit("ax.result", request_id=query["request_id"], **self.snapshot(1))
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_wrong_approval_and_invalidated_snapshot(self):
        await self.teach(1)
        await self.begin(HANDOFF, 1)
        await self.read("lesson.approval")
        self.submit("confirm.reply", review_id="wrong", approved=True)
        await self.read("error")
        self.submit("ax.invalidated")
        await self.outcome("blocked")

    async def test_natural_handoff_phrases_typed_and_voice_and_rejections(self):
        from canopy_brain import lesson as lesson_mod

        # Outside an active lesson, short phrases do not hijack normal traffic into run_lesson.
        for phrase in ("You do it", "Do it", "Do this step", "Take over"):
            self.assertIsNone(lesson_mod.request(phrase, active=False))
            self.assertEqual(lesson_mod.request(phrase, active=True), "handoff")

        # Quoted, negated, questioned, partial, compound, and generic catch-all inputs are rejected.
        for rejected in (
            '"You do it"',
            "“Do it”",
            "Say do it",
            "Don't do it",
            "Do not take over",
            "You do it?",
            "Do it?",
            "Can you do it?",
            "You do",
            "Do",
            "Do it and save",
            "Continue",
            "Click",
            "OK",
            "Go ahead",
        ):
            self.assertIsNone(lesson_mod.request(rejected, active=True), rejected)

        # Real typed entry point: "You do it" reaches the existing reviewed approval without retyping.
        await self.teach(1)
        await self.begin("You do it", 1)
        approval = await self.read("lesson.approval")
        self.assertEqual(approval.data["label"], LABELS[1])
        self.submit("confirm.reply", review_id=approval.data["review_id"], approved=False)
        await self.outcome("blocked")
        self.assertEqual(self.session._cmd_counter, 0)

    async def test_voice_natural_handoff_and_repeated_handoff_blocked(self):
        await self.listen()
        for seq, text in enumerate((TEACH, "Canopy, do this step."), 1):
            self.stt.transcribe.return_value = STTResult(text, "en", 0, "fake", confidence=.99)
            self.feed(seq)
            self.assertEqual((await self.read("task.started")).data["origin"], "voice")
            await self.scan(2)
            if seq == 1:
                await self.outcome("waiting_user")
        approval = await self.approve(2)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["args"]["value"], approval["review_id"])
        self.submit("ax.elements", cmd_id=action["cmd_id"], **self.snapshot(2))
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                    evidence="unchanged")
        await self.outcome("blocked")
        # Repeated handoff via "Do it" on the already-attempted step must remain blocked.
        await self.begin("Do it", 2)
        await self.outcome("blocked")
        # Partial voice transcripts must never trigger a lesson handoff.
        from canopy_brain.audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
        partial = classify_utterance("Canopy, do this step", VoiceContext(lesson_active=True), is_final=False)
        self.assertEqual(partial.kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
        self.assertEqual(self.session._cmd_counter, 0)
