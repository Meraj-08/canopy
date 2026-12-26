"""In-memory voice handshake with real VAD and dispatch, no desktop or microphone."""
if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture
from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame


class TestVoiceRefresh(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "voice.observe"]}
    initial = "com.apple.TextEdit"
    other = "com.apple.Notes"

    async def request(self):
        self.submit("ax.elements", active_app=self.initial, elements=[])
        await self.listen()
        self.screen(1, b"old")
        self.feed(1)
        query = await self.read("ax.query")
        self.assertEqual(query.data["purpose"], "voice")
        self.assertEqual(query.session, self.sid)
        self.assertEqual(len(query.data["request_id"]), 32)
        self.assertNotIn("admitted_request", query.data)
        return query.data["request_id"]

    def screen(self, seq, image):
        self.socket.inbox.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, image, seq))

    def reply(self, request_id, **kwargs):
        self.submit("ax.result", request_id=request_id, active_app=self.other,
                    elements=[{"ref": 42, "label": "Synthetic control", "role": "AXButton"}], **kwargs)

    async def test_only_matched_observation_can_start_and_cannot_be_replayed(self):
        key = await self.request()
        self.reply("old")
        self.submit("ax.elements", active_app=self.other, elements=[])
        self.reply(key, cmd_id="forged")
        self.submit("input.text.append", text="scroll up")
        self.socket.inbox.put_nowait(Envelope("ax.result", {"request_id": key}).to_json())
        for code in ["unexpected_observation"] * 3 + ["busy", "no_session"]:
            self.assertEqual((await self.read("error")).data["code"], code)
        self.assertEqual(self.session.active_app, self.initial)
        self.reply(key)
        self.assertEqual((await self.read("task.started")).data["target_app"], self.other)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["permit"]["target_app"], self.other)
        self.assertEqual(action["permit"]["frame_seq"], 0)
        self.assertIsNone(self.session.latest_frame_jpeg)
        self.assertEqual(list(self.session.elements), [42])
        self.reply(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.submit("ax.elements", active_app=self.other, elements=[], cmd_id=action["cmd_id"])
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX scroll changed")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")
        self.feed(2)
        next_key = (await self.read("ax.query")).data["request_id"]
        self.assertNotEqual(key, next_key)
        self.reply(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")

    async def test_worker_waits_for_exact_visual_frame_before_planning(self):
        self.stt.canned_text = "Canopy find the weather widget"
        prompts = []

        async def plan(**kwargs):
            prompts.append(kwargs)
            return "test:voice", ['say "No widget"'], 1

        self.session.router.stream_plan = plan
        key = await self.request()
        self.screen(7, b"before-ax")
        self.reply(key, frame_seq=7)
        self.screen(6, b"wrong")
        self.reply(key, frame_seq=6)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertFalse(prompts)
        self.assertIsNone(self.session.latest_frame_jpeg)
        self.screen(7, b"fresh")
        await self.read("task.started")
        await self.read("task.updated")
        self.assertEqual(len(prompts), 1)
        self.assertEqual(prompts[0]["frame_jpeg"], b"fresh")
        self.assertIn("Synthetic control", prompts[0]["prompt"])
        self.assertIn("find the weather widget", prompts[0]["prompt"])
        self.assertEqual(self.session.latest_frame_jpeg, b"fresh")
        self.assertEqual(self.session.frame_observation, self.session.observation_id)

    async def test_timeout_never_falls_back_to_old_observation(self):
        self.server.VOICE_OBSERVATION_TIMEOUT = .05
        key = await self.request()
        self.reply(key, frame_seq=33)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.screen(33, b"too late")
        self.reply(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertFalse(self.session.tasks)
        self.assertIsNone(self.session.latest_frame_jpeg)

    async def test_missing_target_prevents_desktop_input(self):
        key = await self.request()
        self.submit("ax.result", request_id=key)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertFalse(self.session.tasks)

    async def test_duplicate_editor_references_fail_closed(self):
        key = await self.request()
        row = {"ref": 3, "role": "AXTextArea", "label": "Draft"}
        self.submit("ax.result", request_id=key, active_app=self.other, elements=[row, row])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertFalse(self.session.tasks)
        self.assertEqual(self.session.active_app, self.initial)

    async def test_disconnect_while_waiting_cancels_the_worker(self):
        await self.request()
        await self.disconnect()
        self.assertTrue(self.session.stopped)
        self.assertFalse(self.session.tasks)
        self.assertTrue(self.socket.sent.empty())

    async def test_live_stop_cancels_pending_request(self):
        key = await self.request()
        self.submit("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.reply(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertFalse(self.session.tasks)

    async def test_replacement_speech_invalidates_pending_query(self):
        key = await self.request()
        self.feed(2)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        new_key = (await self.read("ax.query")).data["request_id"]
        self.assertNotEqual(key, new_key)
        self.reply(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.reply(new_key)
        await self.read("task.started")
        await self.read("action.execute")

    async def test_dismiss_before_response_does_not_start_worker(self):
        key = await self.request()
        self.submit("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.reply(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertFalse(self.session.tasks)


class TestBackgroundVoiceRefresh(VoiceSessionFixture):
    options = {"mode": "background", "capabilities": ["task.started", "voice.observe"]}

    async def test_voice_refresh_cannot_change_background_target(self):
        app = "com.apple.TextEdit"
        self.submit("ax.elements", active_app=app, elements=[])
        await self.listen()
        self.feed(1)
        key = (await self.read("ax.query")).data["request_id"]
        self.submit("ax.result", request_id=key, active_app="com.apple.Notes", elements=[])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertEqual(self.session.active_app, app)
        self.assertFalse(self.session.tasks)

    async def test_voice_refresh_isolated_across_sessions_and_modes(self):
        import asyncio
        from canopy_brain.protocol import make_owner_proof
        if __package__:
            from .test_voice_session import Socket
        else:
            from test_voice_session import Socket

        app = "com.apple.TextEdit"
        self.submit("ax.elements", active_app=app, elements=[])
        await self.listen()
        self.feed(1)
        bg_key = (await self.read("ax.query")).data["request_id"]

        # Open a second session in DRIVE mode on the same server.
        drive_sock = Socket()
        drive_handler = asyncio.create_task(self.server.handle_connection(drive_sock))

        async def close_drive():
            drive_sock.inbox.put_nowait(None)
            await asyncio.wait_for(drive_handler, 2)

        self.addAsyncCleanup(close_drive)
        drive_sock.inbox.put_nowait(Envelope("session.create", {
            "mode": "drive", "drive_consent": True, "target_app": "com.apple.Notes",
            "capabilities": ["task.started", "voice.observe"],
            "owner_nonce": "nonce-drive-voice",
            "owner_proof": make_owner_proof("test-owner", "nonce-drive-voice"),
        }).to_json())
        drive_created = await asyncio.wait_for(drive_sock.sent.get(), 1)
        self.assertEqual(drive_created.type, "session.created")
        drive_sid = drive_created.session
        self.assertNotEqual(drive_sid, self.sid)

        drive_sock.inbox.put_nowait(Envelope("ax.elements", {
            "active_app": "com.apple.Notes", "elements": [],
        }, session=drive_sid).to_json())
        drive_sock.inbox.put_nowait(Envelope("live.start", {"language_hint": "hi"}, session=drive_sid).to_json())
        self.assertEqual((await asyncio.wait_for(drive_sock.sent.get(), 1)).data["state"], "listening")
        drive_sock.inbox.put_nowait(encode_media_frame(MediaKind.AUDIO_IN, self._speech_clip(), 1))
        drive_query = await asyncio.wait_for(drive_sock.sent.get(), 1)
        self.assertEqual(drive_query.type, "ax.query")
        drive_key = drive_query.data["request_id"]
        self.assertNotEqual(bg_key, drive_key)

        # Answering Background's query on Drive session or Drive's query on Background fails closed.
        drive_sock.inbox.put_nowait(Envelope("ax.result", {
            "request_id": bg_key, "active_app": "com.apple.Notes", "elements": [],
        }, session=drive_sid).to_json())
        err_drive = await asyncio.wait_for(drive_sock.sent.get(), 1)
        self.assertEqual(err_drive.data["code"], "unexpected_observation")

        self.submit("ax.result", request_id=drive_key, active_app=app, elements=[])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")

        # Background still holds its original target_app and rejects cross-app refresh.
        self.submit("ax.result", request_id=bg_key, active_app="com.apple.Safari", elements=[])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertEqual(self.session.active_app, app)
        self.assertFalse(self.session.tasks)

    def _speech_clip(self):
        if __package__:
            from .test_voice_session import CLIP
        else:
            from test_voice_session import CLIP
        return CLIP


class TestProductionE2EVoiceEvidence(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True,
               "capabilities": ["task.started", "voice.observe", "production.e2e.evidence.v1"]}

    async def test_admitted_request_is_available_only_after_e2e_negotiation(self):
        self.assertIn("production.e2e.evidence.v1", self.created.data["capabilities"])
        self.submit("ax.elements", active_app="com.apple.TextEdit", elements=[])
        await self.listen()
        self.feed(1)
        query = await self.read("ax.query")
        self.assertEqual(query.data["admitted_request"], self.stt.canned_text)
