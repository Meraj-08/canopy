"""Session-scoped forwarding for the pinned Codex plan client."""

import asyncio
import base64
import errno
import hmac
import ipaddress
import logging
import os
import re
import secrets
import signal
import socket
from contextlib import suppress

_HOSTS = frozenset({"auth.openai.com", "chatgpt.com"})
_LOG = logging.getLogger(__name__)
_CONNECT_TIMEOUT = 8
_BIND_ATTEMPTS = 5
_MAX_HELLO = 16384


async def _connect(host: str):
    if host not in _HOSTS:
        raise ValueError
    loop = asyncio.get_running_loop()
    answers = await loop.getaddrinfo(host, 443, type=socket.SOCK_STREAM, proto=socket.IPPROTO_TCP)
    if not answers:
        raise ValueError
    for family, _, _, _, address in answers:
        ip = ipaddress.ip_address(address[0])
        if (family not in (socket.AF_INET, socket.AF_INET6) or address[1] != 443
                or not ip.is_global or ip.is_multicast or ip.is_reserved or ip.is_loopback
                or (ip.version == 6 and (ip.ipv4_mapped or ip.sixtofour or ip.teredo or ip.scope_id))):
            raise ValueError
    # Use the checked address without resolving the hostname again.
    family, _, _, _, address = answers[0]
    return await asyncio.open_connection(address[0], 443, family=family, flags=socket.AI_NUMERICHOST)


async def _checked_hello(reader, host: str) -> bytes:
    """Validate one bounded ClientHello while preserving its original TLS framing."""
    wire = bytearray()
    handshake = bytearray()
    expected = None
    while expected is None or len(handshake) < expected:
        header = await reader.readexactly(5)
        length = int.from_bytes(header[3:], "big")
        if (header[:3] not in (b"\x16\x03\x01", b"\x16\x03\x03")
                or not 0 < length <= (expected or _MAX_HELLO) - len(handshake)):
            raise ValueError
        fragment = await reader.readexactly(length)
        wire.extend(header)
        wire.extend(fragment)
        handshake.extend(fragment)
        if expected is None and len(handshake) >= 4:
            expected = 4 + int.from_bytes(handshake[1:4], "big")
            if handshake[0] != 1 or not len(handshake) <= expected <= _MAX_HELLO:
                raise ValueError

    data = memoryview(handshake)
    size = len(data)
    offset = 4

    def take(n):
        nonlocal offset
        if offset + n > size:
            raise ValueError
        offset += n
        return data[offset - n:offset]

    def number(n):
        return int.from_bytes(take(n), "big")

    if number(2) != 0x0303:
        raise ValueError
    take(32)  # random
    if len(take(number(1))) > 32:
        raise ValueError
    suites = number(2)
    if not suites or suites % 2:
        raise ValueError
    take(suites)
    if take(number(1)) != b"\x00":
        raise ValueError
    length = number(2)
    if length != size - offset:
        raise ValueError
    seen = set()
    while offset < size:
        kind = number(2)
        if kind in seen or kind in (0xFE0D, 0xFFCE):  # encrypted ClientHello or legacy ESNI
            raise ValueError
        seen.add(kind)
        extension = take(number(2))
        if kind == 0:
            name = host.encode("ascii")
            entry = b"\x00" + len(name).to_bytes(2, "big") + name
            if extension != len(entry).to_bytes(2, "big") + entry:
                raise ValueError
    if 0 not in seen:
        raise ValueError
    return bytes(wire)


async def _relay(reader, writer):
    while chunk := await reader.read(65536):
        writer.write(chunk)
        await writer.drain()
    # On Darwin a peer may finish closing before our half-close reaches it.
    # This is already EOF, not a denied CONNECT or a failed TLS check.
    try:
        writer.write_eof()
    except OSError as exc:
        if exc.errno != errno.ENOTCONN:
            raise


def kill_process_group(proc: asyncio.subprocess.Process) -> None:
    if proc.returncode is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
        if pgid == proc.pid:
            os.killpg(pgid, signal.SIGKILL)
            return
    except OSError:
        pass
    with suppress(ProcessLookupError):
        proc.kill()


class PlanProxy:
    def __init__(self):
        self._secret = secrets.token_urlsafe(32)
        self._server = None
        self._ipv6 = None
        self._tasks = set()
        self._launch = None
        self._new_session = False
        self._kill_sent = False
        self._shutdown = None
        self.refused = set()

    @property
    def port(self):
        if not self.active:
            raise RuntimeError("Plan connection closed")
        return self._server.sockets[0].getsockname()[1]

    @property
    def url(self):
        return f"http://canopy:{self._secret}@127.0.0.1:{self.port}"

    async def __aenter__(self):
        if self._server is not None:
            raise RuntimeError("A new session requires a new proxy")
        for attempt in range(_BIND_ATTEMPTS):
            try:
                await self._bind()
                break
            except OSError as error:
                # Another app can already hold the chosen port on one address.
                if error.errno != errno.EADDRINUSE or attempt == _BIND_ATTEMPTS - 1:
                    raise
        return self

    async def _bind(self):
        self._server = await asyncio.start_server(self._accept, "127.0.0.1", 0, limit=8192)
        # The sandbox's localhost rule includes ::1. Reserve it without accepting proxy traffic.
        try:
            self._ipv6 = await asyncio.start_server(
                lambda _, writer: writer.close(), "::1", self._server.sockets[0].getsockname()[1],
                family=socket.AF_INET6, reuse_address=False,
            )
        except BaseException:
            self._server.close()
            await self._server.wait_closed()
            raise

    def _accept(self, reader, writer):
        if not self.active:
            writer.close()
            return
        task = asyncio.create_task(self._serve(reader, writer))
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        task.add_done_callback(lambda _: writer.close())

    @property
    def active(self):
        return bool(self._server and self._server.is_serving()
                    and self._ipv6 and self._ipv6.is_serving() and self._shutdown is None)

    async def __aexit__(self, *_):
        await self.aclose()

    async def spawn(self, *args, **kwargs):
        if not self.active or self._launch is not None:
            raise OSError("Plan connection unavailable")
        # Register before yielding so a simultaneous refusal also covers startup.
        self._new_session = kwargs.get("start_new_session", False)
        self._launch = asyncio.create_task(asyncio.create_subprocess_exec(*args, **kwargs))
        try:
            proc = await asyncio.shield(self._launch)
            if not self.active:
                raise OSError("Plan connection closed during startup")
            return proc
        except BaseException:
            await self.aclose()
            raise

    def abort(self):
        """Cancel both directions now. Keep ports reserved until the child exits."""
        self._stop()

    async def aclose(self):
        self._stop()
        await asyncio.shield(self._shutdown)

    def _stop(self):
        if self._shutdown is not None:
            return
        self._shutdown = asyncio.create_task(self._finish())
        for task in self._tasks:
            if task is not asyncio.current_task():
                task.cancel()
        # Stop synchronously when possible. A launch still in progress belongs to _finish.
        self._stop_child()

    def _stop_child(self) -> asyncio.subprocess.Process | None:
        launch = self._launch
        if launch is None or not launch.done() or launch.cancelled() or launch.exception() is not None:
            return None
        proc = launch.result()
        # A second Popen.kill() can poll and reap the child before asyncio
        # receives its exit status, leaving the child watcher to report 255.
        if not self._kill_sent and proc.returncode is None:
            if self._new_session:
                kill_process_group(proc)
            else:
                with suppress(ProcessLookupError):
                    proc.kill()
            self._kill_sent = True
        return proc

    async def _finish(self):
        if self._launch is not None:
            await asyncio.gather(self._launch, return_exceptions=True)
            proc = self._stop_child()
            if proc is not None:
                await proc.wait()
        # Keep both listeners reserved until the sandboxed child has exited.
        self._server.close()
        self._ipv6.close()
        await asyncio.gather(*self._tasks, return_exceptions=True)
        await self._server.wait_closed()
        await self._ipv6.wait_closed()
        self._secret = ""

    def _refuse(self, host=None, port=443):
        if host and host not in self.refused:
            self.refused.add(host)
            _LOG.warning("%s %d denied", host, port)
        self._stop()

    async def _serve(self, reader, writer):
        established = checked = False
        upstream = None
        relays = []
        try:
            async with asyncio.timeout(_CONNECT_TIMEOUT):
                header = await reader.readuntil(b"\r\n\r\n")
                line, *fields = header[:-4].split(b"\r\n")
                auth = [f.partition(b":")[2].strip() for f in fields
                        if f.partition(b":")[0].lower() == b"proxy-authorization"]
                expected = b"Basic " + base64.b64encode(f"canopy:{self._secret}".encode())
                if len(auth) != 1 or not hmac.compare_digest(auth[0], expected):
                    raise ValueError
                match = re.fullmatch(rb"CONNECT ([A-Za-z0-9.-]{1,253}):([0-9]{1,5}) HTTP/1\.1", line)
                if not match:
                    self._refuse()
                    raise ValueError
                host = match[1].decode("ascii")
                if not re.search("[A-Za-z]", host):
                    self._refuse()
                    raise ValueError
                if host not in _HOSTS or match[2] != b"443":
                    self._refuse(host, int(match[2]))
                    raise ValueError
                established = True
                writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                await writer.drain()
                hello = await _checked_hello(reader, host)
                checked = True
                remote, upstream = await _connect(host)
                upstream.write(hello)
                await upstream.drain()
                _LOG.info("%s 443 allowed", host)
            relays = [asyncio.create_task(_relay(reader, upstream)),
                      asyncio.create_task(_relay(remote, writer))]
            await asyncio.gather(*relays)
        except (OSError, ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError) as error:
            if checked and isinstance(error, OSError):
                # The network failed on an approved host. Close only this
                # tunnel, so Codex can retry or report being offline.
                _LOG.info("%s 443 connection failed", host)
            elif established:
                self._refuse(host)
            else:
                writer.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n")
                with suppress(OSError):
                    await writer.drain()
        finally:
            writer.close()
            if upstream:
                upstream.close()
            for task in relays:
                task.cancel()
            await asyncio.gather(*relays, return_exceptions=True)
