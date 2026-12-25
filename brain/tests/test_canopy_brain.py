"""Comprehensive unit & integration test suite for Canopy Brain v2.0."""

from __future__ import annotations

import asyncio
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path

import websockets

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain import (
    BudgetGuard,
    ClockSample,
    CommandKind,
    CommandStreamGuard,
    DecisionEngine,
    DecisionKind,
    Envelope,
    ExecutionMode,
    LiveConfig,
    LiveSession,
    LiveState,
    MediaKind,
    ModelRouter,
    PermitIssuer,
    PrivacyShield,
    Routine,
    RoutineEngine,
    RoutineStep,
    SafetyDecision,
    SafetyGate,
    TelemetryRecorder,
    decode_media_frame,
    encode_media_frame,
    make_owner_proof,
    match_instant_command,
    parse_command,
    parse_provider_spec,
    verify_owner_proof,
)
from canopy_brain.mcp_server import CanopyMCPServer
from canopy_brain.protocol import AXElement, DisplayInfo
from canopy_brain.providers import BaseAdapter, BudgetExceededError
from canopy_brain.server import BrainSession, CanopyBrainServer


class TestProtocolAndBinaryFraming(unittest.TestCase):
    def test_media_frame_roundtrip(self) -> None:
        payload = b"\xff\xd8\xff\xe0FAKEJPEG"
        raw = encode_media_frame(MediaKind.SCREEN_FRAME, payload, seq=42, ts=1234.5)
        self.assertEqual(len(raw), 13 + len(payload))
        decoded = decode_media_frame(raw)
        self.assertEqual(decoded.kind, MediaKind.SCREEN_FRAME)
        self.assertEqual(decoded.seq, 42)
        self.assertAlmostEqual(decoded.ts, 1234.5)
        self.assertEqual(decoded.payload, payload)

    def test_hmac_owner_proof(self) -> None:
        token = "super-secret-owner-token-123"
        nonce = "A" * 40
        proof = make_owner_proof(token, nonce)
        self.assertTrue(verify_owner_proof(token, nonce, proof))
        self.assertFalse(verify_owner_proof("wrong-token", nonce, proof))
        self.assertFalse(verify_owner_proof(token, "B" * 40, proof))

    def test_display_pixel_to_point(self) -> None:
        disp = DisplayInfo(id=1, width_pt=1512, height_pt=982, scale=2.0, origin=(100.0, 50.0))
        self.assertEqual(disp.pixel_to_point(400, 200), (300.0, 150.0))


class TestCommandsAndStreamGuard(unittest.TestCase):
    def test_parse_rich_commands(self) -> None:
        c1 = parse_command('click #12 right x2')
        assert c1 is not None
        self.assertEqual(c1.kind, CommandKind.CLICK)
        self.assertEqual(c1.element_ref, 12)
        self.assertEqual(c1.args["button"], "right")
        self.assertEqual(c1.args["count"], 2)

        c2 = parse_command('box #4 "Search field" color=cyan keep @search_box')
        assert c2 is not None
        self.assertEqual(c2.kind, CommandKind.BOX)
        self.assertEqual(c2.element_ref, 4)
        self.assertEqual(c2.draw_id, "search_box")
        self.assertTrue(c2.options["keep"])
        self.assertEqual(c2.options["color"], "cyan")

        c3 = parse_command('step 1 120 80 "Click here" color=#00FFAA')
        assert c3 is not None
        self.assertEqual(c3.kind, CommandKind.STEP)
        self.assertEqual(c3.args["k"], 1)

    def test_stream_guard_deduplicates_retried_clicks_and_caps_draws(self) -> None:
        guard = CommandStreamGuard(max_draws_per_turn=2, dedupe_window_s=2.0)
        c_click = parse_command("click 100 200")
        assert c_click is not None
        self.assertEqual(guard.check(c_click, now=10.0), (True, None))
        ok, reason = guard.check(c_click, now=10.5)
        self.assertFalse(ok)
        self.assertIn("duplicate_click_suppressed", reason or "")
        # After dedupe window expires, click is allowed again
        self.assertEqual(guard.check(c_click, now=13.0), (True, None))

        d1 = parse_command('circle 10 20 30 @c1')
        d2 = parse_command('circle 40 50 30 @c2')
        d3 = parse_command('circle 70 80 30 @c3')
        assert d1 and d2 and d3
        self.assertTrue(guard.check(d1, now=20.0)[0])
        self.assertTrue(guard.check(d2, now=20.1)[0])
        self.assertFalse(guard.check(d3, now=20.2)[0])


class TestInstantMultilingual(unittest.TestCase):
    def test_english_hindi_hinglish(self) -> None:
        m_hi = match_instant_command("कैलकुलेटर खोलो")
        assert m_hi is not None
        self.assertEqual(m_hi.language, "hi")
        self.assertEqual(m_hi.commands[0].args["target"], "Calculator")

        m_hinglish = match_instant_command("Chrome kholo")
        assert m_hinglish is not None
        self.assertEqual(m_hinglish.language, "hi-Latn")
        self.assertEqual(m_hinglish.commands[0].args["target"], "Google Chrome")

        m_split = match_instant_command("Open TextEdit left and Safari right")
        assert m_split is not None
        self.assertEqual(m_split.intent, "split_apps")
        self.assertEqual(len(m_split.commands), 5)

        m_follow = match_instant_command("Move it to the left", last_app="Notes")
        assert m_follow is not None
        self.assertEqual(m_follow.commands[0].args["app"], "Notes")


class TestSafetyPrivacyAndPermits(unittest.TestCase):
    def test_safety_gate_blocks_rm_rf_and_secure_fields(self) -> None:
        gate = SafetyGate(confirmations_enabled=True, drive_consent=True, target_app="Directory")
        bad_type = parse_command('type "rm -rf /"')
        assert bad_type is not None
        res = gate.evaluate(bad_type, mode=ExecutionMode.DRIVE)
        self.assertEqual(res.decision, SafetyDecision.DENY)
        self.assertIn("destructive_rm", res.reason)

        secure_el = {1: AXElement(ref=1, role="AXSecureTextField", label="Password", frame=(0, 0, 100, 24), secure=True)}
        draw_over_pw = parse_command("box #1")
        assert draw_over_pw is not None
        res_pw = gate.evaluate(draw_over_pw, mode=ExecutionMode.GUIDE, elements=secure_el)
        self.assertEqual(res_pw.decision, SafetyDecision.DENY)

        send_el = {2: AXElement(ref=2, role="AXButton", label="Send Email", frame=(0, 0, 80, 30))}
        press_send = parse_command("ax_press #2")
        assert press_send is not None
        res_send = gate.evaluate(press_send, mode=ExecutionMode.BACKGROUND, elements=send_el)
        self.assertEqual(res_send.decision, SafetyDecision.CONFIRM)

    def test_privacy_shield_scrubs_secrets(self) -> None:
        shield = PrivacyShield()
        text = "Use key sk-1234567890abcdefghijklmnop and OTP: 482910 and PAN ABCDE1234F"
        scrubbed, counts = shield.scrub_text(text)
        self.assertNotIn("sk-1234567890", scrubbed)
        self.assertNotIn("482910", scrubbed)
        self.assertNotIn("ABCDE1234F", scrubbed)
        self.assertEqual(counts["openai_key"], 1)
        self.assertEqual(counts["otp_code"], 1)
        self.assertEqual(counts["india_pan"], 1)

    def test_permit_single_use_and_revocation(self) -> None:
        issuer = PermitIssuer(ttl_s=10.0)
        p = issuer.issue(session_id="s1", cmd_id="0001", target_app="Notes", frame_seq=7, now=100.0)
        self.assertEqual(issuer.consume(p, now=101.0), (True, None))
        # Replay must fail
        self.assertEqual(issuer.consume(p, now=101.1), (False, "permit_replayed"))
        # Session kill-switch revokes all future permits
        p2 = issuer.issue(session_id="s1", cmd_id="0002", target_app="Notes", frame_seq=8, now=101.0)
        issuer.revoke_session("s1")
        self.assertEqual(issuer.consume(p2, now=101.5), (False, "permit_session_revoked"))


class TestRoutinesAndRouter(unittest.IsolatedAsyncioTestCase):
    async def test_self_healing_routine_and_injection_guard(self) -> None:
        eng = RoutineEngine()
        r = Routine(
            name="find contact",
            target_app="Directory",
            request_template="Find {{input}}",
            steps=[
                RoutineStep(action="type", role="AXTextField", label="Search", text="{{input}}"),
                RoutineStep(action="press", role="AXButton", label="Go"),
                RoutineStep(action="verify", text="Results for {{input}}"),
            ],
        )
        eng.register(r)
        # Control was renamed from "Search" -> "Search Contacts" (fuzzy self-healing!)
        live_elements = [
            AXElement(ref=1, role="AXTextField", label="Search Contacts", frame=(10, 10, 200, 30)),
            AXElement(ref=2, role="AXButton", label="Go", frame=(220, 10, 60, 30)),
        ]
        res = eng.resolve(r, elements=live_elements, param="Jev")
        self.assertFalse(res.needs_planner_handoff)
        self.assertEqual(len(res.commands), 3)
        self.assertEqual(len(res.healed_bindings), 1)

        with self.assertRaises(ValueError):
            eng.resolve(r, elements=live_elements, param="Jev\nclick 1 1")

    def test_routine_types_backslashes_and_quotes_exactly(self) -> None:
        elements = [AXElement(ref=1, role="AXTextField", label="Path", frame=(10, 10, 200, 30))]
        value = 'C:\\new "a\\\\b" c:\\'
        for text, param in (("{{input}}", value), (value, "")):
            routine = Routine(
                name="save path",
                target_app="Directory",
                request_template="Save {{input}}",
                steps=[RoutineStep(action="type", role="AXTextField", label="Path", text=text)],
            )
            res = RoutineEngine().resolve(routine, elements=elements, param=param)
            self.assertEqual(res.commands[0].args["value"], value)

    async def test_router_failover_and_budget_cap(self) -> None:
        class BrokenAdapter(BaseAdapter):
            async def stream_lines(self, *, prompt: str, system: str = "", frame_jpeg: bytes | None = None):
                raise RuntimeError("simulated outage")
                yield ""  # pragma: no cover

        from planner_fixture import FakeAdapter
        router = ModelRouter([parse_provider_spec("openai:gpt-6.2-sol"), parse_provider_spec("ollama:fixture")])
        router.adapters[1] = FakeAdapter(router.specs[1])
        router.adapters[0] = BrokenAdapter(router.specs[0])
        provider, lines, _ = await router.stream_plan(prompt="test failover")
        self.assertEqual(provider, "ollama:fixture")
        self.assertTrue(len(lines) >= 2)

        tight = BudgetGuard(max_usd=0.001)
        tight.record("openai:gpt-6.2-sol", 1000, 1000)
        with self.assertRaises(BudgetExceededError):
            tight.check_before_call()


class TestLiveSessionMCPAndWebSocket(unittest.IsolatedAsyncioTestCase):
    async def test_live_session_early_start_and_barge_in(self) -> None:
        live = LiveSession(LiveConfig(early_start_min_words=2))
        live.start()
        self.assertEqual(live.state, LiveState.LISTENING)
        ev = await live.on_partial_transcript("Open Calculator", is_final=False)
        self.assertEqual(ev.kind, "early_action")
        self.assertEqual(ev.data["intent"], "open_app")

        live.state = LiveState.SPEAKING
        barge = live.on_user_barge_in()
        self.assertEqual(barge.kind, "barge_in")
        self.assertEqual(live.state, LiveState.LISTENING)

    async def test_mcp_server_end_to_end(self) -> None:
        mcp = CanopyMCPServer(token="")
        init_resp = await mcp.handle_request({"jsonrpc": "2.0", "id": 1, "method": "initialize"})
        self.assertEqual(init_resp["result"]["serverInfo"]["name"], "canopy-brain")

        call_resp = await mcp.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "canopy_run_task", "arguments": {"text": "कैलकुलेटर खोलो"}},
            }
        )
        self.assertTrue(call_resp["result"]["isError"])
        body = json.loads(call_resp["result"]["content"][0]["text"])
        self.assertEqual(body["code"], "unpaired")
        budget_resp = await mcp.handle_request(
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "canopy_budget", "arguments": {}}}
        )
        self.assertTrue(budget_resp["result"]["isError"])

    async def test_websocket_server_roundtrip(self) -> None:
        token = "local-owner-secret"
        nonce = "N" * 36
        server = CanopyBrainServer(host="127.0.0.1", port=0, owner_token=token)
        async with websockets.serve(server.handle_connection, "127.0.0.1", 0) as ws_srv:
            port = ws_srv.sockets[0].getsockname()[1]
            async with websockets.connect(f"ws://127.0.0.1:{port}/v1/session") as client:
                await client.send(
                    Envelope(
                        "session.create",
                        {
                            "mode": "dry-run",
                            "modes": ["dry-run"],
                            "owner_nonce": nonce,
                            "owner_proof": make_owner_proof(token, nonce),
                        },
                    ).to_json()
                )
                created = Envelope.from_json(await client.recv())
                self.assertEqual(created.type, "session.created")
                self.assertIn("permits.hmac", created.data["capabilities"])

                # Send a binary JPEG frame
                await client.send(encode_media_frame(MediaKind.SCREEN_FRAME, b"\xff\xd8DEMO", seq=1))
                # Run a task
                await client.send(Envelope("input.text.append", {"text": "Open Calculator"}).to_json())
                updated = Envelope.from_json(await client.recv())
                self.assertEqual(updated.type, "task.updated")
                self.assertEqual(updated.data["route"], "instant")
                self.assertEqual(Envelope.from_json(await client.recv()).type, "budget.update")
                await client.send(Envelope("input.text.append", {"text": "Describe this window"}).to_json())
                updated = Envelope.from_json(await client.recv())
                self.assertEqual(updated.type, "task.updated")
                self.assertEqual(updated.data["provider_error"], "no_model")
                self.assertEqual(updated.data["budget"]["calls"], 0)

    def test_telemetry_jsonl_replay(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "runs.jsonl"
            rec = TelemetryRecorder(jsonl_path=path)
            rec.record(ClockSample(cmd_id="0001", command="open Calculator", mode="dry-run", provider="instant:local", ok=True, dispatch_ms=1.2, verification_ms=0.4))
            loaded = TelemetryRecorder.load_jsonl(path)
            self.assertEqual(len(loaded.samples), 1)
            table = loaded.format_table()
            self.assertIn("open Calculator", table)
            self.assertIn("1/1 ok", table)


if __name__ == "__main__":
    unittest.main()
