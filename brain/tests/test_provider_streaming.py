"""Offline planner stream tests. All HTTP traffic ends at a synthetic byte stream."""

import asyncio
import json
import os
import unittest
from contextlib import aclosing
from unittest.mock import AsyncMock, patch

import httpx

from canopy_brain.egress.policy import EgressViolation
from canopy_brain.providers import (
    BudgetExceededError, BudgetGuard, ModelRouter, UnexpectedToolCallError, parse_provider_spec,
)
from canopy_brain.server import BrainSession
from canopy_brain.protocol import AXElement, SameLabel, ExecutionMode


def event(payload):
    data = json.dumps(payload, ensure_ascii=False, indent=1)
    return ("".join("data: " + part + "\r\n" for part in data.split("\n")) + "\r\n").encode()


def delta(text, vendor="openai"):
    if vendor == "anthropic":
        return event({"type": "content_block_delta", "delta": {"type": "text_delta", "text": text}})
    if vendor == "gemini":
        return event({"candidates": [{"content": {"parts": [{"text": text}]}}]})
    return event({"choices": [{"delta": {"content": text}}]})


DONE = b"data: [DONE]\n\n"


class Body(httpx.AsyncByteStream):
    def __init__(self, *packets):
        self.packets = packets
        self.closed = 0

    async def __aiter__(self):
        for packet in self.packets:
            if isinstance(packet, asyncio.Event):
                await packet.wait()
            elif isinstance(packet, Exception):
                raise packet
            else:
                yield packet

    async def aclose(self):
        self.closed += 1


class PlannerStreaming(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {
            "ANTHROPIC_API_KEY": "fixture", "GEMINI_API_KEY": "fixture",
        }, clear=True))
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {
            vendor + ":test": (2.5, 10) for vendor in ("openai", "anthropic", "gemini", "openrouter")
        }))
        self.enterContext(patch.dict("canopy_brain.providers.CACHE_RATES", {
            "anthropic:test": (0.3, 3.75), "gemini:test": (0.03, None), "openai:test": (0.125, None),
        }))
        self.requests = []

    def router(self, body, vendor="openai", **kwargs):
        def handle(request):
            self.requests.append(request)
            return httpx.Response(200, stream=body, headers={"Content-Type": "text/event-stream"})

        from planner_fixture import FakeAdapter
        router = ModelRouter(
            [parse_provider_spec(vendor + ":test"), parse_provider_spec("ollama:fixture")],
            transport=httpx.MockTransport(handle), **kwargs,
        )

        router.adapters[1] = FakeAdapter(router.specs[1])
        return router

    async def test_audit_before_first_byte_on_failure_and_cancellation(self):
        for cancel in (False, True):
            with self.subTest(cancel=cancel):
                audit = []
                body = Body(asyncio.Event() if cancel else httpx.ReadError("interrupted"))
                router = self.router(body)
                stream = router.stream_plan_lines(
                    prompt="private", on_submit=lambda name: audit.append((name, len(self.requests))),
                )
                before = len(self.requests)
                task = asyncio.create_task(anext(stream))
                await asyncio.sleep(0)
                if cancel:
                    task.cancel()
                with self.assertRaises(asyncio.CancelledError if cancel else RuntimeError):
                    await task
                self.assertEqual(audit, [("openai:test", before)])
                self.assertEqual(len(self.requests), before + 1)
                self.assertEqual(body.closed, 1)

    async def test_audit_once_per_attempt_across_pre_output_fallback(self):
        audit = []

        def handle(request):
            self.requests.append(request)
            if len(self.requests) == 1:
                return httpx.Response(503)
            return httpx.Response(200, stream=Body(delta("focus #1\nclick #2\n"), DONE))

        router = ModelRouter(
            [parse_provider_spec("ollama:a"), parse_provider_spec("vllm:b")],
            transport=httpx.MockTransport(handle), local_only=True,
        )
        lines = [line async for _, line, _ in router.stream_plan_lines(prompt="test", on_submit=audit.append)]
        self.assertEqual(lines, ["focus #1", "click #2"])
        self.assertEqual(audit, ["ollama:a", "vllm:b"])

    async def test_failed_audit_blocks_egress_and_fallback(self):
        audit = []

        def broken(name):
            audit.append(name)
            raise RuntimeError("private details")

        router = self.router(Body())
        with self.assertRaisesRegex(EgressViolation, "audit failed"):
            await anext(router.stream_plan_lines(prompt="private", on_submit=broken))
        self.assertEqual(audit, ["openai:test"])
        self.assertFalse(self.requests)
        self.assertEqual(router.budget.calls, 0)
        self.assertEqual(router.budget.reserved_tokens, 0)

    async def test_provider_payloads_follow_window_sharing_across_fallback(self):
        def handle(request):
            self.requests.append(request)
            if request.url.host == "127.0.0.1":
                return httpx.Response(503)
            return httpx.Response(200, stream=Body(delta('answer "ok"\n'), DONE))

        roles = ("AXCheckBox", "AXRadioButton", "AXTab", "AXMenuItem", "AXMenuButton",
                 "AXPopUpButton", "AXSlider", "AXLink", "AXUnknown")
        for shared in (False, True):
            self.requests.clear()
            session = BrainSession(providers=[parse_provider_spec("ollama:local"), parse_provider_spec("openai:test")])
            for adapter in session.router.adapters:
                adapter.transport = httpx.MockTransport(handle)
            session.screen_authorized = shared
            session.update_elements([AXElement(1, "AXButton", "KeepName", (1, 2, 3, 4),
                                      same_label=SameLabel(1, 2, "NearbyText", True))] + [
                AXElement(i, role, "Content" + role, (1, 2, 3, 4)) for i, role in enumerate(roles, 2)])
            await session.run_task("Describe this layout")
            self.assertEqual([req.url.host for req in self.requests], ["127.0.0.1", "api.openai.com"])
            for req in self.requests:
                self.assertIn(b"KeepName", req.content)
                # The backup is another company. The user did not turn its text on.
                expected = shared and req.url.host == "127.0.0.1"
                for text in ["NearbyText", *("Content" + role for role in roles)]:
                    self.assertEqual(text.encode() in req.content, expected, text)

    async def test_withheld_window_stops_before_http(self):
        def handle(request):
            self.requests.append(request)
            return httpx.Response(503)

        session = BrainSession(providers=[parse_provider_spec("openai:test")])
        session.router.adapters[0].transport = httpx.MockTransport(handle)
        for element in [AXElement(1, "CanopyPrivateWindow", "", (0, 0, 0, 0), secure=True),
                        AXElement(1, "AXButton", "A" * 180 + " 482193 is your verification code", (1, 2, 3, 4))]:
            session.update_elements([element])
            result = await session.run_task("Describe this layout")
            self.assertEqual(result["task"]["status"], "blocked")
            self.assertFalse(self.requests)

    async def test_ordinary_requests_with_unshared_controls(self):
        def handle(request):
            self.requests.append(request)
            return httpx.Response(200, stream=Body(delta('answer "ok"\n'), DONE))

        names = ("New", "Open", "Edit", "File", "View", "Back", "Close", "a", "Next")
        controls = [AXElement(i, "AXMenuItem", name, (1, 2, 3, 4)) for i, name in enumerate(names, 1)]
        controls.extend([AXElement(10, "AXButton", "Next", (1, 2, 3, 4)),
                         AXElement(11, "AXRadioButton", "left", (1, 2, 3, 4)),
                         AXElement(12, "AXLink", "a", (1, 2, 3, 4))])
        for mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE, ExecutionMode.DRIVE):
            for goal in ("Create a new note with a title", "How do I create a new note here?",
                         "How do I open a file?", "How can I edit this?", "Show the current view",
                         "How do I go back?", "How can I close this panel?", "Press the Next button",
                         "Press Next", "Please put the TextEdit window on the left half of the screen"):
                with self.subTest(mode=mode, goal=goal):
                    session = BrainSession(providers=[parse_provider_spec("openai:test")], mode=mode, drive_consent=True)
                    session.desktop = AsyncMock()
                    session.active_app = "com.apple.TextEdit"
                    session.router.adapters[0].transport = httpx.MockTransport(handle)
                    session.update_elements(controls)
                    self.requests.clear()
                    result = await session.run_task(goal)
                    self.assertNotIn("window sharing", result["task"]["summary"])
                    self.assertTrue(self.requests or result.get("route") == "instant")

    async def test_hidden_target_explains_sharing_before_action(self):
        def handle(request):
            self.requests.append(request)
            return httpx.Response(200, stream=Body(delta("ax_press #1\n"), DONE))

        for mode in ExecutionMode:
            session = BrainSession(providers=[parse_provider_spec("openai:test")], mode=mode, drive_consent=True)
            session.desktop = AsyncMock()
            session.active_app = "com.apple.TextEdit"
            session.router.adapters[0].transport = httpx.MockTransport(handle)
            session.update_elements([AXElement(1, "AXCheckBox", "HiddenTarget", (1, 2, 3, 4))])
            self.requests.clear()
            named = await session.run_task("Select HiddenTarget")
            self.assertIn("window sharing", named["task"]["summary"])
            self.assertFalse(self.requests)
            out = await session.run_task("Change the presentation setting")
            self.assertIn("window sharing", out["task"]["summary"])
            self.assertNotIn(b"HiddenTarget", self.requests[-1].content)
            session.desktop.execute.assert_not_called()

    async def test_window_image_never_follows_text_fallback_chain(self):
        def handle(request):
            self.requests.append(request)
            if request.url.host == "127.0.0.1":
                return httpx.Response(503)
            return httpx.Response(200, stream=Body(delta('answer "fallback"\n'), DONE))

        session = BrainSession(providers=[parse_provider_spec("ollama:local"), parse_provider_spec("openai:cloud")])
        for adapter in session.router.adapters:
            adapter.transport = httpx.MockTransport(handle)
        session.screen_authorized = True
        session.frame_observation = session.observation_id
        session.latest_frame_jpeg = b"fixture-jpeg"

        outcome = await session.run_task("Describe the layout and explain the visible choices")
        self.assertEqual(outcome["provider_error"], "image_route_unavailable")
        self.assertIn("image-capable", outcome["task"]["summary"])
        self.assertEqual(outcome["results"], [])
        self.assertEqual([req.url.host for req in self.requests], ["127.0.0.1"])
        self.assertIn(b"data:image/jpeg;base64,", self.requests[0].content)

    async def test_unknown_usage_holds_capacity_across_overlapping_calls(self):
        gate = asyncio.Event()
        budget = BudgetGuard(max_tokens=513)
        router = self.router(Body(delta('answer "ready"\n'), gate, DONE), budget=budget)
        visual = self.router(Body(delta('answer "ready"\n', "gemini")), "gemini", budget=budget)

        # Synthetic extra caller only. The router must reject it before sending the crop.
        async def check_visual_condition():
            await visual.stream_plan(prompt="x", system="", frame_jpeg=b"fixture-crop", role="visual_condition")

        async with aclosing(router.stream_plan_lines(prompt="x", system="")) as stream:
            self.assertEqual((await anext(stream))[1], 'answer "ready"')
            self.assertEqual(budget.reserved_tokens, 513)
            with self.assertRaises(BudgetExceededError):
                await asyncio.create_task(check_visual_condition())
            gate.set()
            with self.assertRaises(StopAsyncIteration):
                await anext(stream)
        self.assertEqual(budget.reserved_tokens, 513)
        self.assertEqual(budget.reservations[0].reason, "usage_unavailable")
        self.assertEqual(budget.report()["unknown_usage_reserved_tokens"], 513)
        self.assertEqual(budget.report()["failed_attempts"], 0)
        with self.assertRaises(BudgetExceededError):
            await check_visual_condition()
        self.assertEqual(len(self.requests), 1)

    async def test_reported_usage_releases_only_the_unused_allowance(self):
        for vendor, packets, tokens in (
            ("openai", [
                delta('answer "ok"\n'),
                event({"choices": [{"finish_reason": "stop"}], "usage": None}),
                event({"choices": [], "usage": {"prompt_tokens": 7, "completion_tokens": 4,
                                               "prompt_tokens_details": {"cached_tokens": 2}, "total_tokens": 11}}), DONE,
            ], (7, 4)),
            ("anthropic", [
                event({"type": "message_start", "message": {"usage": {"input_tokens": 7,
                       "cache_read_input_tokens": 2, "cache_creation_input_tokens": 3, "output_tokens": 1}}}),
                delta('answer "ok"\n', "anthropic"),
                event({"type": "message_delta", "delta": {"stop_reason": "end_turn"},
                       "usage": {"output_tokens": 4}}),
                event({"type": "message_stop"}),
            ], (12, 4)),
            ("gemini", [
                delta('answer "ok"\n', "gemini"),
                event({"candidates": [{"finishReason": "STOP"}],
                       "usageMetadata": {"promptTokenCount": 7, "cachedContentTokenCount": 2, "totalTokenCount": 11}}),
            ], (7, 4)),
        ):
            with self.subTest(vendor=vendor):
                router = self.router(Body(*packets), vendor)
                self.assertEqual((await router.stream_plan(prompt="x", system=""))[1], ['answer "ok"'])
                budget = router.budget
                self.assertEqual((budget.input_tokens, budget.output_tokens), tokens)
                report = budget.report()
                writes = 3 if vendor == "anthropic" else 0
                self.assertEqual(report["cache_read_input_tokens"], 2)
                self.assertEqual(report["cache_creation_input_tokens"], writes)
                ordinary = tokens[0] - 2 - writes
                self.assertEqual(report["ordinary_input_tokens"], ordinary)
                read_rate = {"openai": 0.125, "anthropic": 0.3, "gemini": 0.03}[vendor]
                self.assertAlmostEqual(budget.spent_usd * 1e6, ordinary * 2.5 + 2 * read_rate + writes * 3.75 + 40)
                self.assertEqual(budget.reserved_tokens, 0)
                self.assertEqual(budget.reservations[0].status, "settled")
                payload = json.loads(self.requests[-1].content)
                self.assertEqual(payload.get("stream_options"),
                                 {"include_usage": True} if vendor == "openai" else None)

    def test_only_static_anthropic_block_is_cached_and_write_cost_reserved(self):
        spec = parse_provider_spec("anthropic:claude-sonnet-5-6")
        adapter = ModelRouter([spec]).adapters[0]
        _, payload = adapter._request("private", "static", b"frame")
        self.assertEqual(payload["system"], [{"type": "text", "text": "static",
                                             "cache_control": {"type": "ephemeral", "ttl": "5m"}}])
        self.assertNotIn("cache_control", json.dumps(payload["messages"]))
        self.assertEqual(payload["messages"][0]["content"][0]["text"], "private")
        with self.assertRaises(BudgetExceededError):
            BudgetGuard(max_usd=2.49, max_tokens=1_000_000).reserve(spec.vendor, 1_000_000, 0, model=spec.model)

    async def test_invalid_or_unpriced_cache_usage_holds_reservation(self):
        for details in ({"cached_tokens": 8}, {"cache_write_tokens": 1}):
            router = self.router(Body(
                delta('answer "ok"\n'), event({"choices": [{"finish_reason": "stop"}]}),
                event({"usage": {"prompt_tokens": 7, "completion_tokens": 4,
                                 "prompt_tokens_details": details}}), DONE))
            await router.stream_plan(prompt="test")
            self.assertEqual(router.budget.reservations[0].status, "usage_pending")
            self.assertGreater(router.budget.reserved_usd, 0)

    async def test_openai_stop_without_trailer_retains_the_reservation(self):
        stop = event({"choices": [{"finish_reason": "stop"}], "usage": None})
        for terminal in (DONE, b""):
            with self.subTest(terminal=terminal):
                router = self.router(Body(delta('answer "ok"\n'), stop, terminal))
                if terminal:
                    self.assertEqual((await router.stream_plan(prompt="x", system=""))[1], ['answer "ok"'])
                else:
                    with self.assertRaises(RuntimeError):
                        await router.stream_plan(prompt="x", system="")
                self.assertEqual(router.budget.reserved_tokens, 513)
                self.assertEqual(router.budget.reservations[0].status,
                                 "usage_pending" if terminal else "failed_pending")

    async def test_compatible_route_does_not_require_openai_usage_trailer(self):
        router = self.router(Body(delta('answer "ok"'),
                                  event({"choices": [{"finish_reason": "stop"}]})), "ollama")
        self.assertEqual((await router.stream_plan(prompt="x", system=""))[1], ['answer "ok"'])
        self.assertNotIn("stream_options", json.loads(self.requests[-1].content))

    async def test_inconsistent_usage_keeps_the_reservation(self):
        router = self.router(Body(
            delta('answer "ok"\n'),
            event({"usage": {"prompt_tokens": 7, "completion_tokens": 4, "total_tokens": 20}}),
            DONE,
        ))
        await router.stream_plan(prompt="x", system="")
        self.assertEqual(router.budget.reserved_tokens, 513)
        self.assertEqual(router.budget.reservations[0].status, "usage_pending")

    async def test_first_line_while_provider_blocked_then_immediate_close(self):
        for vendor in ("openai", "openrouter", "ollama", "lmstudio", "vllm", "anthropic", "gemini"):
            with self.subTest(vendor=vendor):
                gate = asyncio.Event()
                wire = (b"\xef\xbb\xbf: comment\r\n\r\n" + delta('answer "ह', vendor)
                        + delta('é💡"\r', vendor) + delta('\nclick #', vendor))
                body = Body(*(bytes([b]) for b in wire), gate, delta("1\n", vendor))
                router = self.router(body, vendor)
                router.on_planner_success = AsyncMock()
                prompt = "न" * 30
                system = "文" * 10
                async with aclosing(router.stream_plan_lines(prompt=prompt, system=system)) as stream:
                    async with asyncio.timeout(1):
                        provider, line, ms = await anext(stream)
                    self.assertEqual((provider, line), (vendor + ":test", 'answer "हé💡"'))
                    self.assertFalse(gate.is_set())
                    self.assertFalse(body.closed)
                    timing = router.last_timing
                    self.assertLessEqual(timing["started_ns"], timing["first_output_ns"])
                    self.assertLess(timing["first_output_ns"], timing["first_line_ns"])
                    self.assertEqual(ms, (timing["first_line_ns"] - timing["started_ns"]) / 1e6)
                    self.assertIsNone(timing["completed_ns"])
                    router.on_planner_success.assert_awaited_once_with(provider)
                self.assertEqual(body.closed, 1)
                self.assertGreaterEqual(timing["completed_ns"], timing["first_line_ns"])
                self.assertEqual(router.budget.calls, 1)
                self.assertEqual(router.budget.reserved_tokens, 120 + 512)
                self.assertEqual(router.budget.input_tokens + router.budget.output_tokens, 0)
                reservation = router.budget.reservations[0]
                self.assertEqual(reservation.status, "usage_pending")

    async def test_batch_order_and_final_line_require_positive_completion(self):
        for vendor, end in (
            ("openai", DONE),
            ("anthropic", event({"type": "message_stop"})),
            ("gemini", event({"candidates": [{"finishReason": "STOP"}]})),
        ):
            with self.subTest(vendor=vendor):
                body = Body(delta('answer "ok"\n\ndon', vendor), delta('e "ready"', vendor), end, asyncio.Event())
                router = self.router(body, vendor)
                async with asyncio.timeout(1):
                    provider, lines, ms = await router.stream_plan(prompt="test", role="verification")
                self.assertEqual(provider, vendor + ":test")
                self.assertEqual(lines, ['answer "ok"', 'done "ready"'])
                self.assertEqual(body.closed, 1)
                self.assertEqual(router.budget.reservations[0].role, "verification")
                self.assertEqual(router.budget.calls, 1)
                timing = router.last_timing
                self.assertEqual(ms, (timing["completed_ns"] - timing["started_ns"]) / 1e6)

    async def test_never_retry_after_fragment_line_or_callback(self):
        for prefix in ("click #", "click #1\n"):
            with self.subTest(prefix=prefix):
                body = Body(delta(prefix), httpx.ReadError("sensitive payload"))
                router = self.router(body)
                stream = router.stream_plan_lines(prompt="test")
                if prefix.endswith("\n"):
                    self.assertEqual((await anext(stream))[1], "click #1")
                with self.assertRaises(RuntimeError) as error:
                    await anext(stream)
                self.assertNotIn("sensitive", str(error.exception))
                self.assertEqual(body.closed, 1)
                self.assertEqual(router.budget.calls, 1)
                self.assertEqual(router.budget.failed_attempts, 1)
                self.assertIsNotNone(router.last_timing["first_output_ns"])
                self.assertEqual(router.last_timing["first_line_ns"] is None, not prefix.endswith("\n"))
                self.assertFalse(router.last_timing["ok"])
        body = Body(delta("click #1\n"), DONE)
        router = self.router(body)
        router.on_planner_success = AsyncMock(side_effect=RuntimeError("lost connection"))
        with self.assertRaises(RuntimeError):
            await router.stream_plan(prompt="test")
        self.assertEqual(body.closed, 1)
        self.assertEqual(router.budget.calls, 1)

    async def test_reject_incomplete_malformed_and_oversize_data(self):
        for packet in (
            delta("click #1"), delta("click #1") + DONE[:-1], b"data: {\xff}\n\n",
            b"data: {}\n\ndata: broken\n\n", b"data: " + b"x" * 65536,
            b"data: x\n" * 10000, b":\n\n" * 350000, delta("x" * 2049),
            delta("click #1") + event({"choices": [{"finish_reason": "length"}]}),
            delta("click #1") + event({"error": {"message": "sensitive"}}),
        ):
            with self.subTest(size=len(packet)):
                body = Body(packet)
                router = self.router(body)
                with self.assertRaises(RuntimeError):
                    await anext(router.stream_plan_lines(prompt="test"))
                self.assertEqual(body.closed, 1)
                self.assertEqual(router.budget.calls, 1)
                self.assertEqual(router.budget.reservations[0].status, "failed_pending")

    async def test_tool_blocks_before_yield(self):
        for vendor, wire in (
            ("openai", delta("canopy_") + delta('act "foo"\n')),
            ("openai", event({"choices": [{"delta": {"tool_calls": [{}], "content": "click #1\n"}}]})),
            ("anthropic", event({"type": "content_block_start", "content_block": {"type": "tool_use"}})),
            ("gemini", event({"candidates": [{"content": {"parts": [{"functionCall": {}}]}}]})),
        ):
            with self.subTest(vendor=vendor):
                body = Body(wire)
                router = self.router(body, vendor)
                with self.assertRaises(UnexpectedToolCallError):
                    await anext(router.stream_plan_lines(prompt="test"))
                self.assertEqual(body.closed, 1)
                self.assertEqual(router.budget.calls, 1)

    async def test_timeout_and_cancel_close_and_hold_reservation(self):
        for cancel in (True, False):
            with self.subTest(cancel=cancel):
                body = Body(delta("click #1\n"), asyncio.Event())
                router = self.router(body)
                stream = router.stream_plan_lines(prompt="test", timeout_s=1 if cancel else 0.05)
                await anext(stream)
                task = asyncio.create_task(anext(stream))
                await asyncio.sleep(0)
                if cancel:
                    task.cancel()
                with self.assertRaises(asyncio.CancelledError if cancel else TimeoutError):
                    await task
                await stream.aclose()
                self.assertEqual(body.closed, 1)
                self.assertEqual(router.budget.failed_attempts, 1)
                self.assertGreater(router.budget.reserved_usd, 0)
                self.assertIsNotNone(router.last_timing["completed_ns"])
                self.assertFalse(router.last_timing["ok"])

    async def test_no_cap_or_route_escape(self):
        budget = BudgetGuard(max_tokens=513)
        router = self.router(Body(delta("click #1\n"), asyncio.Event()), budget=budget)
        async with aclosing(router.stream_plan_lines(prompt="x", system="")) as stream:
            await anext(stream)
        with self.assertRaises(BudgetExceededError):
            await anext(router.stream_plan_lines(prompt="x", system=""))
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(budget.reserved_tokens, 513)
        router = self.router(Body(), subscription_snapshot=iter([1, 2]).__next__)
        audit = []
        with self.assertRaises(EgressViolation):
            await anext(router.stream_plan_lines(prompt="private", on_submit=audit.append))
        self.assertFalse(audit)
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(router.budget.calls, 0)
        self.assertEqual(router.budget.reserved_tokens, 0)

    async def test_route_switch_during_discovery_cannot_submit_old_prompt(self):
        router = ModelRouter([parse_provider_spec("codex-acp:test")], subscription_allow_cloud=True)
        sent = []

        async def plan(**kwargs):
            router.select_subscription([parse_provider_spec("grok-acp:next")])
            kwargs["before_prompt"]()
            sent.append(kwargs["prompt"])
            return 'answer "late"'

        with patch.object(router.adapters[0], "plan", plan):
            with self.assertRaises(EgressViolation):
                await anext(router.stream_plan_lines(prompt="private"))
        self.assertFalse(sent)
        self.assertEqual(router.budget.calls, 0)
        self.assertEqual(router.budget.reserved_tokens, 0)

    async def test_cancel_even_if_transport_returns_late_text(self):
        reading = asyncio.Event()

        class Late(Body):
            async def __aiter__(self):
                reading.set()
                try:
                    await asyncio.Event().wait()
                except asyncio.CancelledError:
                    yield delta("click #1\n")

        body = Late()
        router = self.router(body)
        stream = router.stream_plan_lines(prompt="test")
        task = asyncio.create_task(anext(stream))
        await asyncio.wait_for(reading.wait(), 1)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertEqual(body.closed, 1)
        self.assertEqual(router.budget.failed_attempts, 1)
        self.assertIsNone(router.last_timing["first_line_ns"])

    async def test_deadline_never_cancels_consumer_or_delivers_buffered_suffix(self):
        body = Body(delta("click #1\nclick #2\n"), DONE)
        router = self.router(body)
        stream = router.stream_plan_lines(prompt="test", timeout_s=0.05)
        self.assertEqual((await anext(stream))[1], "click #1")
        await asyncio.sleep(0.06)
        with self.assertRaises(TimeoutError):
            await anext(stream)
        self.assertEqual(body.closed, 1)
        self.assertEqual(router.budget.failed_attempts, 1)

    async def test_stalled_close_is_bounded_and_cannot_retry(self):
        class StalledClose(Body):
            async def aclose(self):
                self.closed += 1
                await asyncio.Event().wait()

        body = StalledClose(delta("click #1\n"), DONE)
        router = self.router(body)
        stream = router.stream_plan_lines(prompt="test")
        await anext(stream)
        with patch("canopy_brain.providers._CLOSE_TIMEOUT_S", 0.02):
            async with asyncio.timeout(1):
                with self.assertRaises(TimeoutError):
                    await stream.aclose()
        self.assertEqual(body.closed, 1)
        self.assertEqual(router.budget.calls, 1)
        self.assertEqual(router.budget.reservations[0].status, "failed_pending")

    async def test_buffered_stream_still_observes_stop_before_first_command(self):
        body = Body(b": keepalive\n\n" * 8192 + delta("click #1\n") + DONE)
        router = self.router(body)
        task = asyncio.create_task(anext(router.stream_plan_lines(prompt="test")))
        await asyncio.sleep(0)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertEqual(body.closed, 1)
        self.assertEqual(router.budget.failed_attempts, 1)
        self.assertIsNone(router.last_timing["first_line_ns"])

    async def test_subscription_checks_full_nonstream_result_before_yield(self):
        router = ModelRouter([parse_provider_spec("codex-acp:test")], subscription_allow_cloud=True)

        async def plan(**kwargs):
            kwargs["before_prompt"]()
            return output

        with patch.object(router.adapters[0], "plan", plan):
            output = 'answer "text"\ncanopy_act "foo"'
            with self.assertRaises(UnexpectedToolCallError):
                await anext(router.stream_plan_lines(prompt="test"))
            output = 'answer "text"\ndone "ok"'
            audit = []
            async with aclosing(router.stream_plan_lines(prompt="test", on_submit=audit.append)) as stream:
                self.assertEqual((await anext(stream))[:2], ("codex-acp:test", 'answer "text"'))
            self.assertFalse(audit)
            self.assertEqual(router.budget.output_tokens, 0)
            self.assertEqual(router.budget.reservations[-1].status, "usage_pending")
            self.assertEqual(router.budget.calls, 2)
