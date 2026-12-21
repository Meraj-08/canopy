"""Offline voice route contract and admission races."""
import asyncio
import hashlib
import json
import os
import tempfile
import unittest
import uuid
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock, patch

if __package__:
    from .test_voice_session import SPEECH, VoiceSessionFixture
else:
    from test_voice_session import SPEECH, VoiceSessionFixture
from canopy_brain import protocol, whisper_model
from canopy_brain.audio import route, STTResult
from canopy_brain.audio.stream import VoiceInput, configured_stt


def request():
    return dict(language_hint="auto", voice_route={
        **route.BASE, "selection_version": str(uuid.uuid4()), "recording_id": str(uuid.uuid4()),
        "language_hint": "auto",
    })


class TestRoute(VoiceSessionFixture):
    options = {**VoiceSessionFixture.options, "capabilities": ["task.started", "voice.observe", "voice.route.v1"]}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.enterContext(patch("canopy_brain.server.VoiceInput", VoiceInput))

    async def test_ready_only_after_verified_load(self):
        data = request()
        recognizer = object.__new__(route.VerifiedWhisper)
        with patch.object(route, "prepare", return_value=recognizer):
            self.submit("live.start", **data)
            state = await self.read("live.state")
            self.assertEqual(state.data, dict(state="listening", provider="whisper.cpp",
                                              voice_route=data["voice_route"]))

    async def test_turbo_exact_echo_and_load_selection(self):
        data = request()
        data["voice_route"]["model_id"] = "whisper-large-v3-turbo"
        recognizer = object.__new__(route.VerifiedWhisper)
        with patch.object(route, "prepare", return_value=recognizer) as prepare:
            self.submit("live.start", **data)
            state = await self.read("live.state")
            prepare.assert_awaited_once_with("whisper-large-v3-turbo")
            self.assertEqual(state.data["voice_route"], data["voice_route"])
            self.assertEqual(state.data["provider"], "whisper.cpp")

    async def test_failed_selected_model_never_falls_back(self):
        data = request()
        data["voice_route"]["model_id"] = "whisper-small"
        with patch.object(route, "prepare", side_effect=FileNotFoundError) as prepare:
            self.submit("live.start", **data)
            self.assertEqual((await self.read("error")).data["code"], "voice_unavailable")
            prepare.assert_awaited_once_with("whisper-small")
            self.assertFalse(self.session.mic_authorized)

    async def test_stop_during_load(self):
        began = asyncio.Event()

        async def delayed(model_id):
            began.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                return object.__new__(route.VerifiedWhisper)

        with patch.object(route, "prepare", delayed):
            self.submit("live.start", **request())
            await asyncio.wait_for(began.wait(), 1)
            self.feed(1)
            self.submit("live.stop")
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
            self.submit("live.start", **request())
            await self.read("error")
            self.assertFalse(self.session.mic_authorized)

    async def test_missing_route_cannot_downgrade(self):
        self.submit("live.start")
        self.assertEqual((await self.read("error")).data["code"], "voice_unavailable")


    editor = dict(ref=3, role="AXTextArea", label="Draft", focused=True, enabled=True,
                  secure=False, frame=[0, 0, 800, 500])
    recipient = dict(editor, ref=4, role="AXStaticText", focused=False, label="To Alice")
    scope = str(uuid.uuid4())

    async def activate(self):
        stt = object.__new__(route.VerifiedWhisper)
        stt.transcribe = AsyncMock(return_value=STTResult(
            "Canopy, dictate Trip notes", "en", 0, "whisper.cpp", confidence=0.99))
        with patch.object(route, "prepare", return_value=stt):
            self.submit("live.start", **request())
            await self.read("live.state")
        return stt

    async def observe(self, seq, *, value="", recipient=None):
        self.feed(seq)
        query = await self.read("ax.query")
        self.submit("ax.result", request_id=query.data["request_id"], active_app=self.options["target_app"],
                    scope_id=self.scope, window_id=9, scan_status="complete",
                    elements=[dict(self.editor, value=value), recipient or self.recipient])

    async def review(self, *, replacement=None):
        stt = await self.activate()
        if replacement is not None:
            stt.transcribe.side_effect = [stt.transcribe.return_value, replacement]
        await self.observe(1)
        await self.read("task.started")
        return (await self.read("confirm.request")).data["review_id"]

    def approve(self, key, **changes):
        data = dict(review_id=key, approved=True, target_app=self.options["target_app"],
                    elements=[self.editor, self.recipient], window_id=9)
        self.submit("confirm.reply", **{**data, **changes})

    async def duplicate_controls(self):
        await self.activate()
        self.feed(1)
        query = await self.read("ax.query")
        controls = [self.editor, *(dict(self.recipient, ref=ref, role="AXButton",
                                       label="Remove", ambiguous=True) for ref in (4, 5))]
        self.native_snapshot("ax.result", request_id=query.data["request_id"], elements=controls)
        await self.read("task.started")
        return (await self.read("confirm.request")).data["review_id"], controls

    async def test_stable_unrelated_duplicate_labels_allow_approval(self):
        key, controls = await self.duplicate_controls()
        self.approve(key, elements=controls)
        self.assertEqual((await self.read("action.execute")).data["kind"], "type")

    async def test_changed_unrelated_ambiguity_blocks_approval(self):
        key, controls = await self.duplicate_controls()
        controls[1]["ambiguous"] = False
        self.approve(key, elements=controls)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")

    async def test_newly_ambiguous_editor_blocks_approval(self):
        key, controls = await self.duplicate_controls()
        controls[0] = dict(self.editor, ambiguous=True)
        self.approve(key, elements=controls)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")

    async def test_outbox_changed_recipient(self):
        key = await self.review()
        self.approve(key, elements=[self.editor, dict(self.recipient, label="To Bob")])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")

    async def test_changed_approval_payload(self):
        self.approve(await self.review(), command={"kind": "type", "args": {"text": "changed"}})
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")

    async def test_window_change_invalidates_approval(self):
        self.approve(await self.review(), window_id=10)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")

    async def interrupted_edit(self, *, replacement=None):
        self.approve(await self.review(replacement=replacement))
        action = await self.read("action.execute")
        self.feed(2)
        await self.read("task.updated")
        query = await self.read("ax.query")
        return action.data["cmd_id"], query.data["request_id"]

    def native_snapshot(self, kind, **kwargs):
        self.submit(kind, active_app=self.options["target_app"], scope_id=self.scope,
                    window_id=9, scan_status="complete", **kwargs)

    def native_receipt(self, cmd_id):
        self.submit("action.result", cmd_id=cmd_id, ok=True, verified=True, partial_change=False,
                    dispatch_certainty="observed_effect", evidence="AX selection replacement matched")

    async def test_delayed_write_reobserved_without_replay(self):
        replacement = STTResult("Canopy, dictate Updated notes", "en", 0, "whisper.cpp", confidence=0.99)
        cmd, query = await self.interrupted_edit(replacement=replacement)
        controls = [self.editor, self.recipient]
        self.native_snapshot("ax.elements", cmd_id=cmd, elements=controls)
        self.native_receipt(cmd)
        self.native_snapshot("ax.result", request_id=query, elements=controls)
        self.assertIn("confirmed", (await self.read("error")).data["message"])
        self.assertIsNone(self.session.pending_effect)
        self.assertTrue(self.socket.sent.empty())

    async def test_hindi_replacement_cannot_dispatch_after_late_original_receipt(self):
        replacement = STTResult("Canopy, लिखो संशोधित नोट", "hi", 0, "whisper.cpp", confidence=0.99)
        cmd, query = await self.interrupted_edit(replacement=replacement)
        controls = [self.editor, self.recipient]
        self.native_snapshot("ax.elements", cmd_id=cmd, elements=controls)
        self.native_receipt(cmd)
        self.native_snapshot("ax.result", request_id=query, elements=controls)
        self.assertIn("confirmed", (await self.read("error")).data["message"])
        self.assertIsNone(self.session.pending_effect)
        self.assertTrue(self.socket.sent.empty())

    async def test_ax_only_receipt_uses_same_native_scope_and_editor(self):
        await self.activate()
        controls = [self.editor, self.recipient]
        target = dict(active_app=self.options["target_app"], scope_id=self.scope,
                      scan_status="complete", elements=controls)
        self.feed(1)
        self.submit("ax.result", request_id=(await self.read("ax.query")).data["request_id"], **target)
        await self.read("task.started")
        key = (await self.read("confirm.request")).data["review_id"]
        self.submit("confirm.reply", review_id=key, approved=True,
                    target_app=self.options["target_app"], elements=controls)
        cmd = (await self.read("action.execute")).data["cmd_id"]
        self.feed(2)
        await self.read("task.updated")
        query = (await self.read("ax.query")).data["request_id"]
        self.submit("ax.elements", cmd_id=cmd, **target)
        self.native_receipt(cmd)
        self.submit("ax.result", request_id=query, **target)
        self.assertIn("confirmed", (await self.read("error")).data["message"])
        self.assertIsNone(self.session.pending_effect)

    async def test_unrelated_receipt_and_raw_value_do_not_prove_edit(self):
        cmd, query = await self.interrupted_edit()
        self.native_receipt("unrelated")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.native_snapshot("ax.result", request_id=query,
                             elements=[dict(self.editor, value="Trip notes"), self.recipient])
        self.assertIn("uncertain", (await self.read("error")).data["message"])
        self.assertEqual(self.session.pending_effect.command_id, cmd)

    async def test_native_receipt_does_not_follow_changed_editor(self):
        cmd, query = await self.interrupted_edit()
        self.native_snapshot("ax.elements", cmd_id=cmd, elements=[self.editor, self.recipient])
        self.native_receipt(cmd)
        self.native_snapshot("ax.result", request_id=query,
                             elements=[dict(self.editor, ref=42), self.recipient])
        self.assertIn("uncertain", (await self.read("error")).data["message"])
        self.assertEqual(self.session.pending_effect.command_id, cmd)

    def readback(self, cmd):
        return dict(cmd_id=cmd, target_app=self.options["target_app"], window_id=9,
                    scope_id=self.scope, editor_ref=self.editor["ref"], verified=True)

    async def test_read_only_receipt_after_stop_never_renews_authority(self):
        self.approve(await self.review())
        cmd = (await self.read("action.execute")).data["cmd_id"]
        data = self.readback(cmd)
        self.submit("action.readback", **data)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_readback")
        self.submit("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.session.run_task = AsyncMock()
        with patch.object(self.session.permits, "issue") as issue:
            for change in (dict(cmd_id="old"), dict(editor_ref=4), dict(window_id=10),
                           dict(scope_id=str(uuid.uuid4())), dict(target_app="com.apple.Notes"),
                           dict(value="private"), dict(verified=1)):
                self.submit("action.readback", **{**data, **change})
                self.assertEqual((await self.read("error")).data["code"], "unexpected_readback")
                self.assertFalse(self.session.pending_effect.confirmed)
            self.submit("action.readback", **data)
            self.assertEqual((await self.read("action.readback.ack")).data, data)
            self.submit("action.readback", **data)
            self.assertEqual((await self.read("error")).data["code"], "unexpected_readback")
            self.assertTrue(self.session.pending_effect.confirmed)
            self.assertTrue(self.session.stopped)
            self.assertFalse(self.session.mic_authorized)
            self.assertIsNone(self.session.desktop.pending)
            self.session.run_task.assert_not_called()
            issue.assert_not_called()
            self.assertTrue(self.socket.sent.empty())

    async def test_interrupted_edit_cancels_already_queued_replacement(self):
        cmd, query = await self.interrupted_edit()
        data = self.readback(cmd)
        self.submit("action.readback", **data)
        self.assertEqual((await self.read("action.readback.ack")).data, data)
        self.native_snapshot("ax.result", request_id=query, elements=[self.editor, self.recipient])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertTrue(self.session.stopped)
        self.assertIsNone(self.session.desktop.pending)

    async def test_speech_onset_then_mic_off_finishes_readback_without_new_utterance(self):
        self.approve(await self.review())
        cmd = (await self.read("action.execute")).data["cmd_id"]
        # Only onset, no trailing silence. The native client stops capture
        # before sending a receipt. No further PCM or AX query is needed.
        self.feed(2, samples=SPEECH)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        data = self.readback(cmd)
        self.session.run_task = AsyncMock()
        with patch.object(self.session.permits, "issue") as issue:
            self.submit("action.readback", **{**data, "scope_id": str(uuid.uuid4())})
            self.assertEqual((await self.read("error")).data["code"], "unexpected_readback")
            self.assertFalse(self.session.pending_effect.confirmed)
            self.submit("action.readback", **data)
            ack = await self.read("action.readback.ack")
            self.assertEqual(ack.session, self.sid)
            self.assertEqual(ack.data, data)
            self.assertTrue(self.session.pending_effect.confirmed)
            self.assertFalse(self.session.mic_authorized)
            self.assertTrue(self.session.stopped)
            self.assertIsNone(self.session.desktop.pending)
            self.submit("action.readback", **data)
            self.assertEqual((await self.read("error")).data["code"], "unexpected_readback")
            self.submit("input.text.append", text="repeat")
            self.assertEqual((await self.read("error")).data["code"], "inactive")
            self.session.run_task.assert_not_called()
            issue.assert_not_called()
            self.assertTrue(self.socket.sent.empty())

    async def test_stop_after_dispatch_blocks_late_reply(self):
        self.approve(await self.review())
        action = await self.read("action.execute")
        self.submit("live.stop")
        await self.read("task.updated")
        self.assertIn("may have reached", (await self.read("live.state")).data["message"])
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True, verified=True, evidence="late")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertIsNotNone(self.session.pending_effect)

    async def test_human_challenge_requires_new_observation(self):
        await self.activate()
        await self.observe(1, recipient=dict(self.recipient, label="Verify you are human"))
        self.assertIn("human verification", (await self.read("error")).data["message"])
        await self.observe(2)
        await self.read("task.started")
        await self.read("confirm.request")

    async def test_target_invalidation_retires_delayed_transcript(self):
        stt = await self.activate()
        started = asyncio.Event()
        cancelled = asyncio.Event()

        async def delayed(*args, **kwargs):
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cancelled.set()
                return STTResult("Canopy, open Safari", "en", 0, "whisper.cpp", confidence=1)

        stt.transcribe.side_effect = delayed
        self.feed(1)
        await asyncio.wait_for(started.wait(), 1)
        self.submit("ax.invalidated")
        await asyncio.wait_for(cancelled.wait(), 1)
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")

    async def test_middle_packet_missing_discards_delayed_clip_and_tail(self):
        stt = await self.activate()
        started = asyncio.Event()

        async def delayed(*args, **kwargs):
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                return STTResult("Canopy, open Safari", "en", 0, "whisper.cpp", confidence=1)

        stt.transcribe.side_effect = delayed
        self.feed(1)
        await asyncio.wait_for(started.wait(), 1)
        self.feed(3)
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.submit("live.start", **request())
        await self.read("error")
        stt.transcribe.assert_awaited_once()
        self.assertFalse(self.session.mic_authorized)


class TestVerification(unittest.IsolatedAsyncioTestCase):
    def test_audio_output_is_reserved(self):
        with self.assertRaises(ValueError):
            protocol.encode_media_frame(protocol.MediaKind.VOICE_OUT, b"audio", 1)
        with self.assertRaises(ValueError):
            protocol.decode_media_frame(protocol.MEDIA_HEADER_STRUCT.pack(3, 1.0, 1) + b"audio")

    def test_invalid_contract(self):
        for field, value in (("version", True), ("version", 2), ("revision", "latest"),
                             ("selection_version", 1), ("language_hint", "hi"), ("recording_id", ""),
                             ("destination", "cloud"), ("provider", "apple"), ("path", "/tmp"),
                             ("model_id", []), ("model_id", "whisper-large"), ("model_id", "parakeet")):
            data = request()
            data["voice_route"][field] = value
            with self.assertRaises(ValueError):
                route.validate(data)

    async def test_wrong_fixture_transcript_fails_closed(self):
        recognizer = object.__new__(route.VerifiedWhisper)
        recognizer.transcribe = AsyncMock(return_value=STTResult("wrong", "en", 0, "whisper.cpp"))
        with patch.object(route, "VerifiedWhisper", return_value=recognizer), patch.object(
                route, "_probe_audio", return_value=bytes(32)):
            with self.assertRaises(ValueError):
                await route.prepare(whisper_model.MODEL_ID)

    async def test_managed_catalog_requires_selected_pin_fixture_and_helper_identity(self):
        home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        binary = home / "Contents/MacOS/whisper-cli"
        binary.parent.mkdir(parents=True)
        binary.touch(mode=0o700)
        fixture = home / "Contents/Resources/whisper-self-test.wav"
        fixture.parent.mkdir()
        packaged = Path(__file__).resolve().parents[2] / "scripts/fixtures" / fixture.name
        self.enterContext(patch.dict(os.environ, {
            "HOME": str(home), "CANOPY_WHISPER_BIN": str(binary),
        }, clear=True))
        store = whisper_model._directory()
        store.mkdir(parents=True, mode=0o700)
        calls = []

        async def spawn(*args, **kwargs):
            calls.append(Path(args[args.index("-m") + 1]))
            output = Path(args[args.index("--output-file") + 1])
            output.with_suffix(".json").write_text(json.dumps({
                "model": metadata,
                "transcription": [{"text": "The quick brown fox jumps over the lazy dog."}],
            }))
            return AsyncMock(returncode=0, communicate=AsyncMock(return_value=(b"fallback", b"")))

        self.enterContext(patch("asyncio.create_subprocess_exec", spawn))
        for model in (whisper_model.BASE, whisper_model.SMALL, whisper_model.TURBO):
            pin = model.id.encode()
            spec = replace(model, size=len(pin), sha256=hashlib.sha256(pin).hexdigest())
            path = store / model.filename
            path.touch(mode=0o600)
            with self.subTest(model=model.id), patch.dict(whisper_model.MODELS, {spec.id: spec}):
                calls.clear()
                with patch.dict(os.environ, {"CANOPY_WHISPER_MODEL": str(store / "other.bin")}):
                    with self.assertRaises(ValueError):
                        await route.prepare(spec.id)
                path.write_bytes(bytes(len(pin)))
                with self.assertRaises(whisper_model.ModelError):
                    await route.prepare(spec.id)
                path.write_bytes(pin)
                with self.assertRaises(FileNotFoundError):
                    await route.prepare(spec.id)
                self.assertEqual(calls, [])
                fixture.write_bytes(packaged.read_bytes())
                metadata = {"type": model.helper_type, "multilingual": True}
                if model == whisper_model.TURBO:
                    metadata.update(audio={"layer": 32}, text={"layer": 32}, mels=128, vocab=51866)
                    with self.assertRaises(RuntimeError):
                        await route.prepare(spec.id)
                    metadata["text"]["layer"] = 4
                ready = await route.prepare(spec.id)
                for bad in (None, dict(metadata, multilingual=False), dict(metadata, type="tiny")):
                    metadata = bad
                    with self.assertRaises(RuntimeError):
                        await ready.transcribe(bytes(32), sample_rate=16000, language_hint="en")
                self.assertEqual(set(calls), {path})
                fixture.unlink()

    async def test_overrides_and_replacement(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve() / "Contents"
        binary = root / "MacOS/whisper-cli"
        binary.parent.mkdir(parents=True)
        binary.touch(mode=0o700)
        model = root / "Resources/ggml-base.bin"
        model.parent.mkdir()
        model.write_bytes(b"pin")
        self.enterContext(patch.dict(os.environ, {"CANOPY_WHISPER_BIN": str(binary),
                                                 "CANOPY_WHISPER_MODEL": str(model)}, clear=True))
        for backend in ("openai", "unknown", "whisper-server"):
            os.environ["CANOPY_STT"] = backend
            legacy = configured_stt(local_only=True)
            if backend == "whisper-server":
                self.assertIsNone(legacy)
            else:
                self.assertIsInstance(legacy, route.LocalWhisperSTT)
                self.assertEqual(legacy.model_path, model)
            with self.assertRaises(ValueError):
                await route.prepare(whisper_model.MODEL_ID)
        os.environ["CANOPY_STT"] = "local"
        with self.assertRaises(whisper_model.ModelError):
            await route.prepare(whisper_model.MODEL_ID)
        base = replace(whisper_model.BASE, size=3, sha256=hashlib.sha256(b"pin").hexdigest())
        self.enterContext(patch.dict(whisper_model.MODELS, {base.id: base}))
        clips = []
        model_type = "tiny"

        async def spawn(*args, **kwargs):
            clips.append(Path(args[args.index("-f") + 1]))
            output = Path(args[args.index("--output-file") + 1])
            output.with_suffix(".json").write_text(
                '{"model":{"type":"%s","multilingual":true},"transcription":[]}' % model_type)
            return AsyncMock(returncode=0, communicate=AsyncMock(return_value=(b"", b"")))

        with patch("asyncio.create_subprocess_exec", spawn):
            with self.assertRaises(RuntimeError):
                await route.prepare(whisper_model.MODEL_ID)
            self.assertFalse(clips.pop().parent.exists())
            model_type = "base"
            fixture = model.parent / "whisper-self-test.wav"
            fixture.write_bytes(b"invalid")
            with self.assertRaises(ValueError):
                await route.prepare(whisper_model.MODEL_ID)
            fixture.unlink()
            ready = await route.prepare(whisper_model.MODEL_ID)
            self.assertFalse(clips[0].parent.exists())
            model.write_bytes(b"bad")
            with self.assertRaises(ValueError):
                await ready.transcribe(bytes(32), sample_rate=16000, language_hint="en")
            self.assertEqual(len(clips), 1)
