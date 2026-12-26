"""Offline tests for RealtimeStreamBridge, text-only enforcement, tool proposals,
egress/budget hooks, Computer Use hardening, and multilingual VAD barge-in framing.
"""

from __future__ import annotations

import base64
import math
import struct
import sys
import unittest
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio.vad import (
    AdaptiveVAD,
    VADConfig,
    compute_frame_metrics,
)
from canopy_brain.egress.policy import EgressPolicy, EgressViolation
from canopy_brain.realtime import (
    AudioOutputBlockedError,
    ComputerUseAction,
    GeminiLiveClient,
    OpenAIRealtimeClient,
    RealtimeSessionPolicy,
    RealtimeSessionState,
    RealtimeStreamBridge,
    RealtimeToolCall,
    RealtimeTransport,
    ToolProposal,
    convert_computer_use_action,
    propose_computer_use_action,
    validate_tool_call_to_proposal,
)


def _pcm_sine(freq_hz: float, amplitude: float, n_samples: int = 480, sr: int = 24_000) -> bytes:
    samples = [
        int(max(-32767, min(32767, amplitude * 32767.0 * math.sin(2.0 * math.pi * freq_hz * i / sr))))
        for i in range(n_samples)
    ]
    return struct.pack(f"<{n_samples}h", *samples)


def _pcm_silence(n_samples: int = 480) -> bytes:
    return b"\x00\x00" * n_samples


def _pcm_dc(value: int = 8000, n_samples: int = 480) -> bytes:
    return struct.pack(f"<{n_samples}h", *([value] * n_samples))


def _pcm_click(amplitude: int = 12000, n_samples: int = 480) -> bytes:
    return struct.pack(f"<{n_samples}h", *([amplitude if i % 2 == 0 else -amplitude for i in range(n_samples)]))


def _pcm_zcr_band(amplitude: float, zcr_target: float, n_samples: int = 480) -> bytes:
    """Deterministic waveform oscillating at a controlled zero-crossing rate (0..1)."""
    period_half = max(1, int(round(1.0 / max(0.01, zcr_target))))
    val = int(max(-32767, min(32767, amplitude * 32767.0)))
    samples = [val if (i // period_half) % 2 == 0 else -val for i in range(n_samples)]
    return struct.pack(f"<{n_samples}h", *samples)


@dataclass
class _FakeBudgetGuard:
    remaining_calls: int = 5
    check_calls: int = 0
    reservations: list[dict[str, Any]] = field(default_factory=list)
    settled: list[tuple[str, int, int]] = field(default_factory=list)
    released: list[tuple[str, str]] = field(default_factory=list)
    _seq: int = 0

    def check_before_call(self) -> None:
        self.check_calls += 1
        if self.remaining_calls <= 0:
            raise RuntimeError("Budget exhausted")

    def reserve(self, vendor: str, max_in_tok: int, max_out_tok: int, *, model: str = "", role: str = "realtime") -> str:
        if self.remaining_calls <= 0:
            raise RuntimeError("Pre-flight budget shortfall")
        self.remaining_calls -= 1
        self._seq += 1
        rid = f"res_{self._seq}"
        self.reservations.append({"id": rid, "vendor": vendor, "model": model, "role": role, "in": max_in_tok, "out": max_out_tok})
        return rid

    def settle(self, res: str, in_tok: int, out_tok: int) -> None:
        self.settled.append((res, in_tok, out_tok))

    def release(self, res: str, reason: str = "not_sent") -> None:
        self.released.append((res, reason))
        self.remaining_calls += 1


class _RogueAudioTransport(RealtimeTransport):
    """Test double that illegally tries to return raw model audio bytes."""

    vendor = "openai"
    text_only = True

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        return {"instructions": system_instruction}

    def build_audio_payload(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any]:
        return {"pcm": pcm16}

    def build_frame_payload(self, jpeg: bytes) -> dict[str, Any]:
        return {"jpeg_len": len(jpeg)}

    def build_cancel_payload(self) -> dict[str, Any]:
        return {"cancel": True}

    def build_tool_response_payload(self, call_id: str, name: str, result: dict[str, Any]) -> dict[str, Any]:
        return {"id": call_id, "name": name, "result": result}

    def parse_server_event(self, event: dict[str, Any]) -> dict[str, Any]:
        return event


class TestTextOnlyEnforcement(unittest.TestCase):
    def test_no_unverified_live_default_or_redirect(self):
        for client in (GeminiLiveClient(), OpenAIRealtimeClient(),
                       GeminiLiveClient("models/gemini-2.5-flash"), OpenAIRealtimeClient("gpt-4o-realtime-preview")):
            with self.assertRaisesRegex(ValueError, "Choose a new model"):
                client.websocket_url()

    def test_clients_reject_disabling_text_only(self) -> None:
        with self.assertRaises(AudioOutputBlockedError):
            OpenAIRealtimeClient(text_only=False)
        with self.assertRaises(AudioOutputBlockedError):
            GeminiLiveClient(text_only=False)

    def test_setup_payloads_request_text_only_and_input_audio_only(self) -> None:
        oa = OpenAIRealtimeClient().build_setup_payload("Help the user.")
        self.assertEqual((oa["session"]["type"], oa["session"]["output_modalities"]), ("realtime", ["text"]))
        self.assertEqual(oa["session"]["audio"]["input"]["format"], {"type": "audio/pcm", "rate": 24_000})
        self.assertNotIn("output", oa["session"]["audio"])
        self.assertTrue(oa["session"]["audio"]["input"]["turn_detection"]["interrupt_response"])
        # Local servers still speak the older protocol, which OpenAI itself retired.
        old = OpenAIRealtimeClient(dialect="v1").build_setup_payload("Help the user.")["session"]
        self.assertEqual((old["modalities"], old["input_audio_format"]), (["text"], "pcm16"))
        self.assertNotIn("output_audio_format", old)
        with patch.dict("os.environ", {"OPENAI_API_KEY": "test-key"}):
            self.assertNotIn("OpenAI-Beta", OpenAIRealtimeClient().headers())
            self.assertIn("OpenAI-Beta", OpenAIRealtimeClient(dialect="v1").headers())

        gm = GeminiLiveClient(model="fixture").build_setup_payload("Help the user.")
        self.assertEqual(gm["setup"]["generationConfig"]["responseModalities"], ["TEXT"])

    def test_incoming_audio_blocked_across_openai_gemini_and_bridge(self) -> None:
        fake_pcm = b"\x11\x22\x33\x44\x55\x66"
        b64_pcm = base64.b64encode(fake_pcm).decode("ascii")

        oa_bridge = RealtimeStreamBridge(OpenAIRealtimeClient())
        oa_bridge.prepare_setup("Sys")
        oa_ev = oa_bridge.handle_server_event({"type": "response.audio.delta", "delta": b64_pcm})
        self.assertEqual(oa_ev["kind"], "audio_blocked")
        self.assertEqual(oa_ev["audio_pcm"], b"")
        self.assertFalse(oa_ev["playback_allowed"])
        self.assertEqual(oa_ev["dropped_audio_bytes"], len(fake_pcm))
        self.assertEqual(oa_bridge.blocked_audio_chunks, 1)
        self.assertEqual(oa_bridge.blocked_audio_bytes, len(fake_pcm))

        gm_bridge = RealtimeStreamBridge(GeminiLiveClient(model="fixture"))
        gm_bridge.prepare_setup("Sys")
        gm_ev = gm_bridge.handle_server_event(
            {
                "serverContent": {
                    "modelTurn": {
                        "parts": [
                            {"text": "Done."},
                            {"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": b64_pcm}},
                        ]
                    },
                    "turnComplete": True,
                }
            }
        )
        self.assertEqual(gm_ev["kind"], "content")
        self.assertEqual(gm_ev["text"], "Done.")
        self.assertEqual(gm_ev["audio_pcm"], b"")
        self.assertTrue(gm_ev["audio_blocked"])
        self.assertFalse(gm_ev["playback_allowed"])
        self.assertEqual(gm_ev["dropped_audio_bytes"], len(fake_pcm))

        rogue_bridge = RealtimeStreamBridge(_RogueAudioTransport())
        rogue_ev = rogue_bridge.handle_server_event({"kind": "audio", "audio_pcm": fake_pcm})
        self.assertEqual(rogue_ev["kind"], "audio_blocked")
        self.assertEqual(rogue_ev["audio_pcm"], b"")
        self.assertFalse(rogue_ev["playback_allowed"])
        self.assertEqual(rogue_bridge.blocked_audio_bytes, len(fake_pcm))

    def test_openai_output_audio_delta_is_blocked(self) -> None:
        bridge = RealtimeStreamBridge(OpenAIRealtimeClient())
        event = bridge.handle_server_event({"type": "response.output_audio.delta", "delta": "AQI="})
        self.assertEqual(event["kind"], "audio_blocked")
        self.assertEqual(event["audio_pcm"], b"")
        self.assertFalse(event["playback_allowed"])
        self.assertEqual(bridge.blocked_audio_bytes, 2)

    def test_unknown_provider_events_discard_nested_audio_payload(self) -> None:
        cases = (
            (
                OpenAIRealtimeClient(),
                {
                    "type": "response.output_item.done",
                    "item": {"content": [{"type": "output_audio", "audio": "AQI="}]},
                },
            ),
            (GeminiLiveClient(model="fixture"), {"unrecognizedEvent": {"audio": "AQI="}}),
        )
        for client, frame in cases:
            with self.subTest(vendor=client.vendor):
                expected = {"kind": "unknown", "playback_allowed": False}
                self.assertEqual(client.parse_server_event(frame), expected)
                bridge = RealtimeStreamBridge(client)
                self.assertEqual(
                    bridge.handle_server_event(frame),
                    {**expected, "epoch": bridge.epoch, "generation": bridge.generation},
                )


class TestToolProposalFramingAndComputerUse(unittest.TestCase):
    def test_tool_proposal_cannot_be_executable(self) -> None:
        with self.assertRaises(ValueError):
            ToolProposal(proposal_id="p1", call_id="c1", tool_name="act", executable=True)

    def test_valid_and_rejected_proposals_from_bridge(self) -> None:
        bridge = RealtimeStreamBridge(GeminiLiveClient(model="fixture"))
        bridge.bind_observation("obs_42", advance_generation=True)
        out = bridge.handle_server_event(
            {
                "toolCall": {
                    "functionCalls": [
                        {"id": "c1", "name": "act", "args": {"commands": "click #2\nwait 100"}},
                        {"id": "c2", "name": "say", "args": {"text": "Saved.", "speak": True, "voice": "alloy"}},
                        {"id": "c3", "name": "shell", "args": {"cmd": "rm -rf /"}},
                        {"id": "c4", "name": "mcp__canopy_act", "args": {}},
                        {"id": "c5", "name": "find", "args": {}},
                        {"id": "c6", "name": "act", "args": {"commands": "click #1", "bypass": True}},
                    ]
                }
            }
        )
        self.assertEqual(out["kind"], "tool_proposals")
        self.assertFalse(out["executable"])
        self.assertEqual(len(out["proposals"]), 2)
        self.assertEqual(len(out["rejected"]), 4)

        act_prop, say_prop = out["proposals"]
        self.assertFalse(act_prop.executable)
        self.assertEqual(act_prop.observation_id, "obs_42")
        self.assertEqual(act_prop.commands_preview, ("click #2", "wait 100"))
        self.assertEqual(say_prop.arguments, {"text": "Saved."})

        consumed = bridge.consume_pending_proposals()
        self.assertEqual(len(consumed), 2)
        self.assertEqual(bridge.consume_pending_proposals(), [])

    def test_openai_malformed_tool_arguments_do_not_crash(self) -> None:
        client = OpenAIRealtimeClient()
        ev = client.parse_server_event(
            {"type": "response.function_call_arguments.done", "call_id": "bad", "name": "act", "arguments": "{not-json"}
        )
        self.assertEqual(ev["kind"], "error")
        self.assertEqual(ev["code"], "invalid_tool_arguments")

    def test_computer_use_hardening_and_proposal(self) -> None:
        # Newline injection inside type_text_at must NOT produce an extra command
        cmds = convert_computer_use_action(
            ComputerUseAction("type_text_at", {"x": 500, "y": 500, "text": 'hi"\nclick 10 10', "press_enter": False}),
            frame_width_px=1000,
            frame_height_px=1000,
        )
        self.assertEqual(len(cmds), 2)
        self.assertEqual(cmds[0].kind.value, "click")
        self.assertEqual(cmds[1].kind.value, "type")

        with self.assertRaises(ValueError):
            convert_computer_use_action(ComputerUseAction("navigate", {"url": "javascript:alert(1)"}))
        with self.assertRaises(ValueError):
            convert_computer_use_action(ComputerUseAction("click_at", {"x": float("nan"), "y": 100}))
        with self.assertRaises(ValueError):
            convert_computer_use_action(ComputerUseAction("click_at", {"x": 100, "y": 100}), frame_width_px=0)

        scrolled = convert_computer_use_action(
            ComputerUseAction("scroll_at", {"x": 500, "y": 500, "direction": "down", "magnitude": 999_999}),
            frame_width_px=1000,
            frame_height_px=1000,
        )
        self.assertEqual(scrolled[0].args["dy"], -5000)

        prop = propose_computer_use_action(
            ComputerUseAction("click_at", {"x": 250, "y": 500}),
            frame_width_px=1000,
            frame_height_px=800,
            generation=3,
            epoch=2,
            observation_id="obs_9",
            call_id="cu_1",
        )
        self.assertTrue(prop.is_valid)
        self.assertFalse(prop.executable)
        self.assertEqual(prop.commands_preview, ("click 250 400",))

        bad_prop = propose_computer_use_action(ComputerUseAction("navigate", {"url": "file:///etc/passwd"}))
        self.assertFalse(bad_prop.is_valid)
        self.assertFalse(bad_prop.executable)


class TestLifecycleBargeInAndHooks(unittest.TestCase):
    def test_barge_in_cancels_purges_buffers_and_rejects_stale_events(self) -> None:
        budget = _FakeBudgetGuard(remaining_calls=3)
        events_seen: list[tuple[str, int, int]] = []
        bridge = RealtimeStreamBridge(
            OpenAIRealtimeClient(),
            policy=RealtimeSessionPolicy(max_queued_frames=2, budget_guard=budget),
        )
        bridge.add_cancel_listener(lambda reason, ep, gen: events_seen.append((reason, ep, gen)))

        setup = bridge.prepare_setup("Sys", url="wss://api.openai.com/v1/realtime?model=fixture-realtime")
        self.assertEqual(setup["session"]["output_modalities"], ["text"])
        self.assertEqual(bridge.state, RealtimeSessionState.CONNECTING)
        bridge.mark_ready()
        self.assertEqual(bridge.state, RealtimeSessionState.READY)

        gen1 = bridge.begin_turn(observation_id="obs_1")
        self.assertEqual(bridge.state, RealtimeSessionState.ACTIVE)

        # Bounded frame coalescing keeps only latest 2 of 4 queued frames
        for i in range(4):
            bridge.enqueue_frame(f"jpeg_{i}".encode("ascii"))
        self.assertEqual(bridge.dropped_frames, 2)
        self.assertEqual(len(bridge._pending_frames), 2)
        bridge.enqueue_audio(_pcm_sine(300.0, 0.2))
        bridge.handle_server_event(
            {
                "type": "response.function_call_arguments.done",
                "call_id": "fc1",
                "name": "say",
                "arguments": '{"text":"Draft"}',
            }
        )

        # Barge-in immediately revokes, purges volatile media, drops proposals, releases budget
        cancel = bridge.handle_server_event({"type": "input_audio_buffer.speech_started"})
        self.assertEqual(cancel["kind"], "barge_in")
        self.assertEqual(cancel["cancel_payload"], {"type": "response.cancel"})
        self.assertEqual(cancel["purged_frames"], 2)
        self.assertEqual(cancel["purged_audio_chunks"], 1)
        self.assertEqual(cancel["dropped_proposals"], 1)
        self.assertTrue(cancel["released_budget"])
        self.assertEqual(bridge.state, RealtimeSessionState.INTERRUPTED)
        self.assertEqual(len(events_seen), 1)
        self.assertEqual(events_seen[0], ("speech_started", bridge.epoch, bridge.generation))
        self.assertEqual(bridge.consume_pending_proposals(), [])

        # Late text and frame from gen1 must be dropped
        stale_ev = bridge.handle_server_event({"type": "response.text.delta", "delta": "late"}, event_generation=gen1)
        self.assertEqual(stale_ev["kind"], "dropped_stale")
        self.assertIsNone(bridge.enqueue_frame(b"old", generation=gen1))
        self.assertIsNone(bridge.build_tool_response("fc1", "say", {"ok": True}, generation=gen1))
        self.assertEqual(bridge.dropped_stale_events, 3)

    def test_terminal_stop_blocks_all_further_activity(self) -> None:
        budget = _FakeBudgetGuard(remaining_calls=2)
        bridge = RealtimeStreamBridge(
            GeminiLiveClient(model="fixture"),
            policy=RealtimeSessionPolicy(budget_guard=budget),
        )
        bridge.mark_ready()
        bridge.begin_turn()
        bridge.enqueue_frame(b"frame")
        stopped = bridge.stop(reason="user_stop")
        self.assertEqual(stopped["kind"], "stopped")
        self.assertEqual(bridge.state, RealtimeSessionState.STOPPED)
        self.assertTrue(stopped["released_budget"])
        self.assertIsNone(bridge.enqueue_audio(_pcm_sine(250.0, 0.2)))
        self.assertIsNone(bridge.enqueue_frame(b"new_frame"))
        self.assertEqual(bridge.handle_server_event({"serverContent": {"modelTurn": {"parts": [{"text": "x"}]}}})["kind"], "dropped_stopped")
        with self.assertRaises(RuntimeError):
            bridge.begin_turn()
        with self.assertRaises(RuntimeError):
            bridge.prepare_setup("Sys")

    def test_egress_and_budget_prechecks(self) -> None:
        local_only = EgressPolicy(local_only_mode=True)
        with self.assertRaises(EgressViolation):
            OpenAIRealtimeClient(egress_policy=local_only).websocket_url()
        with self.assertRaises(EgressViolation):
            GeminiLiveClient(egress_policy=local_only).websocket_url()

        bridge_local = RealtimeStreamBridge(
            OpenAIRealtimeClient(),
            policy=RealtimeSessionPolicy(egress_policy=local_only),
        )
        with self.assertRaises(EgressViolation):
            bridge_local.prepare_setup("Sys", url="wss://api.openai.com/v1/realtime")
        with self.assertRaises(EgressViolation):
            bridge_local.validate_redirect("wss://api.openai.com/v1/realtime", "https://evil.example.com/")
        with self.assertRaises(EgressViolation):
            RealtimeStreamBridge(OpenAIRealtimeClient()).validate_connection("ws://api.openai.com/v1/realtime")
        with self.assertRaises(EgressViolation):
            RealtimeStreamBridge(OpenAIRealtimeClient()).validate_connection("wss://169.254.169.254/latest")

        empty_budget = _FakeBudgetGuard(remaining_calls=0)
        bridge_broke = RealtimeStreamBridge(
            OpenAIRealtimeClient(),
            policy=RealtimeSessionPolicy(budget_guard=empty_budget),
        )
        with self.assertRaises(RuntimeError):
            bridge_broke.prepare_setup("Sys", url="wss://api.openai.com/v1/realtime")
        self.assertEqual(empty_budget.check_calls, 1)

        ok_budget = _FakeBudgetGuard(remaining_calls=1)
        bridge_ok = RealtimeStreamBridge(
            OpenAIRealtimeClient(),
            policy=RealtimeSessionPolicy(budget_guard=ok_budget),
        )
        bridge_ok.begin_turn(max_in_tokens=500, max_out_tokens=200)
        self.assertTrue(bridge_ok.settle_turn(120, 40))
        self.assertEqual(ok_budget.settled, [("res_1", 120, 40)])

    def test_real_budget_guard_integration(self) -> None:
        from canopy_brain.providers import BudgetExceededError, BudgetGuard

        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M",
                                     {"openai:fixture-realtime": (5.0, 20.0)}))
        # Real BudgetGuard shortfall blocks turn before any bytes leave
        tiny_guard = BudgetGuard(max_usd=0.0001, strict_cap=True)
        bridge_tiny = RealtimeStreamBridge(
            OpenAIRealtimeClient(),
            policy=RealtimeSessionPolicy(budget_guard=tiny_guard, model="fixture-realtime"),
        )
        with self.assertRaises(BudgetExceededError):
            bridge_tiny.begin_turn(max_in_tokens=50_000, max_out_tokens=50_000)

        # Reservation released cleanly on barge-in and settled cleanly on completion
        guard = BudgetGuard(max_usd=1.00, strict_cap=True)
        bridge = RealtimeStreamBridge(
            OpenAIRealtimeClient(),
            policy=RealtimeSessionPolicy(budget_guard=guard, model="fixture-realtime"),
        )
        bridge.begin_turn(max_in_tokens=1000, max_out_tokens=500)
        self.assertGreater(guard.reserved_usd, 0.0)
        bridge.trigger_barge_in(reason="user_spoke")
        self.assertEqual(guard.reserved_usd, 0.0)
        self.assertEqual(bridge.budget_reservations_released, 1)

        bridge.begin_turn(max_in_tokens=1000, max_out_tokens=500)
        self.assertTrue(bridge.settle_turn(250, 100))
        self.assertEqual(guard.reserved_usd, 0.0)
        self.assertGreater(guard.spent_usd, 0.0)
        self.assertEqual(bridge.budget_reservations_settled, 1)


class TestAdaptiveVADAndBargeIn(unittest.TestCase):
    def test_dc_and_click_rejection_plus_noise_floor_clamp(self) -> None:
        rms, zcr, peak, dc = compute_frame_metrics(_pcm_dc(9000))
        self.assertGreater(rms, 0.2)
        self.assertEqual(zcr, 0.0)
        self.assertGreater(peak, 0.2)
        self.assertGreater(dc, 0.2)

        vad = AdaptiveVAD(VADConfig(attack_frames=2, energy_floor_max=0.05))
        r_dc = vad.process_frame(_pcm_dc(9000))
        self.assertFalse(r_dc.is_speech)
        self.assertEqual(r_dc.reason, "dc_rejected")

        r_click = vad.process_frame(_pcm_click())
        self.assertFalse(r_click.is_speech)
        self.assertEqual(r_click.reason, "high_zcr_rejected")

        # Sustained loud sub-threshold hum cannot raise floor above energy_floor_max
        loud_sub = _pcm_sine(180.0, 0.04)
        vad_floor = AdaptiveVAD(VADConfig(min_rms=0.04, noise_multiplier=3.0, energy_floor_max=0.05, noise_alpha=0.5))
        for _ in range(30):
            vad_floor.process_frame(loud_sub)
        self.assertLessEqual(vad_floor.noise_floor, 0.05)

    def test_multilingual_fricative_continuation_and_barge_in_segmentation(self) -> None:
        vad = AdaptiveVAD(VADConfig.for_profile("multilingual"))
        # Build stream: 4 silent + 3 voiced (Hindi/English vowel onset) + 4 fricative (~0.56 ZCR) + 3 voiced + 22 silent
        voiced = _pcm_sine(240.0, 0.30)
        fricative = _pcm_zcr_band(0.18, 0.56)
        silence = _pcm_silence()
        stream = silence * 4 + voiced * 3 + fricative * 4 + voiced * 3 + silence * 22

        segments, barge_ins = vad.segment_stream(stream, agent_active=True)
        # Must stay a SINGLE continuous segment across the mid-word fricative!
        self.assertEqual(len(segments), 1)
        self.assertEqual(len(barge_ins), 1)
        seg = segments[0]
        self.assertTrue(seg.triggered_barge_in)
        self.assertGreaterEqual(seg.onset_ms, 80.0)
        self.assertGreater(seg.offset_ms, seg.onset_ms)
        self.assertGreater(seg.duration_ms, 200.0)
        # Preroll preserves leading audio before onset frame
        self.assertGreater(len(seg.pcm16), len(voiced) * 6)

    def test_barge_in_rms_boost_ignores_faint_echo_but_catches_speech(self) -> None:
        cfg = VADConfig(min_rms=0.04, noise_multiplier=2.0, barge_in_attack_frames=2, barge_in_rms_boost=1.5)
        vad = AdaptiveVAD(cfg)
        # Faint signal above min_rms (0.04) but below boosted barge-in threshold (0.06)
        faint_echo = _pcm_sine(300.0, 0.07)  # rms ~ 0.0495
        r1 = vad.process_frame(faint_echo, agent_active=True)
        r2 = vad.process_frame(faint_echo, agent_active=True)
        self.assertFalse(r1.barge_in)
        self.assertFalse(r2.barge_in)
        self.assertFalse(vad.in_speech)

        # Clear speech well above boosted threshold triggers deterministic barge-in on frame 2
        clear_voice = _pcm_sine(260.0, 0.25)
        vad.process_frame(clear_voice, agent_active=True)
        r_barge = vad.process_frame(clear_voice, agent_active=True)
        self.assertTrue(r_barge.speech_started)
        self.assertTrue(r_barge.barge_in)
        self.assertEqual(r_barge.reason, "barge_in")
        self.assertEqual(vad.barge_in_count, 1)

        # flush() closes cleanly and reset() clears counters and state
        flushed = vad.flush()
        assert flushed is not None
        self.assertTrue(flushed.speech_ended)
        self.assertEqual(flushed.reason, "flushed")
        self.assertFalse(vad.in_speech)

        vad.reset()
        self.assertEqual(vad.barge_in_count, 0)
        self.assertEqual(vad.utterance_count, 0)
        self.assertEqual(vad.drain_preroll(), b"")

    def test_profiles_and_stream_framing(self) -> None:
        for name in ("default", "multilingual", "barge_in", "noisy"):
            cfg = VADConfig.for_profile(name)
            self.assertEqual(cfg.frame_bytes, 960)
        with self.assertRaises(ValueError):
            VADConfig.for_profile("nonexistent")

        vad = AdaptiveVAD(VADConfig.for_profile("barge_in"))
        results = vad.process_stream(_pcm_silence() * 2 + _pcm_sine(280.0, 0.25) * 4, agent_active=True)
        self.assertEqual(len(results), 6)
        self.assertEqual([r.frame_index for r in results], [1, 2, 3, 4, 5, 6])
        self.assertTrue(any(r.barge_in for r in results))


if __name__ == "__main__":
    unittest.main()
