"""A loopback helper and delayed in-memory provider. No API or desktop access."""
import asyncio
import secrets
import unittest

import websockets

from canopy_brain.protocol import Envelope, make_owner_proof
from canopy_brain.providers import BudgetExceededError, ProviderSpec
from canopy_brain.server import CanopyBrainServer


class RecordedSpendTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        token, nonce = secrets.token_hex(), secrets.token_hex()
        spec = ProviderSpec("openai", "gpt-6.2-sol")
        server = CanopyBrainServer(owner_token=token, providers=[spec])
        listener = await self.enterAsyncContext(websockets.serve(server.handle_connection, "127.0.0.1", 0))
        url = f"ws://127.0.0.1:{listener.sockets[0].getsockname()[1]}/v1/session"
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
        self.assertFalse(self.sent.is_set())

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
