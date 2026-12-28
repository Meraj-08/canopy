"""Only synthetic SSE replies and disposable traces. No external provider calls."""
import asyncio
import hashlib
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import AsyncMock, patch

import httpx

from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import InterruptedPlannerReply, parse_provider_spec
from canopy_brain.server import BrainSession
from canopy_brain.usage_capture import UsageRecorder

if __package__:
    from .test_provider_streaming import Body, delta, event, DONE
else:
    from test_provider_streaming import Body, delta, event, DONE


QUESTION = "Describe the layout and explain the visible choices"


def reply(**details):
    usage = dict(prompt_tokens=17, completion_tokens=3, prompt_tokens_details=details)
    return httpx.Response(200, stream=Body(delta('answer "sample planner reply"\nanswer "second"\n'),
                                          event(dict(usage=usage)), DONE))


def fixture(handler, *routes):
    session = BrainSession(providers=[parse_provider_spec(s) for s in routes or ("ollama:a",)])
    session.telemetry = UsageRecorder()
    session.active_app = "com.apple.TextEdit"
    session.update_elements([])
    for adapter in session.router.adapters:
        adapter.transport = httpx.MockTransport(handler)
    return session


class UsageTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {}, clear=True))

    def export(self, session):
        with TemporaryDirectory() as tmp:
            trace, usage = Path(tmp) / "trace.jsonl", Path(tmp) / "usage.json"
            session.telemetry.export(trace, usage, source="fixture")
            data = json.loads(usage.read_bytes())
            self.assertEqual(data["trace_sha256"], hashlib.sha256(trace.read_bytes()).hexdigest())
            self.assertNotIn(QUESTION, usage.read_text())
            self.assertNotIn("sample planner reply", usage.read_text())
            return list(data["attempts"].values())

    async def test_multi_step_fallback(self):
        def handle(request):
            if request.url.port == 11434:
                return httpx.Response(503)
            return reply(cached_tokens=2, cache_write_tokens=1)

        session = fixture(handle, "ollama:a", "vllm:b")
        await session.run_task(QUESTION)
        calls, second = self.export(session)
        self.assertEqual(second, [])
        self.assertEqual([c["model"] for c in calls], ["ollama:a", "vllm:b"])
        self.assertEqual(len({c["call_id"] for c in calls}), 2)
        self.assertIsNone(calls[0]["usage"])
        self.assertEqual(calls[1]["usage"], dict(ordinary_input_tokens=14, cache_read_input_tokens=2,
                                                 cache_creation_input_tokens=1, output_tokens=3))

    async def test_no_retry_with_confirmed_send(self):
        requests = []

        async def handle(request):
            await request.extensions["trace"]("http11.send_request_body.complete", {})
            requests.append(request)
            if len(requests) == 1:
                raise httpx.ReadError("failure")
            return reply(cached_tokens=0, cache_write_tokens=0)

        session = fixture(handle, "openai:gpt-6.2-sol")
        with self.assertRaisesRegex(RuntimeError, "Planner failed .*ReadError"):
            await session.run_task(QUESTION)
        await asyncio.gather(*session.router.close_connections())
        calls, = self.export(session)
        self.assertEqual(len(requests), 1)
        self.assertEqual(len(calls), 1)
        self.assertIsNone(calls[0]["usage"])
        self.assertEqual(session.budget.reservations[0].status, "failed_pending")
        self.assertEqual(session.budget.calls, 1)

    async def test_missing_cache_is_not_zero(self):
        for details in ({}, {"cached_tokens": 0}, {"cache_write_tokens": 0}):
            session = fixture(lambda _: reply(**details))
            await session.run_task(QUESTION)
            calls, _ = self.export(session)
            self.assertIsNone(calls[0]["usage"])
            self.assertEqual(session.budget.input_tokens, 17)

    async def test_partial_failure_preview_and_live(self):
        for live in (False, True):
            session = fixture(lambda _: httpx.Response(200, stream=Body(delta("partial"), httpx.ReadError("x"))))
            if live:
                session.mode = ExecutionMode.DRIVE
                session.desktop = AsyncMock()
                await session.run_task(QUESTION)
            else:
                with self.assertRaises(InterruptedPlannerReply):
                    await session.run_task(QUESTION)
            calls, = self.export(session)
            self.assertEqual(len(calls), 1)
            self.assertIsNone(calls[0]["usage"])
            self.assertFalse(session.telemetry.samples[0].ok)

    async def test_cancelled_after_send(self):
        for live in (False, True):
            with self.subTest(live=live):
                await self.cancel_after_send(live)

    async def cancel_after_send(self, live):
        started = asyncio.Event()

        async def handle(request):
            await request.extensions["trace"]("http11.send_request_body.complete", {})
            started.set()
            await asyncio.Event().wait()

        session = fixture(handle)
        if live:
            session.mode = ExecutionMode.DRIVE
            session.desktop = AsyncMock()
        task = asyncio.create_task(session.run_task(QUESTION))
        await asyncio.wait_for(started.wait(), 1)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        calls, = self.export(session)
        self.assertEqual(len(calls), 1)
        self.assertIsNone(calls[0]["usage"])
        self.assertEqual(session.telemetry.samples[0].failed_reason, "cancelled")

    async def test_ambiguous_write_omits_inventory_even_after_success(self):
        def handle(request):
            if request.url.port == 11434:
                raise httpx.WriteError("uncertain")
            return reply(cached_tokens=0, cache_write_tokens=0)

        session = fixture(handle, "ollama:a", "vllm:b")
        await session.run_task(QUESTION)
        self.assertEqual(len(session.telemetry.samples), 2)
        self.assertEqual(self.export(session), [])

    async def test_non_planner_provider_omits_unverified_inventory(self):
        session = fixture(lambda _: reply(cached_tokens=0, cache_write_tokens=0))
        session.decider.backend = "unobserved"
        await session.run_task(QUESTION)
        self.assertEqual(self.export(session), [])

    async def test_split_usage_ordinary_excludes_both_cache_buckets(self):
        os.environ["ANTHROPIC_API_KEY"] = "fixture"
        counts = dict(input_tokens=14, cache_read_input_tokens=2, cache_creation_input_tokens=1)

        def handle(request):
            return httpx.Response(200, stream=Body(
                event(dict(type="message_start", message=dict(usage=counts))),
                delta('answer "hello"\n', "anthropic"),
                event(dict(type="message_delta", delta={}, usage=dict(output_tokens=3))),
                event(dict(type="message_stop")),
            ))

        session = fixture(handle, "anthropic:claude-sonnet-5-6")
        await session.run_task(QUESTION)
        await asyncio.gather(*session.router.close_connections())
        calls, = self.export(session)
        self.assertEqual(calls[0]["usage"], dict(ordinary_input_tokens=14, cache_read_input_tokens=2,
                                                 cache_creation_input_tokens=1, output_tokens=3))

    async def test_default_recorder_has_no_usage_capture(self):
        session = BrainSession(providers=[parse_provider_spec("ollama:a")])
        self.assertNotIsInstance(session.telemetry, UsageRecorder)
        session.active_app = "com.apple.TextEdit"
        session.update_elements([])

        def handle(request):
            self.assertIsNone(session.router.usage_plan.get())
            return reply(cached_tokens=2, cache_write_tokens=1)

        session.router.adapters[0].transport = httpx.MockTransport(handle)
        await session.run_task(QUESTION)
        captured = fixture(lambda _: reply(cached_tokens=2, cache_write_tokens=1))
        await captured.run_task(QUESTION)
        self.assertEqual(session.budget.report(), captured.budget.report())
        self.assertEqual(session.budget.calls, 1)
        self.assertGreater(session.budget.reserved_tokens, 0)

    async def test_export_strips_free_text_before_hashing_and_preserves_grouping(self):
        session = fixture(lambda _: reply(cached_tokens=2, cache_write_tokens=1))
        await session.run_task(QUESTION)
        for sample in session.telemetry.samples:
            for field in ("command", "cmd_id", "provider", "mode", "route", "goal_id",
                          "failed_reason", "clock_origin"):
                setattr(sample, field, "private fixture")
            sample.external_intervals_ms["private fixture"] = {"detail": "private fixture"}
            sample.boundaries_ns["private fixture"] = 123
            sample.anomalies.append("private fixture")
        with TemporaryDirectory() as tmp:
            trace, usage = Path(tmp) / "trace.jsonl", Path(tmp) / "usage.json"
            session.telemetry.export(trace, usage, source="fixture")
            for path in (trace, usage):
                self.assertNotIn("private fixture", path.read_text())
                self.assertNotIn(session.telemetry.samples[0].attempt_id, path.read_text())
            data = json.loads(usage.read_bytes())
            self.assertEqual(data["trace_sha256"], hashlib.sha256(trace.read_bytes()).hexdigest())
            rows = [json.loads(line) for line in trace.read_text().splitlines()]
            self.assertEqual(rows[0]["goal_id"], rows[1]["goal_id"])
            self.assertEqual(len(data["attempts"]), 2)
            self.assertEqual(set(data["attempts"]), {row["attempt_id"] for row in rows})
            self.assertIn("admission", rows[0]["boundaries_ns"])

    async def test_hosted_bridge_omits_mixed_inventory_even_on_planner_fallback(self):
        session = fixture(lambda _: reply(cached_tokens=0, cache_write_tokens=0))
        session.live_bridge = object()
        await session.run_task(QUESTION)
        self.assertEqual(len(session.telemetry.samples), 2)
        self.assertEqual(self.export(session), [])

    async def test_subscription_model_mismatch_never_counts_setup_as_inference(self):
        from canopy_brain import subscription_codex
        if __package__:
            from .test_subscription_codex import FakeCodexTransport, make_standard_handler, _verified_billing_fixture
        else:
            from test_subscription_codex import FakeCodexTransport, make_standard_handler, _verified_billing_fixture

        handler, state = make_standard_handler(thread_model_override="gpt-5.4-mini")

        async def spawn(binary, env, cwd):
            return FakeCodexTransport(handler)

        host = subscription_codex.make_adapter("codex-acp", binary_path="/bin/codex", transport_factory=spawn)
        session = fixture(lambda _: self.fail("Unexpected HTTP"), "codex-acp:gpt-5.4")
        session.router.subscription_allow_cloud = True
        self.enterContext(patch.object(type(host), "_read_rate_limits", _verified_billing_fixture))
        with patch("canopy_brain.subscription.make_adapter", return_value=host):
            result = await session.run_task(QUESTION)
        self.assertEqual(result["provider_error"], "model_pin_unverified")
        self.assertEqual(state["turn_starts"], [])
        self.assertEqual(self.export(session), [])

    async def test_subscription_quota_fallback_only_exports_confirmed_inventory(self):
        from canopy_brain.subscription import SubscriptionError
        if __package__:
            from .test_subscription_runtime import PRIMARY, SECONDARY, adapter
        else:
            from test_subscription_runtime import PRIMARY, SECONDARY, adapter

        for during_setup in (True, False):
            with self.subTest(during_setup=during_setup):
                primary = adapter(PRIMARY, quota_available=not during_setup)
                if not during_setup:
                    primary.complete.side_effect = SubscriptionError("quota_exhausted", "Unknown send")
                backup = adapter(SECONDARY)
                session = fixture(lambda _: self.fail("Unexpected HTTP"), PRIMARY + ":model", SECONDARY + ":model")
                session.router.subscription_allow_cloud = True
                session.router.subscription_allow_fallback = True
                hosts = {PRIMARY: primary, SECONDARY: backup}
                with patch("canopy_brain.subscription.make_adapter", side_effect=hosts.__getitem__):
                    await session.run_task(QUESTION)
                backup.complete.assert_awaited_once()
                if during_setup:
                    primary.complete.assert_not_awaited()
                    calls, = self.export(session)
                    self.assertEqual([call["model"] for call in calls], [SECONDARY + ":model"])
                    self.assertIsNone(calls[0]["usage"])
                else:
                    primary.complete.assert_awaited_once()
                    self.assertEqual(self.export(session), [])
