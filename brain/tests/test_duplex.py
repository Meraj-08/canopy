import asyncio
import json
import unittest
from unittest.mock import AsyncMock

import websockets

from canopy_brain.realtime.duplex import LoopbackSession


@unittest.skipUnless(int(websockets.__version__.split(".")[0]) >= 15, "requires explicit proxy disable")
class DuplexTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.connections = 0
        self.events = []
        self.started = asyncio.Event()

        async def handle(ws):
            self.connections += 1
            async for raw in ws:
                event = json.loads(raw)
                self.events.append(event)
                if event["type"] == "session.update":
                    await ws.send(json.dumps({"type": "session.updated"}))
                if event["type"] == "response.create":
                    self.started.set()
                    if self.block:
                        continue
                    response = dict(event["response"], id=str(len(self.events)))
                    await ws.send(json.dumps(dict(type="response.created", response=response)))
                    if self.cancel:
                        key = "stale" if self.cancel == "stale" else response["id"]
                        await ws.send(json.dumps(dict(type="response.cancelled", response_id=key)))
                        if self.cancel == "silent":
                            continue
                    if self.interrupt:
                        await ws.send(json.dumps(dict(type="input_audio_buffer.speech_started")))
                    for kind, key in [("text", "stale"), ("audio", response["id"]), ("text", response["id"])]:
                        await ws.send(json.dumps(dict(type=f"response.{kind}.delta", response_id=key, delta="ok")))
                    response["status"] = "completed"
                    await ws.send(json.dumps(dict(type="response.done", response=response)))

        self.cancel = None
        self.interrupt = False
        self.block = False
        server = await self.enterAsyncContext(websockets.serve(handle, "127.0.0.1", 0))
        self.port = server.sockets[0].getsockname()[1]

    async def test_reuse_and_filter(self):
        emit = AsyncMock()
        async with LoopbackSession(self.port, "fixture") as session:
            with self.assertRaises(PermissionError):
                await session.turn("look", emit, jpeg=b"fake")
            for text in ("one", "two"):
                await session.turn(text, emit)
        self.assertEqual(self.connections, 1)
        self.assertEqual(emit.await_count, 2)
        self.assertEqual(self.events[0]["session"]["tools"], [])
        self.assertEqual(len(self.events), 5)

    async def test_stop_closes_blocked_turn(self):
        self.block = True
        emit = AsyncMock()
        async with LoopbackSession(self.port, "fixture", allow_pcm=True) as session:
            task = asyncio.create_task(session.turn("one", emit, pcm=bytes(960)))
            await asyncio.wait_for(self.started.wait(), 2)
            await session.stop()
            with self.assertRaises(websockets.exceptions.ConnectionClosed):
                await task
            emit.assert_not_called()

    async def test_redirect_cannot_contact_second_listener(self):
        async def redirect(reader, writer):
            await reader.readuntil(b"\r\n\r\n")
            writer.write(("HTTP/1.1 302 Found\r\nLocation: ws://127.0.0.1:"
                          f"{self.port}/\r\nContent-Length: 0\r\n\r\n").encode())
            await writer.drain()
            writer.close()

        server = await self.enterAsyncContext(await asyncio.start_server(redirect, "127.0.0.1", 0))
        with self.assertRaises(websockets.exceptions.InvalidStatus):
            async with LoopbackSession(server.sockets[0].getsockname()[1], "fixture"):
                self.fail("redirect followed")
        self.assertEqual(self.connections, 0)

    async def test_session_interruption_without_response_id_blocks_late_text(self):
        self.interrupt = True
        emit = AsyncMock()
        async with LoopbackSession(self.port, "fixture") as session:
            with self.assertRaises(InterruptedError):
                await session.turn("one", emit)
            with self.assertRaises(RuntimeError):
                await session.turn("two", emit)
        emit.assert_not_awaited()

    async def test_cancelled_response_closes_even_without_done_and_blocks_late_text(self):
        for self.cancel in ("silent", "late"):
            emit = AsyncMock()
            async with LoopbackSession(self.port, "fixture") as session:
                with self.assertRaises(InterruptedError):
                    await asyncio.wait_for(session.turn("one", emit), 2)
                with self.assertRaises(RuntimeError):
                    await session.turn("two", emit)
            emit.assert_not_awaited()

    async def test_stale_cancellation_does_not_stop_current_response(self):
        self.cancel = "stale"
        emit = AsyncMock()
        async with LoopbackSession(self.port, "fixture") as session:
            await session.turn("one", emit)
        emit.assert_awaited_once_with("ok")

    async def test_two_cli_turns_share_one_socket(self):
        import sys
        proc = await asyncio.create_subprocess_exec(
            sys.executable, "-m", "canopy_brain.realtime.duplex", str(self.port), "fixture", "--frames",
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        out, err = await asyncio.wait_for(proc.communicate(
            b'{"text":"one","jpeg":"YWJj"}\n{"text":"two"}\n'), 5)
        self.assertEqual(proc.returncode, 0, err)
        self.assertEqual(self.connections, 1)
        self.assertEqual([json.loads(line) for line in out.splitlines()],
                         [{"text": "ok", "executable": False}, {"done": True}] * 2)
        self.assertEqual(self.events[1]["item"]["content"][0]["type"], "input_image")
