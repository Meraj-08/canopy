"""Capture real planner inputs at synthetic adapter boundaries. No sockets or model calls."""
import asyncio
import json
import uuid
import unittest
from unittest.mock import AsyncMock, patch

import httpx

if __package__:
    from .test_provider_streaming import Body, event
    from .test_subscription_runtime import adapter
else:
    from test_provider_streaming import Body, event
    from test_subscription_runtime import adapter

from canopy_brain.egress.catalog import GEMINI_WRITTEN, OPENAI_PLANNER
from canopy_brain.egress.policy import EgressViolation
from canopy_brain.goal_check import verify_goal
from canopy_brain.protocol import AXElement, Envelope, MediaRequirement, SameLabel, make_owner_proof
from canopy_brain.providers import BaseAdapter, GeminiAdapter, parse_provider_spec
from canopy_brain.server import CanopyBrainServer

GOAL = "Explain the available options"
CHOICE = dict(provider=GEMINI_WRITTEN, company="Google", send_names_and_text=True)
TOKEN = "offline-fixture-" * 3


class Capture(BaseAdapter):
    def __init__(self, spec, requests, fail):
        super().__init__(spec)
        self.requests = requests
        self.fail = fail
        self.reply = 'say "Check the available options"'

    async def stream_lines(self, *, prompt, system, frame_jpeg):
        self.requests.append((self.spec.full_name, json.loads(prompt), frame_jpeg))
        if self.fail:
            raise RuntimeError("synthetic refusal")
        yield self.reply


class TaskText(unittest.IsolatedAsyncioTestCase):
    def session(self, choice=None, routes=(GEMINI_WRITTEN,), owner=True, **kwargs):
        server = CanopyBrainServer(providers=list(map(parse_provider_spec, routes)),
                                   owner_token=TOKEN if owner else None)
        data = dict(owner_nonce="test", owner_proof=make_owner_proof(TOKEN, "test"), **kwargs)
        if choice is not None:
            data["task_text"] = choice
        s, _ = server._create(data, AsyncMock())
        self.requests = []
        s.router.adapters = [Capture(spec, self.requests, i < len(routes)-1)
                             for i, spec in enumerate(s.router.specs)]
        s.active_app = "private.application"
        s.memory_text = "private memory"
        s.transient_layer = "private layer"
        s.update_elements([
            AXElement(1, "AXButton", "Search", (1, 2, 3, 4)),
            AXElement(2, "AXButton", "private.pdf", (1, 2, 3, 4),
                      same_label=SameLabel(1, 2, "private collection", True)),
            AXElement(3, "AXStaticText", "private page", (1, 2, 3, 4), value_preview="never project"),
        ])
        return s

    def basic(self, request):
        _, payload, image = request
        self.assertEqual(payload["goal"], GOAL)
        self.assertEqual(payload["controls"][0]["label"], "Search")
        self.assertNotIn("private", json.dumps(payload))
        self.assertIsNone(image)

    async def test_default_mismatch_and_invalid(self):
        for choice in (None, {}, [], "yes", dict(CHOICE, company="OpenAI"), dict(CHOICE, provider=OPENAI_PLANNER),
                       dict(CHOICE, provider="gemini:gemini-4-carbon"), dict(CHOICE, send_names_and_text=1),
                       dict(CHOICE, send_names_and_text="true"), dict(CHOICE, provider=[]), dict(CHOICE, company=1),
                       dict(CHOICE, send_names_and_text=False), dict(CHOICE, screenshot=True)):
            with self.subTest(choice=choice):
                await self.session(choice).run_task(GOAL)
                self.basic(self.requests[0])
        await self.session(CHOICE, owner=False).run_task(GOAL)
        self.basic(self.requests[0])

    async def test_other_sessions_cannot_acquire_the_grant(self):
        for options in (dict(local_only=True), dict(integration_mode="external_agent_uses_canopy"),
                        dict(capabilities=["realtime.hints.v1", "realtime.hints.text.v1"], max_spend_usd=0.1)):
            s = self.session(CHOICE, **options)
            self.assertIsNone(s.task_text_recipient)
            self.assertFalse(s.screen_authorized)

    async def test_opt_in_and_reconnect_without_grant(self):
        s = self.session(CHOICE)
        await s.run_task(GOAL)
        self.assertIn("private.pdf", str(self.requests))
        self.assertIn("private page", str(self.requests))
        self.assertNotIn("never project", str(self.requests))
        self.assertFalse(s.screen_authorized)
        s.stop_all()
        self.assertIsNone(s.task_text_recipient)
        await self.session().run_task(GOAL)
        self.basic(self.requests[0])

    async def test_fallback_does_not_inherit(self):
        for fallback in (OPENAI_PLANNER, GEMINI_WRITTEN):
            await self.session(CHOICE, (GEMINI_WRITTEN, fallback)).run_task(GOAL)
            first, second = self.requests
            self.assertIn("private.pdf", str(first))
            self.basic(second)

    async def test_untrusted_control_metadata(self):
        s = self.session()
        s.update_elements([AXElement(1, "private role", "Search", (0, 0, 1, 1)),
                           AXElement(2, "AXButton", "Find", ("private.pdf", 0, 1, 1))])
        await s.run_task(GOAL)
        self.assertNotIn("private", str(self.requests))
        self.assertEqual(len(self.requests[0][1]["controls"]), 1)

    async def test_local(self):
        await self.session(routes=("ollama:fixture",)).run_task(GOAL)
        self.assertIn("private.pdf", str(self.requests))

    async def test_no_screenshot(self):
        for choice in (None, CHOICE):
            s = self.session(choice, screen_authorized=True)
            s.latest_frame_jpeg = b"synthetic"
            s.frame_observation = s.observation_id
            await s.run_task(GOAL)
            self.assertIsNone(self.requests[0][2])
            self.assertFalse(s.privacy.audit_log()[0]["frame_included"])
            s.media_requirement = MediaRequirement.IMAGE_REQUIRED
            result = await s.run_task(GOAL)
            self.assertEqual(result["task"]["status"], "blocked")
            self.assertIn("local model", result["task"]["summary"])
            self.assertEqual(len(self.requests), 1)

    async def test_secret_block_before_adapter(self):
        for choice in (None, CHOICE):
            s = self.session(choice)
            await s.run_task("OTP 123456")
            s.update_elements([AXElement(1, "AXButton", "PIN 4821", (0, 0, 1, 1))])
            await s.run_task(GOAL)
            self.assertEqual(self.requests, [])

    async def test_verification_receipts(self):
        s = self.session()
        s.active_app = "com.apple.finder"
        receipt = dict(action="focus", before=s.active_app, after=s.active_app,
                       evidence="AX private page readback", document_id="private.pdf")
        await verify_goal(s, GOAL, [receipt], {})
        self.assertNotIn("private", str(self.requests))
        self.assertEqual(self.requests[0][1]["receipts"][0]["action"], "focus")

    async def test_subscription_revoked_while_discovering(self):
        route = "antigravity-acp"
        spec = parse_provider_spec(route + ":model")
        server = CanopyBrainServer(providers=[spec], owner_token=TOKEN, subscription_allow_cloud=True)
        s, _ = server._create(dict(owner_nonce="test", owner_proof=make_owner_proof(TOKEN, "test"),
                                   task_text=dict(CHOICE, provider=spec.full_name)), AsyncMock())
        s.update_elements([AXElement(1, "AXButton", "private.pdf", (1, 2, 3, 4))])
        first, second = adapter(route), adapter(route)

        async def revoke():
            s.stop_all()
            return second.discover.return_value

        second.discover.side_effect = revoke
        with patch("canopy_brain.subscription.make_adapter", side_effect=[first, second]):
            await s.run_task(GOAL)
            self.assertIn("private.pdf", first.complete.await_args.kwargs["user"])
            self.assertEqual(first.complete.await_args.kwargs["images"], [])
            with self.assertRaises(EgressViolation):
                await s.run_task(GOAL)
        second.complete.assert_not_awaited()

    async def test_serialized_gemini_request(self):
        bodies = []

        def capture(request):
            bodies.append(json.loads(request.content))
            reply = dict(content=dict(parts=[dict(text='say "Check"')]), finishReason="STOP")
            return httpx.Response(200, stream=Body(event(dict(candidates=[reply]))))

        for choice in (None, CHOICE, None, dict(CHOICE, company="OpenAI")):
            s = self.session(choice)
            spec, = s.router.specs
            s.router.adapters = [GeminiAdapter(spec, transport=httpx.MockTransport(capture))]
            s.latest_frame_jpeg = b"synthetic"
            s.frame_observation = s.observation_id
            with patch.object(GeminiAdapter, "api_key", return_value="fixture"):
                await s.run_task(GOAL)
            content, = bodies.pop()["contents"]
            part, = content["parts"]
            self.assertEqual(set(part), {"text"})
            self.assertEqual(json.loads(part["text"])["goal"], GOAL)
            self.assertEqual("private" in part["text"], choice == CHOICE)
            audit, = s.privacy.audit_log()
            self.assertEqual(audit["char_count"], len(part["text"]))
            self.assertFalse(audit["frame_included"])

    async def test_live_recovery_two_turns(self):
        for choice in (None, dict(CHOICE, send_names_and_text=False), CHOICE, dict(CHOICE, provider=OPENAI_PLANNER)):
            with self.subTest(choice=choice):
                s = self.session(choice, mode="drive", drive_consent=True, screen_authorized=True)
                s.active_app = "com.apple.TextEdit"
                s.elements[1].role = "AXTextField"
                s.latest_frame_jpeg = b"synthetic"
                s.frame_observation = s.observation_id
                s.router.adapters[0].reply = "focus #1"
                s.desktop = AsyncMock()

                async def observe(command, permit):
                    s.elements[1].focused = True
                    s.update_elements(list(s.elements.values()))
                    return {"ok": True, "status": "verified", "evidence": "private feedback"}

                s.desktop.execute.side_effect = observe
                await s.run_task(GOAL)
                first, second = self.requests
                self.assertEqual(second[1]["feedback"][0]["action"], "focus")
                for _, payload, frame in (first, second):
                    self.assertEqual(payload["goal"], GOAL)
                    self.assertIsNone(frame)
                    for marker in ("private.pdf", "private collection", "private page", "private memory"):
                        self.assertEqual(marker in str(payload), choice == CHOICE, marker)
                self.assertEqual("private feedback" in str(second), choice == CHOICE)

    async def test_switch_away_and_back_does_not_restore_consent(self):
        route = "antigravity-acp"
        spec = parse_provider_spec(route + ":model")
        server = CanopyBrainServer(providers=[spec], owner_token=TOKEN, subscription_allow_cloud=True)
        inbound, outbound = asyncio.Queue(), asyncio.Queue()

        class Wire:
            async def __aiter__(self):
                while (message := await inbound.get()) is not None:
                    yield message

            async def send(self, wire):
                outbound.put_nowait(Envelope.from_json(wire))

        async def read(kind):
            event = await asyncio.wait_for(outbound.get(), 2)
            self.assertEqual(event.type, kind)
            return event

        connection = asyncio.create_task(server.handle_connection(Wire()))
        try:
            inbound.put_nowait(Envelope("session.create", dict(
                owner_nonce="test", owner_proof=make_owner_proof(TOKEN, "test"),
                task_text=dict(CHOICE, provider=spec.full_name), capabilities=["planner.model.switch"]
            )).to_json())
            sid = (await read("session.created")).session
            s = server.sessions[sid]
            self.assertEqual(s.task_text_recipient, spec)
            s.update_elements([AXElement(1, "AXButton", "private.pdf", (1, 2, 3, 4))])
            for vendor in ("codex-acp", route):
                sub = adapter(vendor)
                with patch("canopy_brain.subscription.make_adapter", return_value=sub):
                    inbound.put_nowait(Envelope("planner.model.switch", dict(
                        request_id=str(uuid.uuid4()), provider=vendor + ":model",
                        subscription_allow_cloud=True, task_text=CHOICE), session=sid).to_json())
                    for status in ("pending", "applied"):
                        self.assertEqual((await read("planner.model.switch.result")).data["status"], status)
                    await s.run_task(GOAL)
                    await read("planner.model.active")
                    request = sub.complete.await_args.kwargs
                    self.assertNotIn("private.pdf", request["user"])
                    self.assertEqual(json.loads(request["user"])["goal"], GOAL)
                    self.assertEqual(request["images"], [])
        finally:
            inbound.put_nowait(None)
            await asyncio.wait_for(connection, 2)
