"""No live accounts. Only in-process HTTP fixtures or an ephemeral loopback server."""
import asyncio
import json
import os
import unittest
from dataclasses import asdict, replace
from unittest.mock import patch
from uuid import uuid4

import httpx

from canopy_brain import connection_reply as reply, connections, providers as p
from canopy_brain.compatible import CompatibleServer


def request(server=None):
    model = "compatible:" + server.model if server else "deepseek:deepseek-flash"
    return dict(model=model, request_id=str(uuid4()), session_id=str(uuid4()), local_only=False,
                compatible=asdict(server) if server else None,
                consent=dict(model=model, recipient=server.recipient if server else "DeepSeek",
                             use=True, sharing=True, billing=True, max_usd=1))


def answer(model, usage=None):
    return dict(model=model, usage=usage, choices=[dict(finish_reason="stop",
                message={"role": "assistant", "content": "CANOPY"})])


class HostedModels(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"CANOPY_COMPATIBLE_API_KEY": "custom-fixture",
                                                 "DEEPSEEK_API_KEY": "deep-fixture",
                                                 "OPENAI_API_KEY": "other-fixture"}))
        self.server = CompatibleServer("https://one.example/v1", "chat", 1, 2)
        self.calls = []
        self.data = answer("chat")

        async def record(call):
            self.calls.append(call)
            return httpx.Response(200, json=self.data)
        self.transport = httpx.MockTransport(record)

    async def test_deepseek_usage_and_peak_reservation(self):
        self.data = answer("deepseek-flash", dict(prompt_tokens=50, prompt_cache_hit_tokens=10,
                                                  completion_tokens=5, total_tokens=55))
        result = await reply.check(request(), transport=self.transport)
        self.assertEqual(result["code"], "answered")
        self.assertAlmostEqual(result["reserved_usd"], (512 * .30 + 64 * 1.20) / 1e6)
        self.assertAlmostEqual(result["usage_usd"], (40 * .30 + 10 * .006 + 5 * 1.20) / 1e6)
        call, = self.calls
        self.assertEqual(str(call.url), "https://api.deepseek.com/chat/completions")
        self.assertEqual(call.headers["authorization"], "Bearer deep-fixture")
        self.assertNotIn("fixture", str(result))
        self.assertEqual(json.loads(call.content)["thinking"], {"type": "disabled"})

    async def test_xai_turns_reasoning_off_and_counts_any_that_is_billed(self):
        server = CompatibleServer("https://api.grok.com/v1", "grok-4.3", 2.5, 5)
        for reasoning, total, cost in [(0, 55, (50 * 2.5 + 5 * 5) / 1e6), (90, 145, (50 * 2.5 + 95 * 5) / 1e6),
                                       (90, 55, None)]:
            self.data = answer("grok-4.3", dict(prompt_tokens=50, completion_tokens=5, total_tokens=total,
                                                completion_tokens_details=dict(reasoning_tokens=reasoning)))
            result = await reply.check(request(server), transport=self.transport)
            self.assertEqual(result["code"], "answered")
            self.assertEqual(result["recipient"], "https://api.grok.com/v1/chat/completions")
            if cost is None:
                self.assertNotIn("usage_usd", result)
            else:
                self.assertAlmostEqual(result["usage_usd"], cost)
            body = json.loads(self.calls[-1].content)
            self.assertEqual((body["reasoning_effort"], body["max_completion_tokens"]), ("none", 64))
            self.assertNotIn("max_tokens", body)
            self.assertNotIn("tools", body)
        # A server the user typed keeps the plain request.
        self.data = answer("chat")
        await reply.check(request(self.server), transport=self.transport)
        body = json.loads(self.calls[-1].content)
        self.assertEqual(body["max_tokens"], 64)
        self.assertNotIn("reasoning_effort", body)

    async def test_missing_or_invalid_usage_is_not_zero_or_a_refund(self):
        for usage in [None, {}, {"prompt_tokens": True, "completion_tokens": 2},
                      {"prompt_tokens": 2, "completion_tokens": 1, "total_tokens": 50}]:
            self.data = answer("chat", usage)
            result = await reply.check(request(self.server), transport=self.transport)
            self.assertEqual(result["code"], "answered")
            self.assertNotIn("usage_usd", result)
            self.assertGreater(result["reserved_usd"], 0)

    async def test_reject_before_dispatch(self):
        for field, value, expected in [("recipient", "OpenAI", "consent_required"),
                                       ("recipient", "https://two.example/v1/chat/completions", "consent_required"),
                                       ("max_usd", .00001, "budget_exceeded")]:
            req = request(self.server)
            req["consent"][field] = value
            self.assertEqual((await reply.check(req, transport=self.transport))["code"], expected)
        unknown = CompatibleServer(self.server.base_url, "gpt-6.2-sol")
        result = await reply.check(request(unknown), transport=self.transport)
        self.assertEqual(result["code"], "price_unknown")
        for server in [self.server, None]:
            req = dict(request(server), local_only=True)
            self.assertEqual((await reply.check(req, transport=self.transport))["code"], "consent_required")
        self.assertFalse(self.calls)

    def test_validate_addresses_and_prices(self):
        for url in ["http://127.0.0.1:8080/v1", "http://[::1]:8080/v1", "https://localhost:8080/v1"]:
            self.assertEqual(CompatibleServer(url, "chat").recipient, url + "/chat/completions")
        for url in ["http://localhost:8080/v1", "http://one.example", "http://127.1", "https://localhost@one.example",
                    "https://example.org?q=x", "https://one.example/#fragment", "https://one.example/../v1",
                    "https://example.org:90000", "https://one.example/%2f", "https://one.example\\@other",
                    "https://169.254.169.254", "http://localhost.example", "https://.example.org"]:
            with self.subTest(url=url), self.assertRaises(ValueError):
                CompatibleServer(url, "chat")
        for rate in [None, -1, 0, float("inf"), True]:
            with self.assertRaises(ValueError):
                replace(self.server, input_per_million=rate)

    async def test_custom_connection_on_loopback(self):
        seen = []
        replies = iter([(200, answer("chat")), (200, answer("other")),
                        (401, {"error": "custom-fixture"}), (429, {"error": "custom-fixture"})])

        async def handle(reader, writer):
            headers = await reader.readuntil(b"\r\n\r\n")
            length = next(int(line.split(b":")[1]) for line in headers.splitlines()
                          if line.lower().startswith(b"content-length:"))
            seen.append((headers, json.loads(await reader.readexactly(length))))
            status, data = next(replies)
            body = json.dumps(data).encode()
            writer.write(f"HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\n"
                         f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        async with await asyncio.start_server(handle, "127.0.0.1", 0) as listener:
            port = listener.sockets[0].getsockname()[1]
            server = replace(self.server, base_url=f"http://127.0.0.1:{port}/v1")
            for expected in ["answered", "unverified", "auth_required", "quota_exhausted"]:
                result = await reply.check(request(server))
                self.assertEqual(result["code"], expected)
                self.assertNotIn("fixture", str(result))
        self.assertEqual(len(seen), 4)
        for headers, body in seen:
            self.assertIn(b"POST /v1/chat/completions ", headers)
            self.assertIn(b"Bearer custom-fixture", headers)
            self.assertNotIn(b"other-fixture", headers)
            self.assertEqual(body["model"], "chat")

    async def test_redirect_never_gets_key(self):
        seen = []

        async def handle(reader, writer):
            headers = await reader.readuntil(b"\r\n\r\n")
            seen.append(headers)
            writer.write(b"HTTP/1.1 307 Temporary Redirect\r\nLocation: /elsewhere\r\n"
                         b"Content-Length: 0\r\nConnection: close\r\n\r\n")
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        async with await asyncio.start_server(handle, "127.0.0.1", 0) as listener:
            port = listener.sockets[0].getsockname()[1]
            server = replace(self.server, base_url=f"http://127.0.0.1:{port}/v1")
            result = await reply.check(request(server))
        self.assertEqual(result["code"], "unverified")
        headers, = seen
        self.assertIn(b"POST /v1/chat/completions ", headers)
        self.assertIn(b"Bearer custom-fixture", headers)
        self.assertNotIn("fixture", str(result))

    async def test_discovery_has_no_custom_probe(self):
        async def local(route, *_):
            return connections.Connection(route.id, "Local", "This Mac", True)
        with patch.object(connections, "_local", local), patch.object(connections.shutil, "which", return_value=None):
            for server in [self.server, CompatibleServer(self.server.base_url, "chat")]:
                report = await connections.discover_connections(
                    compatible=asdict(server), stored_keys={"compatible-api": True})
                row = next(row for row in report.connections if row.route_id == "compatible-api")
                self.assertEqual(row.recipient, server.recipient)
                self.assertEqual(row.code, "key_unverified" if server.rates else "price_unknown")
                self.assertFalse(row.usable)

    async def test_text_only_server_cannot_receive_images(self):
        for spec in [p.parse_provider_spec("compatible:chat", compatible=self.server),
                     p.parse_provider_spec("deepseek:deepseek-v4-pro")]:
            router = p.ModelRouter([spec], transport=self.transport)
            with self.assertRaises(p.ImageRouteError):
                await router.stream_plan(prompt="test", frame_jpeg=b"fixture")
            self.assertFalse(router.budget.reservations)
        self.assertFalse(self.calls)

    async def test_flash_image_reserves_full_bound_before_send(self):
        spec = p.parse_provider_spec("deepseek:deepseek-flash")
        # One byte of text. The old 256-token image allowance fits this cap.
        cap = (513 * .30 + p._MAX_OUTPUT_TOKENS * 1.20) / 1e6
        budget = p.BudgetGuard(max_usd=cap)
        router = p.ModelRouter([spec], budget=budget, transport=self.transport)
        with self.assertRaises(p.BudgetExceededError):
            await router.stream_plan(prompt="x", system="", frame_jpeg=b"fixture")
        self.assertFalse(self.calls)
        self.assertFalse(budget.reservations)

    async def test_trailing_usage_or_missing_usage(self):
        spec = p.parse_provider_spec("compatible:chat", compatible=self.server)
        for trailing in [True, False]:
            events = [dict(choices=[dict(delta={"content": "answer"}, finish_reason="stop")])]
            if trailing:
                events.append(dict(choices=[], usage=dict(prompt_tokens=20, completion_tokens=3)))
            def send(call):
                self.assertEqual(json.loads(call.content)["stream_options"], {"include_usage": True})
                body = "".join("data: " + json.dumps(event) + "\n\n" for event in events)
                return httpx.Response(200, text=body + "data: [DONE]\n\n",
                                      headers={"content-type": "text/event-stream"})
            router = p.ModelRouter([spec], transport=httpx.MockTransport(send))
            await router.stream_plan(prompt="test")
            reservation, = router.budget.reservations
            if trailing:
                self.assertEqual(reservation.status, "settled")
                self.assertAlmostEqual(router.budget.spent_usd, 26 / 1e6)
                self.assertEqual(router.budget.reserved_usd, 0)
            else:
                self.assertEqual(reservation.status, "usage_pending")
                self.assertEqual(router.budget.reserved_usd, reservation.reserved_usd)
                self.assertGreater(router.budget.reserved_usd, 0)

    async def test_custom_price_must_be_recorded_before_dispatch(self):
        recorded = []

        async def refuse(amount):
            recorded.append(amount)
            raise p.BudgetExceededError("Could not record spending")

        spec = p.parse_provider_spec("compatible:chat", compatible=self.server)
        budget = p.BudgetGuard(record_spend=refuse)
        router = p.ModelRouter([spec], budget=budget, transport=self.transport)
        with self.assertRaises(p.BudgetExceededError):
            await router.stream_plan(prompt="x", system="")
        self.assertEqual(recorded, [(1 + 2 * p._MAX_OUTPUT_TOKENS) / 1e6])
        self.assertFalse(self.calls)
        self.assertEqual(budget.reserved_usd, 0)
        self.assertEqual(budget.reservations[0].reason, "not_recorded")

    async def test_isolated_planner(self):
        spec = p.parse_provider_spec("compatible:chat", compatible=self.server)
        for selected in [spec, p.parse_provider_spec("deepseek:deepseek-flash")]:
            with self.assertRaises(ValueError):
                p.ModelRouter([selected, p.parse_provider_spec("openai:gpt-6.2-sol")])
            with self.assertRaises(p.EgressViolation):
                await p.ModelRouter([selected], local_only=True, transport=self.transport).stream_plan(prompt="test")
            for invalid in [replace(selected, base_url="https://other.example"), replace(selected, key_env="OPENAI_API_KEY")]:
                with self.assertRaises(p.EgressViolation):
                    await p.ModelRouter([invalid], transport=self.transport).stream_plan(prompt="test")
        self.assertFalse(self.calls)
        payload = dict(choices=[dict(delta={"content": "answer"}, finish_reason="stop")],
                       usage=dict(prompt_tokens=20, completion_tokens=3))
        def send(call):
            self.calls.append(call)
            return httpx.Response(200, text="data: " + json.dumps(payload) + "\n\ndata: [DONE]\n\n",
                                  headers={"content-type": "text/event-stream"})
        router = p.ModelRouter([spec], transport=httpx.MockTransport(send))
        await router.stream_plan(prompt="test")
        self.assertAlmostEqual(router.budget.spent_usd, 26 / 1e6)
        self.assertEqual(len(self.calls), 1)
