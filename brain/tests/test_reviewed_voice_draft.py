"""The review offer uses the real voice router and authenticated session, without desktop I/O."""

import dataclasses
import unittest
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from canopy_brain.audio import STTResult, route
from canopy_brain.audio.reviewed_draft import reviewable_command
from canopy_brain.audio.utterance import VoiceContext, classify_utterance
from canopy_brain.guardrails import VoiceEvidence

if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture

GOOD = VoiceContext(evidence=VoiceEvidence(.43, .1, .01))


def suggestion(text, context=GOOD):
    return reviewable_command(text, context, classify_utterance(text, context))


class TestReviewedVoiceGrammar(unittest.TestCase):
    def test_only_finite_english_commands_after_the_wake_address(self):
        for text, code in (
            ("Canopy, open Calculator.", "open_calculator"),
            ("Hey canopy launch text edit", "open_textedit"),
            ("Canopy, please scroll up", "scroll_up"),
            ("Okay Canopy page down!", "scroll_down"),
        ):
            with self.subTest(text=text):
                self.assertEqual(suggestion(text), code)

    def test_no_sensitive_unaddressed_or_compound_recovery(self):
        for text in (
            "Open Safari", "Can it be open Safari", "Pip, open Safari", "Canopy? Open Safari",
            "Canopy open Safari?", "Canopy open Safari and Notes", "Canopy open Safari\nopen Finder",
            "Canopy type open Safari", "Canopy open a bank statement", "Canopy open Passwords",
            "Canopy open Safari https://example.com", "Canopy open Terminal", "Canopy scroll down 420",
            "Canopy cancel", "Canopy let me take it from here", "Canopy, actually use Friday",
            "कैनोपी, Safari kholo", "Canopy Safari kholo", "Mom, tell Canopy open Safari",
        ):
            with self.subTest(text=text):
                self.assertIsNone(suggestion(text))

    def test_only_valid_low_confidence_with_passing_acoustics(self):
        for context in (
            dataclasses.replace(GOOD, evidence=VoiceEvidence(.85, .1, .01)),
            dataclasses.replace(GOOD, evidence=VoiceEvidence(None, .1, .01)),
            dataclasses.replace(GOOD, evidence=VoiceEvidence(False, .1, .01)),
            dataclasses.replace(GOOD, evidence=VoiceEvidence(.84, .02, .01)),
            dataclasses.replace(GOOD, active_goal=True),
            dataclasses.replace(GOOD, dictating=True),
            dataclasses.replace(GOOD, bystander=True),
            dataclasses.replace(GOOD, lesson_active=True),
        ):
            with self.subTest(context=context):
                self.assertIsNone(suggestion("Canopy open Notes", context))


class DraftSocket(VoiceSessionFixture):
    options = {"mode": "dry-run", "local_only": True,
               "capabilities": ["task.started", "voice.observe", "voice.route.v1", "capture.invalidation"]}
    app = "com.apple.TextEdit"

    async def start_verified(self, *, offer=True, secure=False, backend="whisper.cpp"):
        self.selected = dict(route.BASE, recording_id=str(uuid4()), selection_version=str(uuid4()), language_hint="en")
        self.stt.transcribe.return_value = STTResult("Canopy, open Calculator.", "en", 1, backend, False, .61)
        self.session.run_task = AsyncMock()
        self.submit("ax.elements", active_app=self.app, scope_id=str(uuid4()), scan_status="complete",
                    elements=[{"ref": 1, "role": "AXTextArea", "label": "Editor", "secure": secure,
                               "focused": True, "enabled": True, "frame": [0, 0, 100, 100]}])
        with patch("canopy_brain.server.route.prepare", new=AsyncMock(return_value=self.stt)):
            self.submit("live.start", voice_route=self.selected, language_hint="en", review_draft=offer)
            self.assertEqual((await self.read("live.state")).data["voice_route"], self.selected)

    async def assert_no_request(self):
        self.submit("action.result", cmd_id="never-issued", ok=False)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertTrue(self.socket.sent.empty())
        self.assertFalse(self.session.tasks)
        self.session.run_task.assert_not_called()


class TestReviewedVoiceDraft(DraftSocket):
    async def test_offer_contains_no_transcript_and_never_creates_a_task(self):
        await self.start_verified()
        self.feed(1)
        offer = await self.read("voice.draft.offer")
        self.assertEqual(offer.session, self.sid)
        self.assertEqual(offer.data, {"command": "open_calculator", "recording_id": self.selected["recording_id"]})
        await self.assert_no_request()

        self.stt.transcribe.return_value = STTResult("Stop", "en", 1, "whisper.cpp", False, .25)
        self.feed(2)
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.feed(3)
        self.assertEqual(self.stt.transcribe.await_count, 2)
        await self.assert_no_request()

    async def test_secure_context_falls_back_to_written_feedback(self):
        await self.start_verified(secure=True)
        self.feed(1)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_request()

    async def test_invalidated_observation_refuses_the_offer(self):
        await self.start_verified()
        self.submit("ax.invalidated")
        self.feed(1)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_request()

    async def test_unrequested_offer_falls_back_to_written_feedback(self):
        await self.start_verified(offer=False)
        self.feed(1)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_request()

    async def test_nonlocal_recognizer_cannot_offer_even_if_requested(self):
        await self.start_verified(backend="remote")
        self.feed(1)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_request()


class TestReviewedVoiceNonLocalSession(DraftSocket):
    options = {**DraftSocket.options, "local_only": False}

    async def test_nonlocal_session_falls_back_to_written_feedback(self):
        await self.start_verified()
        self.feed(1)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_request()


class TestReviewedVoiceDriveSession(DraftSocket):
    options = {**DraftSocket.options, "mode": "drive", "drive_consent": True}

    async def test_drive_keeps_the_written_retry_and_never_offers(self):
        await self.start_verified()
        self.feed(1)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_request()
