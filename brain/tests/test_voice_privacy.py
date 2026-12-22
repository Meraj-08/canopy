"""Authenticated in-memory admission checks. No device, model or network access."""
import asyncio
import os
from unittest.mock import patch

from canopy_brain.audio import route
from canopy_brain.audio.route import prepare
from canopy_brain.realtime.hints import HINTS_CAPABILITY

if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture


class VoicePrivacy(VoiceSessionFixture):
    options = {"mode": "guide", "capabilities": [HINTS_CAPABILITY]}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.enterContext(patch.object(route, "prepare", prepare))
        self.configured = self.enterContext(patch("canopy_brain.audio.stream.configured_stt", return_value=self.stt))

    async def assert_refused(self):
        self.submit("live.start", language_hint="en")
        event = await self.read("error")
        self.assertEqual(event.data["code"], "voice_unavailable")
        self.assertFalse(self.session.mic_authorized)
        self.configured.assert_not_called()
        self.stt.transcribe.assert_not_awaited()

    async def test_legacy_start_cannot_use_planner_key(self):
        self.assertFalse(self.session.local_only)
        with patch.dict(os.environ, {"CANOPY_STT": "openai", "OPENAI_API_KEY": "synthetic"}, clear=True):
            await self.assert_refused()

    async def test_missing_recognizer_never_uses_environment(self):
        with patch.object(route, "prepare", return_value=None):
            await self.assert_refused()

    async def test_retry_after_missing_model(self):
        with patch.object(route, "prepare", side_effect=FileNotFoundError):
            await self.assert_refused()
        await self.assert_local_start()

    async def test_stop_before_legacy_load_starts_allows_retry(self):
        with patch.object(route, "prepare", return_value=self.stt):
            self.submit("live.start")
            self.submit("live.stop")
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        await self.assert_local_start()

    async def test_legacy_client_uses_verified_default_only(self):
        await self.assert_local_start()

    async def assert_local_start(self):
        recognizer = object.__new__(route.VerifiedWhisper)
        with patch.object(route, "prepare", return_value=recognizer) as load:
            self.submit("live.start", language_hint="hi")
            state = await self.read("live.state")
            load.assert_awaited_once_with(route.BASE["model_id"])
            self.assertEqual(state.data, {"state": "listening", "provider": "whisper.cpp"})
            self.configured.assert_not_called()

    async def test_stop_during_legacy_load_cannot_authorize_microphone(self):
        loading = asyncio.Event()

        async def delayed(model_id):
            loading.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                return self.stt

        with patch.object(route, "prepare", delayed):
            self.submit("live.start")
            await asyncio.wait_for(loading.wait(), 1)
            self.submit("live.stop")
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
            self.submit("undo.request")
            await self.read("undo.result")
            self.assertFalse(self.session.mic_authorized)
            self.configured.assert_not_called()
            self.stt.transcribe.assert_not_awaited()

        await self.assert_local_start()

    async def test_production_media_hints_remain_disabled(self):
        self.assertIsNone(self.server.realtime_hints_connector)
        self.assertNotIn(HINTS_CAPABILITY, self.created.data["capabilities"])
        with patch("canopy_brain.server.RealtimeHintsController") as controller:
            self.submit("realtime.hints.start", explicit_consent=True, allow_cloud=True,
                        allow_audio_input=True, allow_screen_input=True)
            self.assertEqual((await self.read("realtime.error")).data["code"], "hints_unavailable")
            controller.assert_not_called()


class PinnedVoicePrivacy(VoiceSessionFixture):
    options = {"mode": "guide", "capabilities": ["task.started", "voice.observe", "voice.route.v1"]}

    async def test_failed_v1_preparation_stays_pinned(self):
        self.submit("live.start")
        self.assertEqual((await self.read("error")).data["code"], "voice_unavailable")
        self.submit("live.start")
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.assertFalse(self.session.mic_authorized)
