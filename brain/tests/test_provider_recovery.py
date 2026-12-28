"""Offline provider recovery tests through ModelRouter and _SSEAdapter.

No live network, accounts, server.py, recovery.py, or Swift edits.
"""

from __future__ import annotations

import asyncio
from contextlib import aclosing
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import PropertyMock, patch

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.egress.policy import EgressViolation
from canopy_brain.providers import (
    BudgetGuard,
    ModelRouter,
    SharingOffError,
    UnexpectedToolCallError,
    parse_provider_spec,
)
from canopy_brain.usage_capture import PlanUsage


def _sse_event(payload: dict) -> bytes:
    return f"data: {json.dumps(payload, separators=(',', ':'))}\n\n".encode("utf-8")


def _openai_ok_stream(text: str = 'answer "recovered"\n') -> bytes:
    return (
        _sse_event({"choices": [{"delta": {"content": text}}]})
        + _sse_event({"choices": [{"finish_reason": "stop"}]})
        + _sse_event({"choices": [], "usage": {"prompt_tokens": 5, "completion_tokens": 3, "total_tokens": 8}})
        + b"data: [DONE]\n\n"
    )


class _ChunkStream(httpx.AsyncByteStream):
    def __init__(self, *items):
        self.items = items
        self.closed = 0

    async def __aiter__(self):
        for item in self.items:
            if isinstance(item, BaseException):
                raise item
            yield item

    async def aclose(self):
        self.closed += 1


class ProviderRecoveryTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"OPENAI_API_KEY": "fixture"}, clear=True))
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {
            "openai:test": (2.5, 10.0),
        }))

    async def test_single_route_recovers_once_on_unsent_connect_errors_without_double_audit(self):
        for exc_cls in (httpx.ConnectError, httpx.ConnectTimeout, httpx.PoolTimeout):
            with self.subTest(exc=exc_cls.__name__):
                requests = []
                audit = []

                def handle(request: httpx.Request) -> httpx.Response:
                    requests.append(request)
                    if len(requests) == 1:
                        raise exc_cls("transient before send", request=request)
                    return httpx.Response(200, stream=_ChunkStream(_openai_ok_stream()))

                router = ModelRouter(
                    [parse_provider_spec("openai:test")],
                    transport=httpx.MockTransport(handle),
                )
                capture = PlanUsage()
                token = router.usage_plan.set(capture)
                try:
                    name, lines, _ = await router.collect_plan(
                        router.stream_plan_lines(prompt="hello", on_submit=audit.append)
                    )
                finally:
                    router.usage_plan.reset(token)

                self.assertEqual(name, "openai:test")
                self.assertEqual(lines, ['answer "recovered"'])
                self.assertEqual(len(requests), 2)
                self.assertEqual(audit, ["openai:test"])  # exactly once, no double audit
                self.assertTrue(capture.complete)
                self.assertEqual(len(capture.calls), 1)
                self.assertEqual(router.budget.reservations[0].status, "settled")
                self.assertEqual(router._circuits["openai:test"].failures, 0)

    async def test_persistent_unsent_failure_stops_at_two_attempts_and_releases_budget(self):
        requests = []
        audit = []

        def handle(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            raise httpx.ConnectError("down", request=request)

        budget = BudgetGuard(max_tokens=10_000)
        router = ModelRouter(
            [parse_provider_spec("openai:test")],
            budget=budget,
            transport=httpx.MockTransport(handle),
        )
        capture = PlanUsage()
        token = router.usage_plan.set(capture)
        try:
            with self.assertRaises(RuntimeError):
                await router.collect_plan(router.stream_plan_lines(prompt="hello", on_submit=audit.append))
        finally:
            router.usage_plan.reset(token)

        self.assertEqual(len(requests), 2)  # 1 initial + 1 retry, no double retries
        self.assertEqual(audit, ["openai:test"])
        self.assertTrue(capture.complete)
        self.assertEqual(len(capture.calls), 0)
        self.assertEqual(budget.reservations[0].status, "released")
        self.assertEqual(budget.reserved_tokens, 0)

    async def test_local_route_recovers_without_crossing_to_backup_provider(self):
        requests = []
        audit = []

        def handle(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            if len(requests) == 1:
                raise httpx.ConnectTimeout("loopback blip", request=request)
            return httpx.Response(200, stream=_ChunkStream(_openai_ok_stream('answer "local"\n')))

        router = ModelRouter(
            [parse_provider_spec("ollama:a"), parse_provider_spec("vllm:b")],
            local_only=True,
            transport=httpx.MockTransport(handle),
        )
        name, lines, _ = await router.collect_plan(
            router.stream_plan_lines(prompt="hello", on_submit=audit.append)
        )
        self.assertEqual(name, "ollama:a")
        self.assertEqual(lines, ['answer "local"'])
        self.assertEqual(len(requests), 2)
        self.assertEqual(audit, ["ollama:a"])

    async def test_sharing_change_between_attempts_blocks_retry_and_releases_budget(self):
        shared = {"text": True}
        requests = []
        audit = []

        def handle(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            shared["text"] = False  # user turns sharing OFF before retry
            raise httpx.ConnectError("transient", request=request)

        from canopy_brain.sharing import ScreenPrompt
        prompt = ScreenPrompt('{"basic":true}', '{"shared":true}')
        budget = BudgetGuard(max_tokens=10_000)
        router = ModelRouter(
            [parse_provider_spec("openai:test")],
            budget=budget,
            transport=httpx.MockTransport(handle),
            sharing=lambda _vendor: (shared["text"], False),
        )
        with self.assertRaises(SharingOffError):
            await router.collect_plan(router.stream_plan_lines(prompt=prompt, on_submit=audit.append))

        self.assertEqual(len(requests), 1)  # retry blocked before sending
        self.assertEqual(audit, ["openai:test"])
        self.assertEqual(budget.reservations[0].status, "released")
        self.assertEqual(budget.reserved_tokens, 0)

    async def test_observation_drift_between_attempts_blocks_retry(self):
        snap = iter([1, 1, 2]).__next__
        requests = []
        audit = []

        def handle(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            raise httpx.ConnectError("transient", request=request)

        router = ModelRouter(
            [parse_provider_spec("openai:test")],
            transport=httpx.MockTransport(handle),
            subscription_snapshot=snap,
        )
        with self.assertRaises(EgressViolation):
            await router.collect_plan(router.stream_plan_lines(prompt="hello", on_submit=audit.append))

        self.assertEqual(len(requests), 1)
        self.assertEqual(audit, ["openai:test"])
        self.assertEqual(router.budget.reservations[0].status, "released")

    async def test_image_turn_retries_once_on_same_primary_route_only(self):
        requests = []

        def handle(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            if len(requests) == 1:
                raise httpx.ConnectError("transient", request=request)
            return httpx.Response(200, stream=_ChunkStream(_openai_ok_stream('answer "img"\n')))

        router = ModelRouter(
            [parse_provider_spec("openai:test"), parse_provider_spec("ollama:backup")],
            transport=httpx.MockTransport(handle),
            sharing=lambda _vendor: (True, True),
        )
        name, lines, _ = await router.collect_plan(
            router.stream_plan_lines(prompt="describe", frame_jpeg=b"fake-jpeg")
        )
        self.assertEqual(name, "openai:test")
        self.assertEqual(lines, ['answer "img"'])
        self.assertEqual([r.url.host for r in requests], ["api.openai.com", "api.openai.com"])

    async def test_no_replay_after_partial_output_or_tool_activity(self):
        for body_items, expected_exc in (
            (
                [_sse_event({"choices": [{"delta": {"content": "answer "}}]}), httpx.ReadError("drop")],
                RuntimeError,
            ),
            (
                [_sse_event({"choices": [{"delta": {"tool_calls": [{"id": "1", "function": {"name": "canopy_act"}}]}}]})],
                UnexpectedToolCallError,
            ),
        ):
            with self.subTest(expected=expected_exc.__name__):
                requests = []

                def handle(request: httpx.Request, items=body_items) -> httpx.Response:
                    requests.append(request)
                    return httpx.Response(200, stream=_ChunkStream(*items))

                router = ModelRouter(
                    [parse_provider_spec("openai:test")],
                    transport=httpx.MockTransport(handle),
                )
                with self.assertRaises(expected_exc):
                    async with aclosing(router.stream_plan_lines(prompt="hello")) as stream:
                        async for _ in stream:
                            pass
                self.assertEqual(len(requests), 1)
                self.assertEqual(router.budget.reservations[0].status, "failed_pending")

    async def test_ambiguous_keepalive_failure_preserves_pending_spend(self):
        for error, event in (
            (httpx.RemoteProtocolError, None),
            (httpx.WriteError, None),
            (httpx.ReadError, None),
            (httpx.ReadError, "http11.send_request_body.complete"),
            (httpx.ConnectError, "http11.send_request_body.complete"),
            (httpx.PoolTimeout, "http2.send_request_headers.started"),
        ):
            confirmed = event == "http11.send_request_body.complete"
            cases = [(False, False), (True, False)]
            if confirmed and error is httpx.ReadError:
                cases.append((True, True))
            for record, change_route in cases:
                with self.subTest(error=error, event=event, record=record, change_route=change_route):
                    requests, audit = [], []

                    async def handle(request):
                        requests.append(request)
                        if len(requests) > 1:
                            raise httpx.ConnectError("retry failed", request=request)
                        if event:
                            await request.extensions["trace"](event, {})
                        if change_route:
                            router.adapters = router.adapters[::-1]
                        raise error("lost connection", request=request)

                    router = ModelRouter(
                        [parse_provider_spec("openai:test"), parse_provider_spec("openai:backup")],
                        transport=httpx.MockTransport(handle),
                    )
                    capture = PlanUsage()
                    if record:
                        router.usage_plan.set(capture)
                    with patch.object(type(router.adapters[0]), "_keeps_connection",
                                      new_callable=PropertyMock, return_value=True):
                        with self.assertRaises(EgressViolation if change_route else RuntimeError):
                            await router.collect_plan(
                                router.stream_plan_lines(prompt="hello", on_submit=audit.append)
                            )
                    self.assertEqual(len(requests), 1)
                    self.assertEqual(audit, ["openai:test"])
                    self.assertEqual([r.status for r in router.budget.reservations], ["failed_pending"])
                    if record:
                        self.assertEqual(capture.complete, confirmed)
                        self.assertEqual(len(capture.calls), int(confirmed))

    async def test_cancellation_stops_without_retry(self):
        requests = []

        async def slow_connect(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            await asyncio.Event().wait()
            raise AssertionError("unreachable")

        router = ModelRouter(
            [parse_provider_spec("openai:test")],
            transport=httpx.MockTransport(slow_connect),
        )
        task = asyncio.create_task(router.collect_plan(router.stream_plan_lines(prompt="hello")))
        await asyncio.sleep(0)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertEqual(len(requests), 1)


if __name__ == "__main__":
    unittest.main()
