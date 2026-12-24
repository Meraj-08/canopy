"""Tests for Realtime transports (Gemini Live, OpenAI Realtime), Computer Use, and Pointer lane."""

from __future__ import annotations

import base64
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.commands import CommandKind
from canopy_brain.pointer import TargetResolver, validate_dexter_url
from canopy_brain.protocol import AXElement
from canopy_brain.realtime import (
    ComputerUseAction,
    GeminiLiveClient,
    OpenAIRealtimeClient,
    convert_computer_use_action,
)


class TestRealtimeTransports(unittest.TestCase):
    def test_gemini_live_encode_and_parse(self) -> None:
        client = GeminiLiveClient(model="gemini-2.5-flash")
        setup = client.build_setup_payload("You are Canopy.")
        self.assertEqual(setup["setup"]["model"], "models/gemini-2.5-flash")
        self.assertTrue(len(setup["setup"]["tools"][0]["functionDeclarations"]) >= 7)

        audio_msg = client.build_audio_payload(b"\x01\x02\x03\x04", sample_rate=24_000)
        self.assertEqual(audio_msg["realtimeInput"]["mediaChunks"][0]["mimeType"], "audio/pcm;rate=24000")

        parsed_tool = client.parse_server_event(
            {"toolCall": {"functionCalls": [{"id": "c1", "name": "act", "args": {"commands": "click #1"}}]}}
        )
        self.assertEqual(parsed_tool["kind"], "tool_calls")
        self.assertEqual(parsed_tool["calls"][0].name, "act")

        parsed_int = client.parse_server_event({"serverContent": {"interrupted": True}})
        self.assertEqual(parsed_int["kind"], "interrupted")

        resp = client.build_tool_response_payload("c1", "act", {"ok": True})
        self.assertEqual(resp["toolResponse"]["functionResponses"][0]["id"], "c1")

    def test_openai_realtime_encode_and_parse(self) -> None:
        client = OpenAIRealtimeClient()
        setup = client.build_setup_payload("You are Canopy.")
        self.assertEqual(setup["type"], "session.update")
        self.assertEqual(client.build_cancel_payload()["type"], "response.cancel")

        ev_barge = client.parse_server_event({"type": "input_audio_buffer.speech_started"})
        self.assertEqual(ev_barge["kind"], "barge_in")

        ev_call = client.parse_server_event(
            {
                "type": "response.function_call_arguments.done",
                "call_id": "fc_9",
                "name": "draw",
                "arguments": '{"command": "circle #2"}',
            }
        )
        self.assertEqual(ev_call["kind"], "tool_calls")
        self.assertEqual(ev_call["calls"][0].arguments["command"], "circle #2")

        pcm_b64 = base64.b64encode(b"\x00\x01").decode("ascii")
        ev_audio = client.parse_server_event({"type": "response.audio.delta", "delta": pcm_b64})
        self.assertEqual(ev_audio["kind"], "audio_blocked")
        self.assertEqual(ev_audio["audio_pcm"], b"")
        self.assertFalse(ev_audio["playback_allowed"])
        self.assertEqual(ev_audio["dropped_audio_bytes"], 2)


class TestGeminiComputerUse(unittest.TestCase):
    def test_coordinate_scaling_and_actions(self) -> None:
        cmds = convert_computer_use_action(
            ComputerUseAction("click_at", {"x": 500, "y": 250}),
            frame_width_px=1440,
            frame_height_px=900,
        )
        self.assertEqual(len(cmds), 1)
        self.assertEqual(cmds[0].kind, CommandKind.CLICK)
        self.assertEqual(cmds[0].args["x"], 720)
        self.assertEqual(cmds[0].args["y"], 225)

        type_cmds = convert_computer_use_action(
            ComputerUseAction(
                "type_text_at",
                {"x": 100, "y": 100, "text": "Bengaluru", "clear_before_typing": True, "press_enter": True},
            ),
            frame_width_px=1000,
            frame_height_px=1000,
        )
        self.assertEqual([c.kind for c in type_cmds], [CommandKind.CLICK, CommandKind.PRESS, CommandKind.PRESS, CommandKind.TYPE, CommandKind.PRESS])

        drag_cmds = convert_computer_use_action(
            ComputerUseAction("drag_and_drop", {"x": 100, "y": 200, "destination_x": 600, "destination_y": 800}),
            frame_width_px=1000,
            frame_height_px=1000,
        )
        self.assertEqual(drag_cmds[0].args, {"x1": 100, "y1": 200, "x2": 600, "y2": 800})


class TestPointerAndGrounding(unittest.IsolatedAsyncioTestCase):
    def test_dexter_tls_policy(self) -> None:
        validate_dexter_url("ws://127.0.0.1:9000/ws")
        validate_dexter_url("wss://gpu.example.com/ws")
        with self.assertRaises(ValueError):
            validate_dexter_url("ws://gpu.example.com/ws", allow_cleartext=False)
        validate_dexter_url("ws://gpu.example.com/ws", allow_cleartext=True)

    async def test_hybrid_resolver_and_proximity_guard(self) -> None:
        resolver = TargetResolver(proximity_radius_px=40.0)
        els = [
            AXElement(ref=1, role="AXSecureTextField", label="Password", frame=(10, 10, 200, 30), secure=True),
            AXElement(ref=2, role="AXButton", label="Apply Changes", frame=(100, 200, 120, 36)),
        ]
        # Secure field must NEVER be matched
        self.assertIsNone(await resolver.find("Password", elements=els))

        self.assertIsNone(await resolver.find("Apply", elements=els[1:], role="AXButton"))
        hit = await resolver.find("Apply Changes", elements=els[1:], role="AXButton")
        assert hit is not None
        self.assertEqual(hit.element_ref, 2)
        self.assertEqual(hit.source, "ax_exact")
        self.assertTrue(resolver.is_coordinate_grounded(165, 220))
        self.assertFalse(resolver.is_coordinate_grounded(500, 500))


if __name__ == "__main__":
    unittest.main()
