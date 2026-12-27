"""Exercise the session proxy with local endpoints only."""

import asyncio
import base64
import errno
import signal
import socket
import ssl
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch
from urllib.parse import urlsplit

from canopy_brain import plan_proxy as proxy
from canopy_brain import subscription_codex as codex


def hello(host):
    outgoing = ssl.MemoryBIO()
    client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT).wrap_bio(
        ssl.MemoryBIO(), outgoing, server_hostname=host,
    )
    try:
        client.do_handshake()
    except ssl.SSLWantReadError:
        return outgoing.read()
    raise AssertionError("Expected a ClientHello")


async def request(server, line, credential=None):
    reader, writer = await asyncio.open_connection("127.0.0.1", server.port)
    if credential is None:
        credential = urlsplit(server.url).password
    auth = base64.b64encode(f"canopy:{credential}".encode())
    writer.write(line + b" HTTP/1.1\r\nProxy-Authorization: Basic " + auth + b"\r\n\r\n")
    await writer.drain()
    response = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
    return reader, writer, response.split()[1]


class PlanProxyTests(unittest.IsolatedAsyncioTestCase):
    async def test_already_closed_peer_at_eof(self):
        reader = asyncio.StreamReader()
        reader.feed_eof()
        writer = Mock()
        writer.write_eof.side_effect = OSError(errno.ENOTCONN, "already closed")
        await proxy._relay(reader, writer)
        writer.write_eof.side_effect = OSError(errno.EIO, "unexpected")
        with self.assertRaises(OSError):
            await proxy._relay(reader, writer)


    async def test_rejects_unsupported_requests_without_forwarding(self):
        self.assertEqual(proxy._HOSTS, {"auth.openai.com", "chatgpt.com"})
        for line in (b"CONNECT api.openai.com:443", b"CONNECT chatgpt.com.:443",
                     b"CONNECT ChatGPT.com:443", b"CONNECT sub.chatgpt.com:443",
                     b"CONNECT other.invalid:443", b"CONNECT chatgpt.com.invalid:443",
                     b"CONNECT 127.0.0.1:443", b"CONNECT [::1]:443", b"CONNECT chatgpt.com:80",
                     b"GET http://chatgpt.com/private", b"CONNECT chatgpt.com:443/path"):
            async with proxy.PlanProxy() as server:
                with self.subTest(line=line), patch.object(proxy, "_connect") as connect, \
                        patch.object(proxy._LOG, "warning") as log:
                    _, writer, code = await request(server, line)
                    writer.close()
                    self.assertEqual(code, b"403")
                    connect.assert_not_called()
                    self.assertFalse(server.active)
                    if line == b"CONNECT other.invalid:443":
                        log.assert_called_once_with("%s %d denied", "other.invalid", 443)
                    for call in log.call_args_list:
                        self.assertRegex(call.args[1], r"^[A-Za-z0-9.-]+$")

    async def test_reserves_both_loopback_addresses(self):
        async with proxy.PlanProxy() as server:
            port = server.port
            for family, address in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
                with socket.socket(family) as other, self.assertRaises(OSError):
                    other.bind((address, port))
            reader, writer = await asyncio.open_connection("::1", port)
            self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
            writer.close()
            await writer.wait_closed()
        with self.assertRaises(OSError):
            await asyncio.open_connection("::1", port)

    async def test_ipv6_bind_failure_releases_ipv4(self):
        first = await asyncio.start_server(lambda _, writer: writer.close(), "127.0.0.1", 0)
        server = proxy.PlanProxy()
        with patch.object(asyncio, "start_server", side_effect=[first, OSError()]), self.assertRaises(OSError):
            async with server:
                self.fail("Started without reserving IPv6")
        self.assertFalse(server.active)
        self.assertFalse(first.is_serving())

    async def test_port_taken_on_ipv6_retries_with_a_new_port(self):
        start = asyncio.start_server
        for clashes in (1, proxy._BIND_ATTEMPTS):
            with self.subTest(clashes=clashes):
                ipv4, addresses, taken, taken_ports = [], [], [], []

                async def occupied(callback, address, port, **kwargs):
                    addresses.append(address)
                    if address == "127.0.0.1":
                        self.assertFalse(any(listener.is_serving() for listener in ipv4))
                    listener = await start(callback, address, port, **kwargs)
                    if address == "127.0.0.1":
                        ipv4.append(listener)
                        if len(taken_ports) < clashes:
                            chosen = listener.sockets[0].getsockname()[1]
                            # Another app holds the chosen port on ::1.
                            other = socket.socket(socket.AF_INET6)
                            try:
                                other.bind(("::1", chosen))
                                other.listen()
                            except OSError as error:
                                other.close()
                                if error.errno != errno.EADDRINUSE:
                                    listener.close()
                                    await listener.wait_closed()
                                    raise
                                # Another process already holds this port on ::1; let _bind() hit it.
                                taken_ports.append(chosen)
                            else:
                                taken.append(other)
                                taken_ports.append(chosen)
                    return listener

                server = proxy.PlanProxy()
                try:
                    with patch.object(asyncio, "start_server", occupied):
                        if clashes < proxy._BIND_ATTEMPTS:
                            async with server:
                                self.assertTrue(server.active)
                                self.assertNotIn(server.port, taken_ports)
                                self.assertEqual(server._ipv6.sockets[0].getsockname()[:2], ("::1", server.port))
                                self.assertEqual(server._server.sockets[0].getsockname(), ("127.0.0.1", server.port))
                        else:
                            with self.assertRaises(OSError) as failure:
                                async with server:
                                    self.fail("Started on one address")
                            self.assertEqual(failure.exception.errno, errno.EADDRINUSE)
                    self.assertFalse(server.active)
                    self.assertFalse(any(listener.is_serving() for listener in ipv4))
                    self.assertEqual(addresses, ["127.0.0.1", "::1"] * min(clashes + 1, proxy._BIND_ATTEMPTS))
                finally:
                    for other in taken:
                        other.close()
                    for listener in ipv4:
                        if listener.is_serving():
                            listener.close()
                            await listener.wait_closed()

    async def test_ports_held_until_process_exit(self):
        for refusal in (False, True):
            with self.subTest(refusal=refusal):
                killed, exited = asyncio.Event(), asyncio.Event()
                child = Mock(returncode=None, kill=killed.set, wait=exited.wait)
                async with proxy.PlanProxy() as server:
                    port = server.port
                    with patch.object(asyncio, "create_subprocess_exec", return_value=child):
                        await server.spawn("fixture")
                    try:
                        if refusal:
                            with self.assertLogs(proxy._LOG):
                                _, writer, code = await request(server, b"CONNECT api.openai.com:443")
                                writer.close()
                                self.assertEqual(code, b"403")
                        else:
                            closing = asyncio.create_task(server.aclose())
                        await asyncio.wait_for(killed.wait(), 2)
                        self.assertFalse(server.active)
                        for family, address in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
                            with socket.socket(family) as other, self.assertRaises(OSError):
                                other.bind((address, port))
                    finally:
                        exited.set()
                    if not refusal:
                        await closing

    async def test_cancel_during_launch_waits_for_child(self):
        started, resume = asyncio.Event(), asyncio.Event()
        child = Mock(returncode=None, wait=AsyncMock(return_value=-9))

        async def launch(*args):
            started.set()
            await resume.wait()
            return child

        async with proxy.PlanProxy() as server:
            with patch.object(asyncio, "create_subprocess_exec", launch):
                task = asyncio.create_task(server.spawn("fixture"))
                await asyncio.wait_for(started.wait(), 2)
                task.cancel()
                await asyncio.sleep(0)
                resume.set()
                with self.assertRaises(asyncio.CancelledError):
                    await task
            child.kill.assert_called_once()
            child.wait.assert_awaited_once()
            self.assertFalse(server.active)

    async def test_stop_signals_once_while_child_exit_is_pending(self):
        for new_session in (False, True):
            with self.subTest(new_session=new_session):
                waiting, exited = asyncio.Event(), asyncio.Event()
                child = Mock(pid=12345, returncode=None, stdin=None, stderr=None)

                async def wait():
                    waiting.set()
                    await exited.wait()
                    child.returncode = -signal.SIGKILL
                    return child.returncode

                child.wait = wait
                group = child.pid if new_session else child.pid - 1
                with patch("os.getpgid", return_value=group), patch("os.killpg") as killpg:
                    async with proxy.PlanProxy() as server:
                        with patch.object(asyncio, "create_subprocess_exec", return_value=child):
                            await server.spawn("fixture", start_new_session=new_session)
                        transport = codex.SubprocessCodexTransport(child, server)
                        transport.kill()
                        # Stop must signal immediately, before the shutdown task runs.
                        sent, unused = (killpg, child.kill) if new_session else (child.kill, killpg)
                        try:
                            self.assertEqual(sent.call_count, 1)
                            closing = asyncio.create_task(server.aclose())
                            await asyncio.wait_for(waiting.wait(), 2)
                            closing.cancel()
                            with self.assertRaises(asyncio.CancelledError):
                                await closing
                            transport.kill()
                            self.assertIsNone(child.returncode)
                            self.assertTrue(server._server.is_serving())
                            self.assertTrue(server._ipv6.is_serving())
                        finally:
                            exited.set()
                        await transport.aclose()
                        self.assertEqual(child.returncode, -signal.SIGKILL)
                        unused.assert_not_called()
                        if new_session:
                            killpg.assert_called_once_with(child.pid, signal.SIGKILL)
                        else:
                            child.kill.assert_called_once_with()

    async def test_stop_at_graceful_close_timeout_does_not_signal_again(self):
        async with proxy.PlanProxy() as server:
            child = Mock(returncode=None, stdin=None, stderr=None)
            with patch.object(asyncio, "create_subprocess_exec", return_value=child):
                await server.spawn("fixture")
            transport = codex.SubprocessCodexTransport(child, server)

            async def wait():
                if server.active:
                    transport.kill()
                    raise asyncio.TimeoutError
                child.returncode = -signal.SIGKILL
                return child.returncode

            child.wait = wait
            await transport.aclose()
            child.terminate.assert_not_called()
            child.kill.assert_called_once_with()
            self.assertEqual(child.returncode, -signal.SIGKILL)

    async def test_close_preserves_child_exit_status(self):
        async with proxy.PlanProxy() as server:
            child = await server.spawn(sys.executable, "-c", "raise SystemExit(7)")
            self.assertEqual(await asyncio.wait_for(child.wait(), 5), 7)
            with patch.object(child, "kill") as kill:
                await server.aclose()
                kill.assert_not_called()
            self.assertEqual(child.returncode, 7)

    async def test_refusal_reaps_idle_child_without_another_request(self):
        async with proxy.PlanProxy() as server:
            child = await server.spawn("/bin/sleep", "10")
            with self.assertLogs(proxy._LOG):
                _, writer, _ = await request(server, b"CONNECT api.openai.com:443")
                writer.close()
            self.assertLess(await asyncio.wait_for(child.wait(), 2), 0)

    async def test_only_an_ordinary_close_lets_codex_save(self):
        child = """
import pathlib, signal, sys, time
saved, mode = pathlib.Path(sys.argv[1]), sys.argv[2]
def term(*_):
    if mode == "term": saved.write_text("saved" + data); sys.exit()
signal.signal(signal.SIGTERM, term)
print("ready", flush=True)
data = sys.stdin.read()
if mode == "eof": time.sleep(0.1); saved.write_text("saved" + data); sys.exit()
while True: time.sleep(1)
"""
        for mode, ending, survives in (
            ("eof", "close", True), ("term", "close", True), ("stuck", "close", False), ("eof", "cancel", False),
            ("eof", "kill", False), ("eof", "refuse", False), ("eof", "turn", False), ("term", "turn", False),
        ):
            with self.subTest(mode=mode, ending=ending), tempfile.TemporaryDirectory() as folder:
                saved = Path(folder) / "auth.json"
                async with proxy.PlanProxy() as server:
                    process = await server.spawn(sys.executable, "-c", child, str(saved), mode, stdin=asyncio.subprocess.PIPE,
                                                 stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                                                 start_new_session=True)
                    transport = codex.SubprocessCodexTransport(process, server)
                    self.assertEqual(await asyncio.wait_for(transport.recv_line(), 5), "ready")
                    client = codex.CodexAppServerClient(transport)
                    started = asyncio.get_running_loop().time()
                    if ending == "kill":
                        transport.kill()
                    elif ending == "refuse":
                        with self.assertLogs(proxy._LOG):
                            server._refuse("other.invalid")
                    elif ending == "turn":
                        client.turn_requested = True
                    closing = asyncio.create_task(client.aclose())
                    if ending == "cancel":
                        await asyncio.sleep(0.03)
                        self.assertTrue(server.active)
                        closing.cancel()
                    elif survives:
                        # No prompt can start while Codex finishes.
                        for _ in range(3):
                            await asyncio.sleep(0.02)
                            self.assertTrue(server.active)
                            with self.assertRaises(codex.SubscriptionError):
                                await client.request("turn/start", {}, timeout_s=0.5)
                            with self.assertRaises(codex.SubscriptionError):
                                await transport.send_line("{}")
                    await asyncio.wait({closing})
                    self.assertEqual(closing.cancelled(), ending == "cancel")
                    self.assertLess(asyncio.get_running_loop().time() - started, 1.8)
                    self.assertIsNotNone(process.returncode)
                    self.assertFalse(server.active)
                    self.assertEqual(saved.exists(), survives)
                    if survives:
                        self.assertEqual(saved.read_text(), "saved")  # Nothing else reached Codex.

    async def test_session_auth_and_shutdown(self):
        async with proxy.PlanProxy() as first:
            old = urlsplit(first.url).password
        with self.assertRaises(RuntimeError):
            async with first:
                self.fail("Reopened an expired session")
        async with proxy.PlanProxy() as server:
            port = server.port
            with patch.object(proxy, "_connect") as connect:
                _, writer, code = await request(server, b"CONNECT chatgpt.com:443", old)
                writer.close()
                self.assertEqual(code, b"403")
                connect.assert_not_called()
                self.assertTrue(server.active)
        with self.assertRaises(OSError):
            await asyncio.open_connection("127.0.0.1", port)
        with patch("asyncio.create_subprocess_exec") as spawn, self.assertRaises(codex.SubscriptionError):
            await codex.SubprocessCodexTransport.spawn("codex", {}, "/tmp", proxy=server)
        spawn.assert_not_called()

    async def test_invalid_hello_ends_session_before_upstream(self):
        valid = hello("chatgpt.com")
        # Keep the matching outer name and add an encrypted ClientHello extension.
        encrypted = bytearray(valid)
        pos = 43 + valid[43] + 1
        pos += 2 + int.from_bytes(valid[pos:pos + 2], "big")
        pos += 1 + valid[pos]
        extra = b"\xfe\x0d\x00\x01\x00"
        for start, width in ((3, 2), (6, 3), (pos, 2)):
            length = int.from_bytes(valid[start:start + width], "big") + len(extra)
            encrypted[start:start + width] = length.to_bytes(width, "big")
        encrypted.extend(extra)
        # Add a second host_name entry to the same SNI list.
        multiple = bytearray(valid)
        name = valid.index(b"chatgpt.com")
        entry = valid[name - 3:name + 11]
        for start, width in ((3, 2), (6, 3), (pos, 2), (name - 7, 2), (name - 5, 2)):
            length = int.from_bytes(valid[start:start + width], "big") + len(entry)
            multiple[start:start + width] = length.to_bytes(width, "big")
        multiple[name + 11:name + 11] = entry
        ip = valid.replace(b"chatgpt.com", b"192.0.2.123")
        for label, payload in (("multiple", multiple), ("ip", ip),
                               ("oversized handshake", b"\x16\x03\x01\x00\x04\x01\x00\x40\x01"),
                               ("mismatch", hello("auth.openai.com")), ("missing", hello(None)),
                               ("encrypted", encrypted), ("truncated", valid[:-1]),
                               ("plaintext", b"not TLS"), ("oversized", b"\x16\x03\x03\xff\xff")):
            with self.subTest(label=label), patch.object(proxy, "_connect") as dial, self.assertLogs(proxy._LOG):
                async with proxy.PlanProxy() as server:
                    reader, writer, code = await request(server, b"CONNECT chatgpt.com:443")
                    self.assertEqual(code, b"200")
                    writer.write(payload)
                    writer.write_eof()
                    self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                    writer.close()
                    self.assertFalse(server.active)
                    dial.assert_not_called()

    async def test_hello_timeout_ends_session_before_dial(self):
        with patch.object(proxy, "_CONNECT_TIMEOUT", 0.25), patch.object(proxy, "_connect") as dial, \
                self.assertLogs(proxy._LOG):
            async with proxy.PlanProxy() as server:
                reader, writer, code = await request(server, b"CONNECT chatgpt.com:443")
                self.assertEqual(code, b"200")
                writer.write(hello("chatgpt.com")[:-1])
                self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                writer.close()
                self.assertFalse(server.active)
                dial.assert_not_called()

    async def test_fragmented_hello_preserves_records_and_active_tunnel_shutdown(self):
        original = hello("chatgpt.com")
        split = original.index(b"chatgpt.com") + 3
        handshake = b"".join(original[:3] + len(part).to_bytes(2, "big") + part
                             for part in (original[5:7], original[7:split], original[split:]))


        async def echo(reader, writer):
            try:
                writer.write(await reader.readexactly(len(handshake)))
                await writer.drain()
                await reader.read()
            finally:
                writer.close()

        async def local(host):
            return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])

        async with await asyncio.start_server(echo, "127.0.0.1", 0) as listener:
            with patch.object(proxy, "_connect", local), self.assertLogs(proxy._LOG, level="INFO") as records:
                async with proxy.PlanProxy() as server:
                    reader, writer, code = await request(server, b"CONNECT chatgpt.com:443")
                    self.assertEqual(code, b"200")
                    for part in (handshake[:2], handshake[2:-1], handshake[-1:]):
                        writer.write(part)
                        await writer.drain()
                        await asyncio.sleep(0)
                    self.assertEqual(await asyncio.wait_for(reader.readexactly(len(handshake)), 3), handshake)
                self.assertEqual([r.getMessage() for r in records.records], ["chatgpt.com 443 allowed"])
                self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                writer.close()

    async def test_half_close_preserves_reply(self):
        async def reply_after_eof(reader, writer):
            try:
                data = await reader.read()
                await asyncio.sleep(0.02)
                writer.write(b"reply " + data)
                await writer.drain()
            finally:
                writer.close()

        async def local(host):
            return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])

        async with await asyncio.start_server(reply_after_eof, "127.0.0.1", 0) as listener:
            with patch.object(proxy, "_connect", local):
                async with proxy.PlanProxy() as server:
                    reader, writer, code = await request(server, b"CONNECT auth.openai.com:443")
                    self.assertEqual(code, b"200")
                    handshake = hello("auth.openai.com")
                    writer.write(handshake + b"pending")
                    writer.write_eof()
                    self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"reply " + handshake + b"pending")
                    writer.close()

    async def test_refused_api_host_ends_active_tunnel(self):
        connected = asyncio.Event()

        async def wait_closed(reader, writer):
            try:
                await reader.readexactly(1)
                connected.set()
                await reader.read()
            finally:
                writer.close()

        async def local(host):
            self.assertEqual(host, "chatgpt.com")
            return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])

        async with await asyncio.start_server(wait_closed, "127.0.0.1", 0) as listener:
            with patch.object(proxy, "_connect", local), self.assertLogs(proxy._LOG) as logs:
                async with proxy.PlanProxy() as server:
                    reader, writer, code = await request(server, b"CONNECT chatgpt.com:443")
                    self.assertEqual(code, b"200")
                    writer.write(hello("chatgpt.com"))
                    await asyncio.wait_for(connected.wait(), 3)
                    _, denied, code = await request(server, b"CONNECT api.openai.com:443")
                    self.assertEqual(code, b"403")
                    self.assertFalse(server.active)
                    self.assertEqual(server.refused, {"api.openai.com"})
                    self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                    denied.close()
                    writer.close()
            self.assertEqual([r.getMessage() for r in logs.records],
                             ["chatgpt.com 443 allowed", "api.openai.com 443 denied"])

    async def test_failed_dial_closes_only_that_tunnel(self):
        async def stalled(host):
            await asyncio.sleep(30)

        async def echo(reader, writer):
            writer.write(await reader.read(65536))
            writer.close()

        async def local(host):
            return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])

        payload = hello("chatgpt.com")
        async with await asyncio.start_server(echo, "127.0.0.1", 0) as listener:
            for label, dial in (("dns", AsyncMock(side_effect=socket.gaierror(8, "no name"))),
                                ("refused", AsyncMock(side_effect=ConnectionRefusedError())),
                                ("timeout", stalled)):
                with self.subTest(label=label), patch.object(proxy, "_CONNECT_TIMEOUT", 0.5):
                    async with proxy.PlanProxy() as server:
                        child = await server.spawn("/bin/sleep", "10")
                        with patch.object(proxy, "_connect", dial):
                            reader, writer, code = await request(server, b"CONNECT chatgpt.com:443")
                            self.assertEqual(code, b"200")
                            writer.write(payload)
                            self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                            writer.close()
                        self.assertEqual(server.refused, set())
                        self.assertTrue(server.active)
                        self.assertIsNone(child.returncode)
                        with patch.object(proxy, "_connect", local):
                            reader, writer, _ = await request(server, b"CONNECT chatgpt.com:443")
                            writer.write(payload)
                            self.assertEqual(await asyncio.wait_for(reader.read(), 3), payload)
                            writer.close()

    async def test_disallowed_dns_address_ends_session(self):
        with patch.object(proxy, "_connect", AsyncMock(side_effect=ValueError)), self.assertLogs(proxy._LOG):
            async with proxy.PlanProxy() as server:
                reader, writer, _ = await request(server, b"CONNECT chatgpt.com:443")
                writer.write(hello("chatgpt.com"))
                self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                writer.close()
                self.assertEqual(server.refused, {"chatgpt.com"})
                self.assertFalse(server.active)
                adapter = codex.make_adapter()
                adapter._proxy = server
                with self.assertRaises(codex.SubscriptionError) as failure:
                    await adapter.aclose()
                self.assertEqual(failure.exception.code, "host_refused")

    async def test_reset_during_relay_closes_only_that_tunnel(self):
        def reset(writer):
            writer.get_extra_info("socket").setsockopt(
                socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            writer.transport.abort()

        async def local(host):
            return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])

        for side in ("upstream", "client"):
            accepted = asyncio.Queue()
            closed = asyncio.Event()

            async def answer(reader, writer):
                try:
                    await reader.read(65536)
                    writer.write(b"answer")
                    await writer.drain()
                    accepted.put_nowait(writer)
                    await reader.read()
                except OSError:
                    pass
                finally:
                    writer.close()
                    closed.set()

            with self.subTest(side=side):
                async with await asyncio.start_server(answer, "127.0.0.1", 0) as listener:
                    with patch.object(proxy, "_connect", local):
                        async with proxy.PlanProxy() as server:
                            child = await server.spawn("/bin/sleep", "10")
                            tunnels = []
                            for _ in range(2):
                                reader, writer, _ = await request(server, b"CONNECT chatgpt.com:443")
                                writer.write(hello("chatgpt.com"))
                                self.assertEqual(await asyncio.wait_for(reader.readexactly(6), 3), b"answer")
                                tunnels.append((reader, writer, await accepted.get()))
                            (reader, writer, remote), (other, other_writer, other_remote) = tunnels
                            reset(remote if side == "upstream" else writer)
                            if side == "upstream":
                                self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
                            await asyncio.wait_for(closed.wait(), 3)
                            self.assertEqual(server.refused, set())
                            self.assertTrue(server.active)
                            self.assertIsNone(child.returncode)
                            other_remote.write(b"more")
                            self.assertEqual(await asyncio.wait_for(other.readexactly(4), 3), b"more")
                            writer.close()
                            other_writer.close()

                            async def complete():
                                async with codex.make_adapter() as adapter:
                                    adapter._proxy = server
                                    return "answer"

                            # Closing the adapter must not discard an answer it already has.
                            self.assertEqual(await complete(), "answer")

    async def test_bind_failure_prevents_launch(self):
        server = proxy.PlanProxy()
        with patch.object(asyncio, "start_server", side_effect=OSError), self.assertRaises(OSError):
            async with server:
                self.fail("Proxy unexpectedly started")
        with patch.object(asyncio, "create_subprocess_exec") as launch, self.assertRaises(codex.SubscriptionError):
            await codex.SubprocessCodexTransport.spawn("codex", {}, "/tmp", proxy=server)
        launch.assert_not_called()

    async def test_dns_rejects_entire_mixed_answer_and_uses_checked_address(self):
        loop = asyncio.get_running_loop()
        public = (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("1.1.1.1", 443))
        with patch.object(loop, "getaddrinfo", new_callable=AsyncMock) as lookup, \
                patch.object(asyncio, "open_connection") as connect:
            for ip in ("127.0.0.1", "10.1.1.1", "169.254.1.1", "::1", "fc00::1", "::ffff:127.0.0.1"):
                family = socket.AF_INET6 if ":" in ip else socket.AF_INET
                lookup.return_value = [public, (family, socket.SOCK_STREAM, 6, "", (ip, 443))]
                with self.subTest(ip=ip), self.assertRaises(ValueError):
                    await proxy._connect("auth.openai.com")
            connect.assert_not_called()
            lookup.return_value = [public]
            await proxy._connect("auth.openai.com")
            connect.assert_awaited_once_with("1.1.1.1", 443, family=socket.AF_INET, flags=socket.AI_NUMERICHOST)
