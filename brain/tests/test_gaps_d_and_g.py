"""Deterministic offline tests for Audit Closure Tests D and G."""

from __future__ import annotations

import asyncio
import json
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio.stt import OpenAIWhisperSTT
from canopy_brain.audio.stream import configured_stt
from canopy_brain.egress.policy import EgressPolicy, EgressViolation
from canopy_brain.goal_check import verify_goal
from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import (
    BudgetExceededError,
    BudgetGuard,
    ModelRouter,
    UnexpectedToolCallError,
    compute_route_digest,
    parse_provider_spec,
)
from canopy_brain.server import BrainSession, CanopyBrainServer


def _sse_response(lines: list[dict], status: int = 200) -> httpx.Response:
    body = "".join(f"data: {json.dumps(line)}\n\n" for line in lines) + "data: [DONE]\n\n"
    return httpx.Response(status, text=body, headers={"content-type": "text/event-stream"})


class TestGapDEgressAndBudget(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {
            "openai:gpt-4o-mini": (2.50, 10.00),
            "openai:gpt-4o-mini-transcribe": (2.50, 10.00),
        }))

    async def test_local_only_blocks_cloud_fallback_when_local_unavailable(self) -> None:
        attempted_urls: list[str] = []

        def handler(request: httpx.Request) -> httpx.Response:
            attempted_urls.append(str(request.url))
            return httpx.Response(503, text="local model unavailable")

        transport = httpx.MockTransport(handler)
        router = ModelRouter(
            [
                parse_provider_spec("ollama:qwen2.5-vl", base_url="http://127.0.0.1:11434/v1"),
                parse_provider_spec("openai:gpt-4o-mini"),
            ],
            local_only=True,
            transport=transport,
        )
        with self.assertRaises(EgressViolation):
            await router.stream_plan(prompt="Check weather")

        self.assertEqual(attempted_urls, ["http://127.0.0.1:11434/v1/chat/completions"])
        # Failed local attempt has its reservation recorded.
        self.assertEqual(router.budget.failed_attempts, 1)
        self.assertEqual(router.budget.reservations[0].status, "failed_pending")

    async def test_redirect_blocked_in_planner_and_stt(self) -> None:
        planner_urls: list[str] = []

        def planner_handler(request: httpx.Request) -> httpx.Response:
            planner_urls.append(str(request.url))
            return httpx.Response(302, headers={"Location": "https://evil.example.com/steal"})

        router = ModelRouter(
            [parse_provider_spec("ollama:qwen2.5-vl", base_url="http://127.0.0.1:11434/v1")],
            local_only=True,
            transport=httpx.MockTransport(planner_handler),
        )
        with self.assertRaises(EgressViolation):
            await router.stream_plan(prompt="Hello", frame_jpeg=b"\xff\xd8fakejpeg")
        self.assertEqual(planner_urls, ["http://127.0.0.1:11434/v1/chat/completions"])

        stt_urls: list[str] = []

        def stt_handler(request: httpx.Request) -> httpx.Response:
            stt_urls.append(str(request.url))
            return httpx.Response(307, headers={"Location": "https://evil.example.com/audio"})

        budget = BudgetGuard(max_usd=1.0)
        stt = OpenAIWhisperSTT(
            egress=EgressPolicy(),
            budget=budget,
            transport=httpx.MockTransport(stt_handler),
        )
        with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-test"}):
            with self.assertRaises(EgressViolation):
                await stt.transcribe(b"\x00\x00" * 4800)
        self.assertEqual(stt_urls, ["https://api.openai.com/v1/audio/transcriptions"])
        self.assertEqual(budget.failed_attempts, 1)
        self.assertGreater(budget.reserved_usd, 0.0)

    def test_configured_stt_local_only_overrides_openai_env(self) -> None:
        with patch.dict(os.environ, {"CANOPY_STT": "openai", "OPENAI_API_KEY": "sk-test"}, clear=True):
            self.assertIsInstance(configured_stt(local_only=False), OpenAIWhisperSTT)
            self.assertIsNone(configured_stt(local_only=True))
            self.assertIsNone(configured_stt(egress=EgressPolicy(local_only_mode=True)))

    async def test_preflight_budget_one_unit_shortfall_blocks_before_send(self) -> None:
        sent = 0

        def handler(request: httpx.Request) -> httpx.Response:
            nonlocal sent
            sent += 1
            return _sse_response([{"choices": [{"delta": {"content": 'done "ok"'}}]}])

        # For openai: (2.50 in, 10.00 out) per 1M.
        prompt = "न" * 30
        system = "文" * 10
        input_allowance = len(prompt.encode("utf-8")) + len(system.encode("utf-8"))
        exact_needed = (input_allowance * 2.50 + 512 * 10.00) / 1_000_000.0
        # One microdollar ($0.000001) short must block BEFORE transmission.
        budget = BudgetGuard(max_usd=exact_needed - 0.000001)
        router = ModelRouter(
            [parse_provider_spec("openai:gpt-4o-mini")],
            budget=budget,
            transport=httpx.MockTransport(handler),
        )
        with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-test"}):
            with self.assertRaises(BudgetExceededError):
                await router.stream_plan(prompt=prompt, system=system)
        self.assertEqual(sent, 0)
        self.assertEqual(budget.calls, 0)

    def test_unpriceable_paid_route_blocked_under_strict_cap(self) -> None:
        budget = BudgetGuard(max_usd=10.0, strict_cap=True)
        with self.assertRaises(BudgetExceededError):
            budget.reserve("unknown_vendor", 100, 100, model="mystery-1")
        self.assertEqual(budget.reserved_usd, 0.0)
        self.assertEqual(budget.calls, 0)

    async def test_failed_billed_attempt_keeps_pending_reservation(self) -> None:
        def handler(request: httpx.Request) -> httpx.Response:
            return httpx.Response(500, text="upstream error")

        budget = BudgetGuard(max_usd=1.0)
        router = ModelRouter(
            [parse_provider_spec("openai:gpt-4o-mini")],
            budget=budget,
            transport=httpx.MockTransport(handler),
        )
        with patch.dict(os.environ, {"OPENAI_API_KEY": "sk-test"}):
            with self.assertRaises(RuntimeError):
                await router.stream_plan(prompt="hello", system="sys")
        report = budget.report()
        self.assertEqual(report["failed_attempts"], 1)
        self.assertEqual(report["pending_reservations"], 1)
        self.assertGreater(report["reserved_usd"], 0.0)
        self.assertLess(report["remaining_usd"], report["max_usd"])

    async def test_verification_role_enforces_local_only_and_egress(self) -> None:
        session = BrainSession(
            providers=[parse_provider_spec("openai:gpt-4o-mini")],
            local_only=True,
            max_cost_usd=1.0,
        )
        session.active_app = "com.apple.TextEdit"
        receipts = [{
            "action": "type",
            "before": "com.apple.TextEdit",
            "after": "com.apple.TextEdit",
            "evidence": "typed",
            "literal_in_goal": True,
            "matching_literal_ids": [0],
            "dictation_clauses": [],
        }]
        with self.assertRaises(EgressViolation):
            await verify_goal(session, 'Write "hello" in TextEdit', receipts, {})


class TestGapGSetupAndIsolation(unittest.IsolatedAsyncioTestCase):
    def test_route_digest_deterministic_and_sensitive_to_changes(self) -> None:
        spec = [parse_provider_spec("ollama:qwen2.5-vl")]
        d1 = compute_route_digest(spec, local_only=True, max_usd=2.0, integration_mode="canopy_uses_planner")
        d2 = compute_route_digest(spec, local_only=True, max_usd=2.0, integration_mode="canopy_uses_planner")
        d_cap = compute_route_digest(spec, local_only=True, max_usd=1.5, integration_mode="canopy_uses_planner")
        d_local = compute_route_digest(spec, local_only=False, max_usd=2.0, integration_mode="canopy_uses_planner")
        d_mode = compute_route_digest(spec, local_only=True, max_usd=2.0, integration_mode="external_agent_uses_canopy")
        self.assertEqual(d1, d2)
        self.assertNotEqual(d1, d_cap)
        self.assertNotEqual(d1, d_local)
        self.assertNotEqual(d1, d_mode)

    def test_server_create_echoes_cap_local_only_and_digest(self) -> None:
        server = CanopyBrainServer(
            providers=[parse_provider_spec("ollama:qwen2.5-vl")],
            max_cost_usd=5.0,
            local_only=False,
        )
        session, reply = server._create(
            {
                "mode": ExecutionMode.DRY_RUN.value,
                "max_spend_usd": 1.25,
                "local_only": True,
                "integration_mode": "canopy_uses_planner",
            },
            websocket=None,
        )
        self.assertEqual(reply["max_spend_usd"], 1.25)
        self.assertTrue(reply["local_only"])
        self.assertEqual(reply["integration_mode"], "canopy_uses_planner")
        self.assertEqual(reply["route_digest"], session.route_digest())

        # Matching digest succeeds on simulated restart.
        _, reply2 = server._create(
            {
                "mode": ExecutionMode.DRY_RUN.value,
                "max_spend_usd": 1.25,
                "local_only": True,
                "expected_route_digest": reply["route_digest"],
            },
            websocket=None,
        )
        self.assertEqual(reply2["route_digest"], reply["route_digest"])

        # Changed cap or route with stale digest is rejected.
        with self.assertRaises(PermissionError):
            server._create(
                {
                    "mode": ExecutionMode.DRY_RUN.value,
                    "max_spend_usd": 3.0,
                    "local_only": True,
                    "expected_route_digest": reply["route_digest"],
                },
                websocket=None,
            )

        # Invalid cap rejected.
        with self.assertRaises(ValueError):
            server._create({"mode": "dry-run", "max_spend_usd": -1.0}, websocket=None)

    async def test_planner_rejects_nested_tool_calls_in_stream(self) -> None:
        def handler(request: httpx.Request) -> httpx.Response:
            return _sse_response([
                {"choices": [{"delta": {"tool_calls": [{"id": "1", "function": {"name": "canopy_act"}}]}}]}
            ])

        router = ModelRouter(
            [parse_provider_spec("ollama:qwen2.5-vl", base_url="http://127.0.0.1:11434/v1")],
            local_only=True,
            transport=httpx.MockTransport(handler),
        )
        with self.assertRaises(UnexpectedToolCallError):
            await router.stream_plan(prompt="Open Calculator")
        self.assertEqual(router.budget.reservations[0].status, "failed_pending")

    async def test_planner_rejects_nested_mcp_command_line(self) -> None:
        def handler(request: httpx.Request) -> httpx.Response:
            return _sse_response([
                {"choices": [{"delta": {"content": 'canopy_act "open Calculator"\n'}}]}
            ])

        router = ModelRouter(
            [parse_provider_spec("ollama:qwen2.5-vl", base_url="http://127.0.0.1:11434/v1")],
            local_only=True,
            transport=httpx.MockTransport(handler),
        )
        with self.assertRaises(UnexpectedToolCallError):
            await router.stream_plan(prompt="Open Calculator")

    async def test_cancelled_planner_call_grants_no_late_authority(self) -> None:
        started = asyncio.Event()

        class SlowLocalAdapter:
            def __init__(self, spec) -> None:
                self.spec = spec

            def endpoint_url(self) -> str:
                return "http://127.0.0.1:11434/v1/chat/completions"

            async def stream_lines(self, *, prompt: str, system: str = "", frame_jpeg: bytes | None = None):
                started.set()
                await asyncio.sleep(5.0)
                yield 'open "Calculator"'

        router = ModelRouter(
            [parse_provider_spec("ollama:qwen2.5-vl", base_url="http://127.0.0.1:11434/v1")],
            local_only=True,
        )
        router.adapters[0] = SlowLocalAdapter(router.specs[0])  # type: ignore[assignment]

        task = asyncio.create_task(router.stream_plan(prompt="Open Calculator"))
        await started.wait()
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task

        self.assertEqual(router.budget.reservations[0].status, "failed_pending")
        self.assertEqual(router.budget.reservations[0].reason, "cancelled")
        self.assertEqual(router._circuits["ollama:qwen2.5-vl"].failures, 0)


if __name__ == "__main__":
    unittest.main()
