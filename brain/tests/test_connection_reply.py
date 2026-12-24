"""Exact reply checks without network, account access or inference."""
import json
import unittest
from dataclasses import replace
from unittest.mock import AsyncMock, patch
from uuid import uuid4

import httpx

from canopy_brain import connection_reply as r
from canopy_brain.egress.catalog import CLAUDE_PLANNER, GEMINI_WRITTEN, OPENAI_PLANNER
from canopy_brain.provider_routes import AcpSession, Billing, Capability, Identity, ModelOffer, RouteEvidence


def request(model="ollama:chat", recipient="OpenAI"):
    return dict(request_id=str(uuid4()), session_id=str(uuid4()), model=model,
                local_only=False, verified_local=True,
                consent=dict(model=model, recipient=recipient, use=True, sharing=True, billing=True, max_usd=1))


def response(model="chat", finish="stop", **message):
    return dict(model=model, choices=[dict(finish_reason=finish, message={
        "role": "assistant", "content": "CANOPY", **message})])


class Reply(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.object(r.p.BaseAdapter, "api_key", return_value=None))
        self.adapter = AsyncMock()
        self.make = self.enterContext(patch.object(r.p.subscription, "make_adapter", return_value=self.adapter))
        self.calls = []
        self.reply = httpx.Response(200, json=response())

    async def check(self, req):
        async def handle(call):
            self.calls.append(call)
            return self.reply
        return await r.check(req, transport=httpx.MockTransport(handle))

    async def test_local_has_only_fixed_context_and_no_tools(self):
        req = dict(request(), local_only=True, consent=None, context="private")
        result = await self.check(req)
        self.assertEqual(result, dict(schema_version=1, code="answered", model=req["model"],
                                      request_id=req["request_id"], session_id=req["session_id"]))
        call, = self.calls
        self.assertEqual(str(call.url), "http://127.0.0.1:11434/v1/chat/completions")
        self.assertNotIn("authorization", call.headers)
        self.assertEqual(json.loads(call.content), {
            "stream": False, "temperature": 0.0, "max_tokens": 64, "model": "chat",
            "messages": [{"role": "system", "content": r._SYSTEM}, {"role": "user", "content": r._PROMPT}]})

    async def test_never_follow_redirect_or_accept_unproven_answer(self):
        for body in [response("other"), response(finish="length"), response(content="private"),
                     response(tool_calls=[{"name": "x"}]), response(model=None), {"error": "private"}]:
            self.reply = httpx.Response(200, json=body)
            result = await self.check(request())
            self.assertEqual(result["code"], "unverified")
            self.assertNotIn("private", str(result))
        self.reply = httpx.Response(307, headers={"location": "https://example.invalid"})
        self.assertEqual((await self.check(request()))["code"], "unverified")
        self.assertEqual(len(self.calls), 7)

    async def test_reject_before_open(self):
        for req in [request("claude-code:chat"), request("fake:demo"), request("ollama:chat-cloud"),
                    request("openai:gpt-5"), request("openai:unknown"), request("openrouter:chat"),
                    dict(request(), verified_local=False), dict(request("grok-acp:chat", "xAI"), local_only=True)]:
            self.assertNotEqual((await self.check(req))["code"], "answered")
        for key, value in [("use", 1), ("sharing", False), ("billing", None),
                           ("recipient", "Google"), ("model", "codex-app-server:other")]:
            req = request("codex-app-server:chat")
            req["consent"][key] = value
            self.assertNotEqual((await self.check(req))["code"], "answered")
        req = request(OPENAI_PLANNER)
        for limit in (0, 0.000001, True, float("nan"), float("inf")):
            req["consent"]["max_usd"] = limit
            self.assertEqual((await self.check(req))["code"], "budget_exceeded")
        self.make.assert_not_called()
        self.assertFalse(self.calls)

    @patch.object(r.p.subscription, "plan_isolation_verified", lambda _: False)
    async def test_unverified_plans_do_not_start_any_adapter(self):
        for route, recipient in [("codex-app-server", "OpenAI"), ("grok-acp", "xAI"),
                                 ("antigravity-acp", "Google")]:
            result = await self.check(request(route + ":chat", recipient))
            self.assertEqual(result["code"], "tools_unverified")
            self.assertNotIn("reserved_usd", result)
        self.make.assert_not_called()
        self.assertFalse(self.calls)

    async def test_reservation_precedes_api_dispatch_and_survives_cancellation(self):
        import asyncio
        req = request(OPENAI_PLANNER)
        notices = []
        async def cancel(_):
            self.assertEqual(len(notices), 1)
            raise asyncio.CancelledError

        with patch.object(r.p.BaseAdapter, "api_key", return_value="fixture"):
            with self.assertRaises(asyncio.CancelledError):
                await r.check(req, transport=httpx.MockTransport(cancel), on_reserve=notices.append)
        receipt, = notices
        self.assertGreater(receipt["reserved_usd"], 0)
        self.assertEqual(receipt, dict(schema_version=1, code="reserved", model=req["model"],
                                       request_id=req["request_id"], session_id=req["session_id"],
                                       reserved_usd=receipt["reserved_usd"]))

    async def test_api_reservation_survives_failed_or_timed_out_reply(self):
        req = request(OPENAI_PLANNER)
        self.assertNotIn("reserved_usd", await self.check(req))
        with patch.object(r.p.BaseAdapter, "api_key", return_value="fixture"):
            self.reply = httpx.Response(200, json=response(OPENAI_PLANNER.split(":")[1]))
            success = await self.check(req)
            self.assertEqual(success["code"], "answered")
            amount = success["reserved_usd"]
            self.assertGreater(amount, 0)
            self.assertLessEqual(amount, req["consent"]["max_usd"])
            self.reply = httpx.Response(429)
            failure = await self.check(req)
            self.assertEqual(failure["code"], "quota_exhausted")
            self.assertEqual(failure["reserved_usd"], amount)

            def timeout(_):
                raise httpx.ReadTimeout("private")
            expired = await r.check(req, transport=httpx.MockTransport(timeout))
            self.assertEqual(expired["code"], "timeout")
            self.assertEqual(expired["reserved_usd"], amount)
            self.assertNotIn("private", str(expired))

    @patch.object(r.p.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_all_plans_require_company_consent_and_never_try_saved_keys(self):
        with patch.object(r.p.BaseAdapter, "api_key", return_value="saved") as key:
            for route, recipient in [("codex-app-server", "OpenAI"), ("grok-acp", "xAI"),
                                     ("antigravity-acp", "Google")]:
                req = request(route + ":chat", recipient)
                for field, value in [("use", False), ("billing", False), ("recipient", "Anthropic")]:
                    denied = dict(req, consent={**req["consent"], field: value})
                    self.assertNotEqual((await self.check(denied))["code"], "answered")
                self.make.assert_not_called()
                self.adapter.discover.return_value = RouteEvidence(
                    route, (ModelOffer("chat", frozenset({Capability.TEXT}), exact_model=True),),
                    available=True, identity=Identity.SUBSCRIPTION, billing=Billing.INCLUDED,
                    quota_available=False, provider_managed_eligible=True, exact_routing=True,
                    acp_session=AcpSession("session", "model", frozenset({"chat"}), "chat"))
                self.assertEqual((await self.check(req))["code"], "quota_exhausted")
                self.make.reset_mock()
                self.adapter.complete.assert_not_called()
            key.assert_not_called()
            self.assertFalse(self.calls)

    async def test_exact_api_model_and_endpoint(self):
        fixtures = [
            (OPENAI_PLANNER, "OpenAI", "api.openai.com", response(OPENAI_PLANNER.split(":")[1])),
            (CLAUDE_PLANNER, "Anthropic", "api.anthropic.com", dict(model=CLAUDE_PLANNER.split(":")[1],
             role="assistant", stop_reason="end_turn", content=[dict(type="text", text="CANOPY")])),
            (GEMINI_WRITTEN, "Google", "generativelanguage.googleapis.com",
             dict(modelVersion=GEMINI_WRITTEN.split(":")[1], candidates=[dict(
                 finishReason="STOP", content=dict(role="model", parts=[dict(text="CANOPY")]))])),
        ]
        with patch.object(r.p.BaseAdapter, "api_key", return_value="fixture"):
            for model, recipient, host, body in fixtures:
                self.reply = httpx.Response(200, json=body)
                self.assertEqual((await self.check(request(model, recipient)))["code"], "answered")
                call = self.calls[-1]
                self.assertEqual(call.url.host, host)
                self.assertIn(model.split(":")[1], str(call.url) + call.content.decode())
                self.assertNotIn("tools", json.loads(call.content))
                body["modelVersion" if recipient == "Google" else "model"] = "other"
                self.reply = httpx.Response(200, json=body)
                self.assertEqual((await self.check(request(model, recipient)))["code"], "unverified")
        self.assertEqual(len(self.calls), 6)

    @patch.object(r.p.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_quota_before_fixed_subscription_prompt_no_fallback(self):
        route = "codex-app-server"
        req = request(route + ":chat")
        req["consent"]["max_usd"] = 0
        for available in (False, True):
            self.adapter.discover.return_value = RouteEvidence(
                route, (ModelOffer("chat", frozenset({Capability.TEXT}), exact_model=True),),
                available=True, identity=Identity.SUBSCRIPTION, billing=Billing.INCLUDED,
                quota_available=available, provider_managed_eligible=True, exact_routing=True)
            self.adapter.complete.return_value = "CANOPY"
            result = await self.check(req)
            if not available:
                self.assertEqual(result["code"], "quota_exhausted")
                self.adapter.complete.assert_not_called()
            else:
                self.assertEqual(result["code"], "answered")
                self.adapter.complete.assert_awaited_once_with(model="chat", system=r._SYSTEM,
                    user=r._PROMPT, images=[], allow_provider_managed_billing=True)
        self.assertEqual(self.make.call_count, 2)
        self.assertFalse(self.calls)

    @patch.object(r.p.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_acp_requires_exact_offered_model_and_known_quota(self):
        for route, recipient in [("antigravity-acp", "Google"), ("grok-acp", "xAI")]:
            evidence = RouteEvidence(
                route, (ModelOffer("chat", frozenset({Capability.TEXT}), exact_model=True),),
                available=True, identity=Identity.SUBSCRIPTION, billing=Billing.INCLUDED,
                quota_available=True, provider_managed_eligible=True, exact_routing=True,
                acp_session=AcpSession("session", "model", frozenset({"chat"}), "chat"))
            self.adapter.complete.return_value = "CANOPY"
            self.adapter.complete.reset_mock()
            for model, quota in [("chat", None), ("other", True), ("chat", False)]:
                self.adapter.discover.return_value = replace(evidence, quota_available=quota)
                result = await self.check(request(route + ":" + model, recipient))
                self.assertNotEqual(result["code"], "answered")
                self.adapter.complete.assert_not_called()
            self.adapter.discover.return_value = evidence
            result = await self.check(request(route + ":chat", recipient))
            self.assertEqual(result["code"], "answered")
            self.adapter.complete.assert_awaited_once()
        self.assertFalse(self.calls)

    async def test_sharing_toggle_never_adds_task_or_screen_data(self):
        with patch.object(r.p.BaseAdapter, "api_key", return_value="fixture"):
            for choice in (False, True):
                req = dict(request(OPENAI_PLANNER), sendNamesAndText=choice,
                           task="private task", frame="private screen", names=["private file"])
                self.reply = httpx.Response(200, json=response(OPENAI_PLANNER.split(":")[1]))
                self.assertEqual((await self.check(req))["code"], "answered")
        first, second = self.calls
        self.assertEqual(first.content, second.content)
        self.assertNotIn(b"private", first.content)
        self.assertEqual(json.loads(first.content)["messages"], [
            {"role": "system", "content": r._SYSTEM}, {"role": "user", "content": r._PROMPT}])
