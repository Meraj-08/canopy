import asyncio
import unittest
from unittest.mock import AsyncMock

import httpx

from canopy_brain.realtime.local import LocalSession


class LocalTests(unittest.IsolatedAsyncioTestCase):
    async def test_history_switch_and_fallback(self):
        requests = []

        def handle(request):
            requests.append(request)
            if request.url.port == 11434:
                return httpx.Response(503)
            return httpx.Response(200, headers={"content-type": "text/event-stream"},
                                  content=b'data: {"choices":[{"delta":{"content":"hello"}}]}\n\ndata: [DONE]\n\n')

        session = LocalSession(["ollama:a", "vllm:b"], transport=httpx.MockTransport(handle))
        self.addAsyncCleanup(session.stop)
        emit = AsyncMock()
        await session.ask("first turn", emit)
        emit.assert_awaited_once_with(dict(provider="vllm:b", text="hello", executable=False))
        client = session._router.adapters[1]._client
        self.assertIsNotNone(client)
        await session.ask("continue", emit)
        self.assertIs(client, session._router.adapters[1]._client)
        self.assertIn(b"first turn", requests[-1].content)
        with self.assertRaises(ValueError):
            await session.select(["openai:test"])
        await session.select(["lmstudio:c"])
        self.assertTrue(client.is_closed)
        await session.ask("fresh", emit)
        self.assertNotIn(b"first turn", requests[-1].content)
        self.assertEqual(requests[-1].url.port, 1234)

    async def test_stop_revokes_pending_turn(self):
        started = asyncio.Event()

        async def handle(request):
            started.set()
            await asyncio.Event().wait()

        session = LocalSession(["ollama:a"], transport=httpx.MockTransport(handle))
        task = asyncio.create_task(session.ask("question", AsyncMock()))
        await asyncio.wait_for(started.wait(), 2)
        with self.assertRaises(RuntimeError):
            await session.select(["vllm:b"])
        await session.stop()
        self.assertTrue(task.cancelled())
        with self.assertRaises(RuntimeError):
            await session.ask("later", AsyncMock())

    async def test_cli_stop_interrupts_blocked_stream_and_discards_queue(self):
        from canopy_brain.realtime.local import serve
        started, cancelled = asyncio.Event(), asyncio.Event()
        calls = []

        async def handle(request):
            calls.append(request)
            started.set()
            try:
                await asyncio.Event().wait()
            finally:
                cancelled.set()

        session = LocalSession(["ollama:a"], transport=httpx.MockTransport(handle))
        incoming = asyncio.Queue()
        emit = AsyncMock()
        incoming.put_nowait(b'{"ask":"slow"}')
        task = asyncio.create_task(serve(session, incoming.get, emit))
        await asyncio.wait_for(started.wait(), 2)
        incoming.put_nowait(b'{"ask":"later"}')
        incoming.put_nowait(b'{"stop":true}')
        await asyncio.wait_for(task, 2)
        self.assertTrue(cancelled.is_set())
        self.assertEqual(len(calls), 1)
        emit.assert_not_awaited()

    async def test_eof_drains_ordered_requests(self):
        from canopy_brain.realtime.local import serve
        session = AsyncMock()
        read = AsyncMock(side_effect=[b'{"ask":"one"}', b'{"ask":"two"}', b''])
        await serve(session, read, AsyncMock())
        self.assertEqual([call.args[0] for call in session.ask.await_args_list], ["one", "two"])

    async def test_broken_output_aborts_pending_batch_and_stops_session(self):
        from canopy_brain.realtime.local import serve
        for eof in (True, False):
            with self.subTest(eof=eof):
                session = AsyncMock()
                incoming = asyncio.Queue()
                for question in ("one", "two", "three"):
                    incoming.put_nowait(('{"ask":"%s"}' % question).encode())
                if eof:
                    incoming.put_nowait(b"")

                async def emit(record):
                    if record["seq"] > 1:
                        raise BrokenPipeError

                with self.assertRaises(BrokenPipeError):
                    await asyncio.wait_for(serve(session, incoming.get, emit), 2)
                session.stop.assert_awaited_once_with()
                self.assertEqual(session.ask.await_count, 2)

    async def test_interleaved_input_error_identifies_its_own_line(self):
        from canopy_brain.realtime.local import serve
        session = AsyncMock()
        incoming = asyncio.Queue()
        error = asyncio.Event()
        records = []

        async def ask(question, emit):
            await emit({"text": "first"})
            incoming.put_nowait(b"{")
            await error.wait()
            await emit({"text": "last"})
            incoming.put_nowait(b"")

        async def output(record):
            records.append(record)
            if "error" in record:
                error.set()

        session.ask.side_effect = ask
        incoming.put_nowait(b'{"ask":"slow"}')
        await asyncio.wait_for(serve(session, incoming.get, output), 2)
        self.assertEqual([item["seq"] for item in records], [1, 2, 1, 1])
        self.assertIn("error", records[1])
        self.assertTrue(records[-1]["done"])

    async def test_cli_exits_on_broken_stdout_while_stdin_remains_open(self):
        import os
        import sys

        # Close the read end before spawning. A rejected ask exercises the worker
        # reply path without contacting a local model or closing the input pipe.
        reader, writer = os.pipe()
        os.close(reader)
        with os.fdopen(writer, "wb") as output:
            proc = await asyncio.create_subprocess_exec(
                sys.executable, "-m", "canopy_brain.realtime.local", "ollama:fixture",
                stdin=asyncio.subprocess.PIPE, stdout=output, stderr=asyncio.subprocess.PIPE,
            )
        try:
            proc.stdin.write(b'{"ask":""}\n')
            await proc.stdin.drain()
            self.assertNotEqual(await asyncio.wait_for(proc.wait(), 4), 0)
            self.assertIn(b"BrokenPipeError", await proc.stderr.read())
        finally:
            proc.stdin.close()
            if proc.returncode is None:
                proc.kill()
            await proc.wait()

    async def test_cli_pipe_buffers_fragments_and_drains_final_unterminated_line(self):
        import json
        import sys

        proc = await asyncio.create_subprocess_exec(
            sys.executable, "-m", "canopy_brain.realtime.local", "ollama:fixture",
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        try:
            proc.stdin.write(b'{"select":["vllm:fixture"]}\n{"sel')
            await proc.stdin.drain()
            first = await asyncio.wait_for(proc.stdout.readline(), 4)
            self.assertEqual(json.loads(first), {"seq": 1, "done": True})
            rest, err = await asyncio.wait_for(proc.communicate(
                b'ect":["ollama:fixture"]}\n{"ask":""}'), 4)
            self.assertEqual(proc.returncode, 0, err)
            self.assertEqual([json.loads(line) for line in rest.splitlines()],
                             [{"seq": 2, "done": True}, {"seq": 3, "error": "ValueError"}])
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()

    async def test_buffered_stop_revokes_idle_worker_before_dispatch(self):
        import os
        from unittest.mock import patch
        from canopy_brain.realtime.local import main

        reader, writer = os.pipe()
        session = AsyncMock()
        with os.fdopen(reader, "rb") as source, os.fdopen(writer, "wb", buffering=0) as sink, patch(
            "sys.stdin", source
        ), patch("canopy_brain.realtime.local.LocalSession", return_value=session), patch("builtins.print") as output:
            sink.write(b'{"ask":"queued"}\n{"stop":true}\n')
            await asyncio.wait_for(main(), 2)
        session.ask.assert_not_awaited()
        output.assert_not_called()
        session.stop.assert_awaited_once_with()

    async def test_stop_suppresses_late_reply_when_provider_catches_cancellation(self):
        from canopy_brain.realtime.local import serve

        session = AsyncMock()
        incoming = asyncio.Queue()
        incoming.put_nowait(b'{"ask":"active"}')
        emit = AsyncMock()

        async def ask(question, reply):
            incoming.put_nowait(b'{"ask":"queued"}')
            incoming.put_nowait(b'{"stop":true}')
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                await reply({"text": "late"})

        session.ask.side_effect = ask
        await asyncio.wait_for(serve(session, incoming.get, emit), 2)
        session.ask.assert_awaited_once()
        emit.assert_not_awaited()
        session.stop.assert_awaited_once_with()
