"""Offline voice route contract and admission races."""
import asyncio
import hashlib
import os
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import AsyncMock, patch

from test_voice_session import VoiceSessionFixture
from canopy_brain import whisper_model
from canopy_brain.audio import route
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

    async def test_stop_during_load(self):
        began = asyncio.Event()

        async def delayed():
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


class TestVerification(unittest.IsolatedAsyncioTestCase):
    def test_invalid_contract(self):
        for field, value in (("version", True), ("version", 2), ("revision", "latest"),
                             ("selection_version", 1), ("language_hint", "hi"), ("recording_id", ""),
                             ("destination", "cloud"), ("provider", "apple"), ("path", "/tmp")):
            data = request()
            data["voice_route"][field] = value
            with self.assertRaises(ValueError):
                route.validate(data)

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
            self.assertIsNone(configured_stt(local_only=True))
            with self.assertRaises(ValueError):
                await route.prepare()
        os.environ["CANOPY_STT"] = "local"
        with self.assertRaises(whisper_model.ModelError):
            await route.prepare()
        self.enterContext(patch.multiple(whisper_model, _SIZE=3, _SHA256=hashlib.sha256(b"pin").hexdigest()))
        clips = []

        async def spawn(*args, **kwargs):
            clips.append(Path(args[args.index("-f") + 1]))
            output = Path(args[args.index("--output-file") + 1])
            output.with_suffix(".json").write_text(
                '{"model":{"type":"base","multilingual":true},"transcription":[]}')
            return AsyncMock(returncode=0, communicate=AsyncMock(return_value=(b"", b"")))

        with patch("asyncio.create_subprocess_exec", spawn):
            ready = await route.prepare()
            self.assertFalse(clips[0].parent.exists())
            model.write_bytes(b"bad")
            with self.assertRaises(ValueError):
                await ready.transcribe(bytes(32), sample_rate=16000, language_hint="en")
            self.assertEqual(len(clips), 1)
