"""A loopback helper and delayed in-memory provider. No API or desktop access."""
import asyncio
import os
import secrets
import unittest
from unittest.mock import patch

import httpx

import websockets

from canopy_brain.audio.stt import OpenAIWhisperSTT
from canopy_brain.decision_adapters import DecisionConfig, Question, ask
from canopy_brain.protocol import Envelope, make_owner_proof
from canopy_brain.providers import BudgetExceededError, ProviderSpec
from canopy_brain.server import CanopyBrainServer


class RecordedSpendTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        token, nonce = secrets.token_hex(), secrets.token_hex()
        spec = ProviderSpec("openai", "gpt-6.2-sol")
        server = CanopyBrainServer(owner_token=token, providers=[spec])
        self.server, self.token = server, token
        listener = await self.enterAsyncContext(websockets.serve(server.handle_connection, "127.0.0.1", 0))
        url = f"ws://127.0.0.1:{listener.sockets[0].getsockname()[1]}/v1/session"
        self.url = url
        self.ws = await self.enterAsyncContext(websockets.connect(url))
        await self.ws.send(Envelope("session.create", dict(
            owner_nonce=nonce, owner_proof=make_owner_proof(token, nonce),
            capabilities=["budget.reserve.v1", "task.started"],
        )).to_json())
        reply = await self.receive("session.created")
        self.assertIn("budget.reserve.v1", reply.data["capabilities"])
        self.sid = reply.session
        self.session = server.sessions[self.sid]
        self.session.budget.spent_usd = 0.10
        self.sent = asyncio.Event()
        self.finish = asyncio.Event()

        class SlowProvider:
            def endpoint_url(inner):
                return None

            async def stream_lines(inner, **kwargs):
                self.sent.set()
                await self.finish.wait()
                yield "scroll down"

        provider = SlowProvider()
        provider.spec = spec
        self.session.router.adapters = [provider]

        async def plan(text):
            async for _ in self.session.router.stream_plan_lines(prompt=text):
                pass
            return {"task": {"status": "response", "summary": "Reply"}}

        self.session.run_task = plan

    async def receive(self, kind):
        event = Envelope.from_json(await asyncio.wait_for(self.ws.recv(), 2))
        self.assertEqual(event.type, kind, event.data)
        return event

    async def reserve(self):
        await self.ws.send(Envelope("input.text.append", {"text": "help"}, session=self.sid).to_json())
        await self.receive("task.started")
        reservation = await self.receive("budget.reserve")
        self.assertGreater(reservation.data["committed_usd"], 0.10)
        self.assertAlmostEqual(reservation.data["committed_usd"], 0.10 + self.session.budget.reserved_usd)
        self.assertFalse(self.sent.is_set())
        return reservation.data["request_id"]

    async def record(self, key):
        await self.ws.send(Envelope("budget.recorded", {"request_id": key}, session=self.sid).to_json())

    async def test_disconnect_before_recording_never_sends(self):
        await self.reserve()
        await self.record("unrelated")
        await self.ws.close()
        await self.assert_released()

    async def test_slow_provider_stopped_after_ack_keeps_upper_bound(self):
        await self.record(await self.reserve())
        await asyncio.wait_for(self.sent.wait(), 2)
        reserved = self.session.budget.reserved_usd
        await self.ws.close()
        await asyncio.wait_for(self.session_closed(), 2)
        self.assertGreater(reserved, 0)
        self.assertEqual(self.session.budget.reserved_usd, reserved)

    async def session_closed(self):
        while self.session.budget.reservations[-1].status == "pending":
            await asyncio.sleep(0.01)

    async def test_result_precedes_report_without_losing_unknown_usage(self):
        await self.record(await self.reserve())
        await asyncio.wait_for(self.sent.wait(), 2)
        self.finish.set()
        await self.receive("task.updated")
        report = await self.receive("budget.update")
        self.assertGreater(report.data["reserved_usd"], 0)
        self.assertEqual(report.data["unknown_usage_reservations"], 1)

    async def test_untracked_paid_path_cannot_send(self):
        with self.assertRaises(BudgetExceededError):
            self.session.budget.reserve("openai", 30, 20, model="gpt-6.2-sol")

    async def assert_released(self):
        await asyncio.wait_for(self.session_closed(), 2)
        self.assertFalse(self.sent.is_set())
        budget = self.session.budget
        self.assertEqual(budget.calls, 0)
        self.assertEqual(budget.reserved_usd, 0)
        self.assertEqual(budget.reserved_tokens, 0)
        self.assertEqual(budget.spent_usd, 0.10)
        self.assertTrue(all(r.status == "released" for r in budget.reservations))

    async def test_no_answer_times_out_without_submitting(self):
        self.server.SPEND_RECORD_TIMEOUT = 0.05
        await self.reserve()
        await self.receive("task.updated")
        await self.assert_released()

    async def test_refusal_and_replayed_id_cannot_authorize_next_call(self):
        key = await self.reserve()
        await self.ws.send(Envelope("budget.refused", {"request_id": key}, session=self.sid).to_json())
        await self.receive("task.updated")
        await self.receive("budget.update")
        await self.assert_released()
        self.server.SPEND_RECORD_TIMEOUT = 0.1
        self.assertNotEqual(await self.reserve(), key)
        await self.record(key)
        await self.receive("task.updated")
        await self.assert_released()

    async def test_stop_during_wait_does_not_wait_for_timeout(self):
        self.server.SPEND_RECORD_TIMEOUT = 60
        key = await self.reserve()
        await self.ws.send(Envelope("task.dismiss", {}, session=self.sid).to_json())
        await self.record(key)
        await self.receive("task.updated")
        await self.assert_released()

    async def test_other_authenticated_session_and_unpaired_socket_cannot_record(self):
        self.server.SPEND_RECORD_TIMEOUT = 0.5
        key = await self.reserve()
        async with websockets.connect(self.url) as peer:
            await peer.send(Envelope("budget.recorded", {"request_id": key}, session=self.sid).to_json())
            self.assertEqual(Envelope.from_json(await peer.recv()).type, "error")
        async with websockets.connect(self.url) as peer:
            nonce = secrets.token_hex()
            await peer.send(Envelope("session.create", dict(owner_nonce=nonce,
                owner_proof=make_owner_proof(self.token, nonce), capabilities=["budget.reserve.v1"])).to_json())
            sid = Envelope.from_json(await peer.recv()).session
            await peer.send(Envelope("budget.recorded", {"request_id": key}, session=sid).to_json())
            await peer.send(Envelope("budget.recorded", {"request_id": key}, session=self.sid).to_json())
            self.assertEqual(Envelope.from_json(await peer.recv()).type, "error")
        await self.receive("task.updated")
        await self.assert_released()

    async def test_legacy_client_and_local_model_do_not_wait(self):
        nonce = secrets.token_hex()
        peer = await self.enterAsyncContext(websockets.connect(self.url))
        await peer.send(Envelope("session.create", dict(owner_nonce=nonce,
            owner_proof=make_owner_proof(self.token, nonce))).to_json())
        reply = Envelope.from_json(await asyncio.wait_for(peer.recv(), 2))
        other = self.server.sessions[reply.session]
        self.assertNotIn("budget.reserve.v1", reply.data["capabilities"])
        self.assertIsNone(other.budget.record_spend)
        paid = await other.budget.reserve_recorded("openai", 2, 5, model="gpt-6.2-sol", role="planner")
        self.assertGreater(paid.reserved_usd, 0)
        local = await asyncio.wait_for(self.session.budget.reserve_recorded(
            "ollama", 2, 5, model="local", role="planner"), 0.5)
        self.assertEqual(local.reserved_usd, 0)

    async def test_decisions_and_speech_wait_for_recording_before_http(self):
        self.enterContext(patch.dict(os.environ, {"OPENAI_API_KEY": "test-fixture"}, clear=True))
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {
            "openai:gpt-4o-mini-transcribe": (2.50, 10.00),
        }))
        sent = []

        def respond(request):
            sent.append(request.url.path)
            if request.url.path.endswith("transcriptions"):
                return httpx.Response(200, json={"text": "test"})
            return httpx.Response(200, json=dict(model="gpt-6-luna",
                answers=[dict(type="predicate", name="is_for_me", probability=0.98)],
                usage=dict(input_tokens=42, output_tokens=0, total_tokens=42)))

        transport = httpx.MockTransport(respond)
        budget = self.session.budget
        speech = OpenAIWhisperSTT(budget=budget, transport=transport)
        for index, call in enumerate((
            lambda: ask(DecisionConfig("openai:gpt-6-luna", True, True),
                        Question("is_for_me", "Is this for Pip?"), "test", budget=budget,
                        egress=self.session.egress, privacy=self.session.privacy, transport=transport,
                        allowed=lambda: True),  # The user turned on sharing with this company.
            lambda: speech.transcribe(bytes(400)),
        )):
            for approve in (False, True):
                task = asyncio.create_task(call())
                reservation = await self.receive("budget.reserve")
                self.assertEqual(len(sent), index)
                self.assertGreater(reservation.data["committed_usd"], budget.spent_usd)
                key = reservation.data["request_id"]
                if approve:
                    await self.record(key)
                    await asyncio.wait_for(task, 2)
                    self.assertEqual(len(sent), index + 1)
                else:
                    await self.ws.send(Envelope("budget.refused", {"request_id": key}, session=self.sid).to_json())
                    with self.assertRaises(BudgetExceededError):
                        await task
                    self.assertEqual(len(sent), index)
                self.assertAlmostEqual(budget.reserved_usd, 0)
