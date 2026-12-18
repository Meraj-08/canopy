"""Written reply contract, using in-memory events and synthetic voice input."""
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.live import LiveSession
from canopy_brain.protocol import (
    MEDIA_HEADER_STRUCT, ExecutionMode, MediaKind, decode_media_frame, encode_media_frame,
)
from canopy_brain.realtime import GeminiLiveClient, OpenAIRealtimeClient
from canopy_brain.server import BrainSession
from canopy_brain.workflows import WorkflowRunner, WorkflowStep, WorkflowSpec

if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture


HINDI = "यहाँ क्लिक करें।"


class WrittenTransportTests(unittest.TestCase):
    def test_only_audio_input_is_negotiated(self):
        schema = json.loads((Path(__file__).resolve().parents[2] / "protocol" /
                             "canopy-protocol.v2.json").read_text())
        self.assertNotIn("voice.out", schema["x-capabilities"])
        self.assertIn("assistant.text", schema["properties"]["type"]["enum"])
        self.assertIn("voice.observe", schema["x-capabilities"])
        self.assertEqual(set(schema["x-media"]["kinds"]), {"1", "2"})
        packet = encode_media_frame(MediaKind.AUDIO_IN, b"\x00\x01", 7, ts=1)
        self.assertEqual(decode_media_frame(packet).payload, b"\x00\x01")
        with self.assertRaises(ValueError):
            encode_media_frame(MediaKind.VOICE_OUT, b"", 7)
        with self.assertRaises(ValueError):
            decode_media_frame(MEDIA_HEADER_STRUCT.pack(3, 1, 7) + b"unexpected")

    def test_openai_input_vad_and_text_survive_unexpected_audio(self):
        client = OpenAIRealtimeClient()
        session = client.build_setup_payload("Listen")["session"]
        self.assertEqual(session["modalities"], ["text"])
        self.assertNotIn("output_audio_format", session)
        self.assertEqual(session["input_audio_format"], "pcm16")
        self.assertEqual(session["turn_detection"]["type"], "server_vad")
        self.assertEqual(client.build_audio_payload(b"\x00\x01")["audio"], "AAE=")
        for kind in ("response.audio.delta", "response.output_audio.delta", "response.done"):
            self.assertEqual(client.parse_server_event({"type": kind, "delta": "invalid-base64",
                                                       "response": {"audio": "private"}}),
                             {"kind": "unknown"})
        for kind in ("response.text.delta", "response.output_text.delta",
                     "response.audio_transcript.delta", "response.output_audio_transcript.delta"):
            self.assertEqual(client.parse_server_event({"type": kind, "delta": HINDI}),
                             {"kind": "text", "text": HINDI})

    def test_gemini_mixed_parts_keep_only_visible_text(self):
        client = GeminiLiveClient()
        setup = client.build_setup_payload("Listen")["setup"]
        self.assertEqual(setup["generationConfig"]["responseModalities"], ["TEXT"])
        clip = client.build_audio_payload(b"\x00\x01")["realtimeInput"]["mediaChunks"][0]
        self.assertEqual(clip["data"], "AAE=")
        parts = [{"text": "Guide "}, {"inlineData": {"mimeType": "audio/pcm", "data": "bad"}},
                 {"text": "private", "thought": True}, {"text": HINDI}]
        event = {"serverContent": {"modelTurn": {"parts": parts}, "turnComplete": True}}
        self.assertEqual(client.parse_server_event(event),
                         {"kind": "content", "text": "Guide " + HINDI, "turn_complete": True})
        self.assertEqual(client.parse_server_event({"unknown": parts}), {"kind": "unknown"})
        event["serverContent"]["interrupted"] = True
        self.assertEqual(client.parse_server_event(event), {"kind": "interrupted"})

    def test_legacy_output_transcript_never_echoes_microphone_text(self):
        client = GeminiLiveClient()
        sc = {"inputTranscription": {"text": "private voice input"}}
        self.assertEqual(client.parse_server_event({"serverContent": sc})["text"], "")
        sc["outputTranscription"] = {"text": HINDI}
        self.assertEqual(client.parse_server_event({"serverContent": sc})["text"], HINDI)
        sc["modelTurn"] = {"parts": [{"text": "Final"}]}
        self.assertEqual(client.parse_server_event({"serverContent": sc})["text"], "Final")

    def test_invalid_say_never_falls_back_to_execution(self):
        calls = []
        runner = WorkflowRunner(lambda step: (calls.append(step) or True, "external"))
        spec = WorkflowSpec("test", "test", "", (), (
            WorkflowStep("note", "Message", "say", {"text": " "}, max_retries=4),
        ))
        result = runner.run(spec, dry_run=False)
        self.assertFalse(result.succeeded)
        self.assertEqual(calls, [])

    def test_approved_say_is_a_receipt_not_an_external_action(self):
        calls = []
        runner = WorkflowRunner(lambda step: (calls.append(step) or True, "external"))
        spec = WorkflowSpec("test", "test", "", (), (
            WorkflowStep("note", "Message", "say", {"text": HINDI}, requires_confirm=True),
        ))
        paused = runner.run(spec, dry_run=False)
        self.assertEqual(paused.records[-1].status, "awaiting_confirm")
        done = runner.approve_and_resume(paused, "note")
        self.assertTrue(done.succeeded)
        self.assertEqual(done.records[-1].message, HINDI)
        self.assertEqual(done.records[-1].attempts, 0)
        self.assertEqual(calls, [])


class PlannerReplies(unittest.IsolatedAsyncioTestCase):
    async def test_answer_and_say_across_modes_are_never_desktop_writes(self):
        for mode in ExecutionMode:
            for command in ('say', 'answer', 'answer #1', 'answer 40 80'):
                with self.subTest(mode=mode, command=command):
                    session = BrainSession(mode=mode, drive_consent=True)
                    session.active_app = "com.apple.TextEdit"
                    session.update_elements([])
                    session.desktop = AsyncMock()
                    line = f'{command} "{HINDI}"'
                    session.router.stream_plan = AsyncMock(return_value=("fixture:offline", [line], 1))
                    result = await session.run_task("Where is the control?")
                    task = result["task"]
                    self.assertIn(HINDI, task["summary"])
                    self.assertIn(task["status"], {"preview", "handoff"})
                    self.assertEqual(task["commands_dispatched"], 0)
                    session.desktop.execute.assert_not_called()

    async def test_preview_never_presents_a_speculative_completion_as_a_reply(self):
        session = BrainSession(mode=ExecutionMode.DRY_RUN)
        session.router.stream_plan = AsyncMock(return_value=(
            "fixture:offline", ['say "It worked"', 'open "Calculator"'], 1))
        task = (await session.run_task("How do I calculate this?"))["task"]
        self.assertEqual(task["status"], "preview")
        self.assertNotIn("It worked", task["summary"])
        self.assertEqual(task["commands_dispatched"], 0)

    async def test_early_hint_never_announces_completion(self):
        live = LiveSession()
        live.start()
        event = await live.on_partial_transcript("Open Calculator", is_final=True)
        self.assertEqual(event.kind, "early_action")
        self.assertNotIn("spoken_reply", event.data)
        self.assertNotIn("summary", event.data)


class VoiceReplies(VoiceSessionFixture):
    async def test_hindi_speech_produces_written_handoff_without_audio_or_actions(self):
        self.session.router.stream_plan = AsyncMock(return_value=("fixture:offline", [f'say "{HINDI}"'], 1))
        self.stt.canned_text = "कैनोपी, यह क्या है?"
        await self.listen()
        self.feed(1)
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(task["summary"], HINDI)
        self.assertEqual(task["commands_dispatched"], 0)
        await self.read("budget.update")
        self.assertTrue(self.socket.sent.empty())


class RefreshedVoiceReplies(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "voice.observe"]}

    async def test_voice_observation_then_hindi_answer_is_a_written_receipt(self):
        self.stt.canned_text = "कैनोपी, यह क्या है?"
        self.session.router.stream_plan = AsyncMock(return_value=("fixture:offline", [f'answer "{HINDI}"'], 1))
        await self.listen()
        self.feed(1)
        query = await self.read("ax.query")
        self.session.router.stream_plan.assert_not_called()
        self.submit("ax.result", request_id=query.data["request_id"], active_app="com.apple.Notes",
                    elements=[{"ref": 42, "label": "Synthetic control", "role": "AXButton"}])
        await self.read("task.started")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(task["summary"], HINDI)
        self.assertEqual(task["commands_dispatched"], 0)
        await self.read("budget.update")
        self.assertTrue(self.socket.sent.empty())
