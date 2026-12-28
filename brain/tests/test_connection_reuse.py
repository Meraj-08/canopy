"""One open model connection per session and recipient. Real loopback sockets, no provider and no key."""
import asyncio
import importlib.util
import os
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

if __package__:
    from .test_incremental_execution import APP, IncrementalFixture, delta
else:
    from test_incremental_execution import APP, IncrementalFixture, delta

from canopy_brain import providers
from canopy_brain.providers import ModelRouter, ProviderSpec, parse_provider_spec
from canopy_brain.telemetry import TelemetryRecorder

_path = Path(__file__).resolve().parents[2] / "benchmarks" / "speed" / "first_step.py"
_spec = importlib.util.spec_from_file_location("canopy_first_step", _path)
first_step = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(first_step)

KEY = "CANOPY_SPEED_FIXTURE"


class ConnectionReuse(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.enterContext(patch.dict(os.environ, {KEY: "not-a-key"}))
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {"openai:fixture": (0.01, 0.01)}))
        self.stub = await self.enterAsyncContext(first_step.Stub(0, 0, 0))

    def router(self):
        router = ModelRouter([ProviderSpec("openai", "fixture", "https://api.openai.com/v1", KEY)])
        router.adapters[0].transport = first_step.Loopback(self.stub.port)

        async def close():
            await asyncio.gather(*router.close_connections())
        self.addAsyncCleanup(close)
        return router

    async def ask(self, router, reply="focus #1"):
        self.stub.replies.append(reply)
        _, lines, _ = await router.stream_plan(prompt="{}", system="s")
        return lines

    async def test_next_call_reuses_the_connection_and_records_measured_transport(self):
        router = self.router()
        self.assertEqual(await self.ask(router), ["focus #1"])
        opened = dict(router.last_timing)
        self.assertEqual(await self.ask(router, "focus #2"), ["focus #2"])
        self.assertEqual((self.stub.connections, self.stub.requests), (1, 2))
        self.assertIs(opened["connection_reused"], False)
        self.assertIs(router.last_timing["connection_reused"], True)
        self.assertGreater(opened["transport_ms"], 0)
        self.assertGreater(router.last_timing["transport_ms"], 0)

    async def test_transport_without_a_socket_stays_unmeasured(self):
        router = self.router()
        router.adapters[0].transport = httpx.MockTransport(lambda _: httpx.Response(
            200, content=delta("focus #1\n") + b"data: [DONE]\n\n"))
        await router.stream_plan(prompt="{}", system="s")
        self.assertIsNone(router.last_timing["transport_ms"])
        self.assertIsNone(router.last_timing["connection_reused"])

    async def test_sessions_never_share_a_connection(self):
        await self.ask(self.router())
        await self.ask(self.router())
        self.assertEqual(self.stub.connections, 2)

    async def test_stop_and_model_change_close_the_connection(self):
        for change in ("stop", "model"):
            with self.subTest(change):
                router = self.router()
                await self.ask(router)
                client, adapter = router.adapters[0]._client, router.adapters[0]
                if change == "stop":
                    closing = router.close_connections()
                else:
                    router.select_subscription([parse_provider_spec("codex-app-server:test")])
                    closing = list(providers._CLOSING)
                self.assertIsNone(adapter._client)
                await asyncio.gather(*closing)
                self.assertTrue(client.is_closed)

    async def test_changed_or_removed_key_closes_the_connection_before_anything_is_sent(self):
        router = self.router()
        await self.ask(router)
        client = router.adapters[0]._client
        os.environ[KEY] = "another-key"
        await self.ask(router)
        self.assertEqual(self.stub.connections, 2)
        self.assertTrue(client.is_closed)
        client = router.adapters[0]._client
        del os.environ[KEY]
        self.stub.replies.append("focus #1")
        await router.stream_plan(prompt="{}", system="s")
        await asyncio.sleep(0)
        self.assertIsNot(client, router.adapters[0]._client)
        self.assertEqual(self.stub.connections, 3)

    async def test_idle_connection_is_closed_without_another_call(self):
        router = self.router()
        with patch.object(providers, "_KEEP_OPEN_S", 0.02):
            await self.ask(router)
            client = router.adapters[0]._client
            await asyncio.sleep(0.06)
        self.assertIsNone(router.adapters[0]._client)
        self.assertTrue(client.is_closed)

    async def test_unfinished_reply_is_never_reused(self):
        router = self.router()
        self.stub.chunk = 0.02
        self.stub.replies.append("focus #1\nfocus #2\nfocus #3\n")
        source = router.stream_plan_lines(prompt="{}", system="s")
        await anext(source)
        await source.aclose()
        self.stub.chunk = 0
        self.assertEqual(await self.ask(router), ["focus #1"])
        self.assertEqual(self.stub.connections, 2)

    async def test_reply_that_never_ends_costs_a_bounded_wait(self):
        async def body():
            yield delta("focus #1") + b"data: [DONE]\n\n"
            await asyncio.Future()
        router = self.router()
        router.adapters[0].transport = httpx.MockTransport(lambda _: httpx.Response(200, content=body()))
        async with asyncio.timeout(1):
            _, lines, _ = await router.stream_plan(prompt="{}", system="s")
        self.assertEqual(lines, ["focus #1"])

    async def test_no_cookies_are_carried_between_calls(self):
        seen = []

        def handle(request):
            seen.append(request.headers.get("cookie"))
            return httpx.Response(200, headers={"Set-Cookie": "id=1; Path=/"},
                                  content=delta("focus #1\n") + b"data: [DONE]\n\n")
        router = self.router()
        router.adapters[0].transport = httpx.MockTransport(handle)
        for _ in range(2):
            await router.stream_plan(prompt="{}", system="s")
        self.assertEqual(seen, [None, None])

    async def test_local_and_user_servers_are_not_kept_open(self):
        router = ModelRouter([ProviderSpec("ollama", "fixture", "http://127.0.0.1:11434/v1")])
        router.adapters[0].transport = first_step.Loopback(self.stub.port)
        for _ in range(2):
            await self.ask(router)
        self.assertIsNone(router.adapters[0]._client)
        self.assertEqual(self.stub.connections, 2)

    async def test_whole_simulated_task_uses_one_connection_and_real_timings(self):
        telemetry = TelemetryRecorder()
        await first_step.run(self.stub, 0, telemetry)
        self.assertEqual((self.stub.connections, self.stub.requests), (1, 5))
        steps = [s for s in telemetry.samples if s.command == "ax_press"]
        self.assertEqual(len(steps), 3)
        self.assertTrue(all(s.transport_ms > 0 for s in steps))
        # The scripted Mac sends no measurement, so none is recorded.
        self.assertTrue(all(s.app_response_ms is None for s in steps))
        self.assertFalse(providers._CLOSING)


class CompleteStepThenTrouble(IncrementalFixture):
    async def step(self, chunks):
        await self.start(chunks)
        cmd_id = await self.action()
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[dict(self.field, ref=7)])
        self.post("action.result", cmd_id=cmd_id, ok=True, verified=True, evidence="Matched editor",
                  dispatch_certainty="observed_effect", app_response_ms=12.5)

    async def test_contradiction_after_a_streamed_step_prevents_the_next_write(self):
        release = asyncio.Event()

        async def chunks():
            yield delta("focus #1\n")
            await release.wait()
            yield b'data: {"error": {"message": "withdrawn"}}\n\n'

        await self.start(chunks)
        cmd_id = await self.action()
        release.set()
        await asyncio.sleep(0.02)
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[dict(self.field, ref=7)])
        self.result(cmd_id)
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["task"]["status"], "failed")
        self.assertEqual((outcome["task"]["commands_dispatched"], len(self.requests)), (1, 1))

    FINISH = b'data: {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}\n\n'

    async def test_confirmed_last_command_is_sent_before_the_reply_closes(self):
        release = asyncio.Event()

        async def chunks():
            if len(self.requests) > 1:
                yield delta('say "ok"\n') + b"data: [DONE]\n\n"
                return
            yield delta("focus #1")
            yield self.FINISH
            await release.wait()
            yield b"data: [DONE]\n\n"

        await self.start(chunks)
        cmd_id = await self.action()
        self.assertFalse(self.closed.is_set())
        release.set()
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[dict(self.field, ref=7)])
        self.result(cmd_id)
        self.assertEqual((await self.read("task.updated")).data["task"]["commands_verified"], 1)

    async def test_unfinished_command_text_is_never_sent(self):
        async def chunks():
            yield delta("focus #1")
            await asyncio.Future()

        await self.start(chunks)
        await asyncio.sleep(0.1)
        self.assertTrue(self.outgoing.empty())
        self.assertIsNone(self.session.desktop.pending)

    async def test_trouble_after_the_confirmed_command_stops_the_next_step(self):
        for trouble in (b'data: {"error": {"message": "withdrawn"}}\n\n',
                        b'data: {"choices": [{"index": 0, "delta": {"content": "focus #2"}}]}\n\n', b""):
            with self.subTest(trouble):
                await self.asyncSetUp()
                release = asyncio.Event()

                async def chunks():
                    yield delta("focus #1")
                    yield self.FINISH
                    await release.wait()
                    yield trouble

                await self.start(chunks)
                cmd_id = await self.action()
                release.set()
                await asyncio.sleep(0.02)
                self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[dict(self.field, ref=7)])
                self.result(cmd_id)
                task = (await self.read("task.updated")).data["task"]
                self.assertEqual((task["status"], task["commands_dispatched"], len(self.requests)), ("failed", 1, 1))

    async def test_plan_from_a_screen_that_changed_late_is_not_sent(self):
        planning, release = asyncio.Event(), asyncio.Event()

        async def chunks():
            if len(self.requests) == 2:
                planning.set()
                await release.wait()
            yield delta("focus #1\n" if len(self.requests) == 1 else "focus #7\n") + b"data: [DONE]\n\n"

        await self.start(chunks)
        cmd_id = await self.action()
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[dict(self.field, ref=7)])
        self.result(cmd_id)
        await planning.wait()
        self.post("ax.invalidated")
        await asyncio.sleep(0.02)
        release.set()
        # The Mac is asked to look again. The step planned from the old screen never goes out.
        await self.action("inspect")

    async def test_app_response_is_recorded_from_the_mac_only(self):
        async def chunks():
            yield delta('focus #1\n' if len(self.requests) == 1 else 'say "ok"\n')
            yield b"data: [DONE]\n\n"

        await self.step(chunks)
        outcome = (await self.read("task.updated")).data
        self.assertNotIn("app_response_ms", str(outcome["results"]))
        self.assertEqual([s.app_response_ms for s in self.session.telemetry.samples if s.command == "focus"], [12.5])

    async def test_stop_closes_the_open_connection(self):
        async def chunks():
            yield delta("focus #1\n")
            await asyncio.Future()

        await self.start(chunks)
        await self.action()
        client = self.session.router.adapters[0]._client
        self.assertFalse(client.is_closed)
        self.post("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        await asyncio.sleep(0.02)
        self.assertTrue(client.is_closed)
        self.assertIsNone(self.session.router.adapters[0]._client)

    async def test_cancel_during_producer_wait_cancels_the_producer(self):
        from canopy_brain.recovery import _LiveTurn

        turn = object.__new__(_LiveTurn)
        turn.session = self.session
        turn.first = None
        turn.producer = asyncio.create_task(asyncio.sleep(10))
        self.session.router.last_timing = {"reply_complete": True}
        stopper = asyncio.create_task(turn._stop_producer())
        await asyncio.sleep(0.01)
        stopper.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await stopper
        self.assertTrue(turn.producer.done())


class StaleConnectionRetry(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.enterContext(patch.dict(os.environ, {KEY: "not-a-key"}))
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {"openai:fixture": (0.01, 0.01)}))

    async def _serve(self, handler):
        writers = []

        async def wrapped(reader, writer):
            writers.append(writer)
            try:
                await handler(reader, writer)
            except (asyncio.IncompleteReadError, ConnectionError):
                pass
            finally:
                writer.close()

        server = await asyncio.start_server(wrapped, "127.0.0.1", 0)
        self.addAsyncCleanup(_close_server, server, writers)
        return server.sockets[0].getsockname()[1]

    def _router(self, port):
        router = ModelRouter([ProviderSpec("openai", "fixture", "https://api.openai.com/v1", KEY)])
        router.adapters[0].transport = first_step.Loopback(port)

        async def close():
            await asyncio.gather(*router.close_connections())
        self.addAsyncCleanup(close)
        return router

    async def test_dropped_kept_connection_requires_explicit_retry_after_send(self):
        connections = 0
        requests = 0

        async def handle(reader, writer):
            nonlocal connections, requests
            connections += 1
            while True:
                head = await reader.readuntil(b"\r\n\r\n") if not reader.at_eof() else b""
                if not head:
                    break
                length = 0
                for line in head.decode().split("\r\n"):
                    if line.lower().startswith("content-length:"):
                        length = int(line.split(":", 1)[1].strip())
                if length:
                    await reader.readexactly(length)
                requests += 1
                if requests == 2:
                    # Drop the kept socket immediately without sending response headers.
                    writer.close()
                    await writer.wait_closed()
                    return
                body = delta(f"focus #{requests}\n") + b"data: [DONE]\n\n"
                writer.write(
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/event-stream\r\n"
                    b"Connection: keep-alive\r\n"
                    + f"Content-Length: {len(body)}\r\n\r\n".encode()
                    + body
                )
                await writer.drain()

        port = await self._serve(handle)
        router = self._router(port)
        _, first, _ = await router.stream_plan(prompt="{}", system="s")
        self.assertEqual(first, ["focus #1"])
        first_client = router.adapters[0]._client
        # The peer read the entire request. A missing reply cannot rule out a charge.
        with self.assertRaisesRegex(RuntimeError, "Planner failed"):
            await router.stream_plan(prompt="{}", system="s")
        self.assertEqual((connections, requests), (1, 2))
        pending = router.budget.reservations[-1]
        self.assertEqual(pending.status, "failed_pending")

        # A new caller request can reconnect without settling the lost reply.
        _, retry, _ = await router.stream_plan(prompt="{}", system="s")
        self.assertEqual(retry, ["focus #3"])
        self.assertEqual(pending.status, "failed_pending")
        self.assertEqual((connections, requests), (2, 3))
        self.assertIsNot(router.adapters[0]._client, first_client)

    async def test_new_connection_transport_error_does_not_retry(self):
        connections = 0

        async def handle(reader, writer):
            nonlocal connections
            connections += 1
            writer.close()
            await writer.wait_closed()

        port = await self._serve(handle)
        router = self._router(port)
        with self.assertRaises(RuntimeError):
            await router.stream_plan(prompt="{}", system="s")
        self.assertEqual(connections, 1)


async def _close_server(server, writers):
    for writer in writers:
        writer.close()
    server.close()
    await asyncio.wait_for(server.wait_closed(), timeout=2.0)


if __name__ == "__main__":
    unittest.main()
