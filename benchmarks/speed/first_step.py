"""SIMULATED timing from submit to the first verified step, and to the end of the task.

The brain, router, HTTP client, safety gate, permits and telemetry are real. The model
is a loopback stub with fixed delays and the Mac is a scripted peer with a fixed delay.
Nothing leaves this computer and no input is sent. The figures compare two revisions
of this code. They say nothing about a real model, network, app or another product.

    python benchmarks/speed/first_step.py --runs 30 --output /tmp/speed.jsonl
"""
import argparse
import asyncio
import json
import os
import sys
from pathlib import Path
from time import perf_counter
from unittest.mock import patch

brain = Path(__file__).resolve().parents[2] / "brain"
sys.path[:0] = [str(brain / "src"), str(brain / "tests")]
import httpx
from canopy_brain.protocol import AXElement, Envelope, make_owner_proof
from canopy_brain.providers import ProviderSpec
from canopy_brain.server import CanopyBrainServer
from canopy_brain.telemetry import TelemetryRecorder, percentile

APP = "com.apple.finder"
LABELS = ("Icons", "List", "Columns")
GOAL = "Look at each view of this window"


class Stub:
    """One HTTP/1.1 model server. A new connection pays the handshake delay once."""

    def __init__(self, handshake_ms, first_token_ms, chunk_ms):
        self.handshake, self.first, self.chunk = handshake_ms / 1e3, first_token_ms / 1e3, chunk_ms / 1e3
        self.connections = self.requests = 0
        # Really elapsed fixed delays of the first reply, by stage, and when its text was complete.
        self.stages = {}
        self.text_done = None
        self.replies = []

    async def __aenter__(self):
        self.server = await asyncio.start_server(self.serve, "127.0.0.1", 0)
        self.port = self.server.sockets[0].getsockname()[1]
        return self

    async def __aexit__(self, *_):
        self.server.close()

    async def delay(self, stage, seconds):
        started = perf_counter()
        await asyncio.sleep(seconds)
        if self.text_done is None:
            self.stages[stage] = self.stages.get(stage, 0) + (perf_counter() - started) * 1e3

    async def serve(self, reader, writer):
        self.connections += 1
        try:
            await self.delay("connection", self.handshake)
            while head := await reader.readuntil(b"\r\n\r\n"):
                size = next(int(line.split(b":")[1]) for line in head.lower().split(b"\r\n")
                            if line.startswith(b"content-length:"))
                await reader.readexactly(size)
                self.requests += 1
                await self.delay("first token", self.first)
                writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                             b"Transfer-Encoding: chunked\r\n\r\n")
                text = self.replies.pop(0)
                events = [dict(choices=[dict(index=0, delta=dict(content=text[i:i + 4]))])
                          for i in range(0, len(text), 4)]
                events += [dict(choices=[dict(index=0, delta={}, finish_reason="stop")]),
                           dict(choices=[], usage=dict(prompt_tokens=600, completion_tokens=8, total_tokens=608))]
                for data in [*map(json.dumps, events), "[DONE]"]:
                    body = f"data: {data}\n\n".encode()
                    writer.write(b"%x\r\n%s\r\n" % (len(body), body))
                    await writer.drain()
                    if data != "[DONE]" and '"finish_reason"' in data:
                        self.text_done = self.text_done or perf_counter()
                    await self.delay("rest of the reply", self.chunk)
                writer.write(b"0\r\n\r\n")
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


class Loopback(httpx.AsyncHTTPTransport):
    """Send the provider's approved URL to the stub. The product never sees this address."""

    def __init__(self, port):
        super().__init__(trust_env=False)
        self.port = port

    async def handle_async_request(self, request):
        request.url = request.url.copy_with(scheme="http", host="127.0.0.1", port=self.port)
        return await super().handle_async_request(request)


class Peer:
    """The authenticated Mac end of the wire."""

    def __init__(self):
        self.incoming, self.outgoing, self.sid = asyncio.Queue(), asyncio.Queue(), None

    async def __aiter__(self):
        while (wire := await self.incoming.get()) is not None:
            yield wire

    async def send(self, wire):
        self.outgoing.put_nowait(Envelope.from_json(wire))

    def post(self, kind, **data):
        self.incoming.put_nowait(Envelope(kind, data, session=self.sid).to_json())

    async def read(self, *kinds):
        while True:
            event = await asyncio.wait_for(self.outgoing.get(), 20)
            if event.type == "error":
                raise RuntimeError(event.data)
            if event.type in kinds:
                return event


def controls(turn):
    return [AXElement(10 * turn + i, "AXTab", label, (0, 0, 40, 20)).safe_summary()
            for i, label in enumerate(LABELS)]


async def run(stub, app_ms, telemetry):
    spec = ProviderSpec("openai", "fixture", "https://api.openai.com/v1", "CANOPY_SPEED_FIXTURE")
    server, peer = CanopyBrainServer(providers=[spec], owner_token="fixture"), Peer()
    handle = asyncio.create_task(server.handle_connection(peer))
    peer.post("session.create", owner_nonce="n", owner_proof=make_owner_proof("fixture", "n"), mode="drive",
              drive_consent=True, capabilities=["task.started", "capture.invalidation", "act.general.v1"])
    peer.sid = (await peer.read("session.created")).session
    session = server.sessions[peer.sid]
    session.telemetry = telemetry
    for adapter in session.router.adapters:
        adapter.transport = Loopback(stub.port)
    sharing = dict(openai=dict(text=True))
    peer.post("ax.elements", active_app=APP, elements=controls(0), scan_status="complete", sharing=sharing,
              window_shared=True, screen_authorized=True)
    # One command per reply, then the goal check that every finished task needs.
    stub.replies = [f"ax_press #{10 * i + i}" for i in range(len(LABELS))] + ['done "Looked at all views"', "complete"]
    # Let the previous reply finish, so its delays are not counted here.
    await asyncio.sleep(0.1)
    stub.stages, stub.text_done = {}, None
    started = perf_counter()
    peer.post("input.text.append", text=GOAL)
    first = None
    for turn in range(1, len(LABELS) + 1):
        event = await peer.read("action.execute", "task.updated")
        if event.type == "task.updated":
            raise RuntimeError(event.data)
        arrived = perf_counter()
        after_text = after_text if turn > 1 else (arrived - stub.text_done) * 1e3 if stub.text_done else 0
        await asyncio.sleep(app_ms / 1e3)
        if turn == 1:
            stub.stages["app"] = (perf_counter() - arrived) * 1e3
        peer.post("ax.elements", active_app=APP, elements=controls(turn), scan_status="complete", sharing=sharing,
                  window_shared=True, screen_authorized=True, cmd_id=event.data["cmd_id"])
        peer.post("action.result", cmd_id=event.data["cmd_id"], ok=True, verified=True, evidence="AX tab selected",
                  dispatch_certainty="observed_effect")
        if turn == 1:
            first = (perf_counter() - started) * 1e3
            stages = {**stub.stages, "waiting after the text was complete": after_text}
            stages["Canopy before that, measured as the remainder"] = first - sum(stages.values())
    outcome = (await peer.read("task.updated")).data
    total = (perf_counter() - started) * 1e3
    peer.incoming.put_nowait(None)
    await handle
    if outcome["task"]["status"] != "completed":
        raise RuntimeError(outcome)
    return first, total, stages


async def main(args):
    os.environ["CANOPY_SPEED_FIXTURE"] = "not-a-key"
    if args.output and args.output.exists():
        args.output.unlink()
    telemetry = TelemetryRecorder(args.output)
    rows = []
    async with Stub(args.handshake_ms, args.first_token_ms, args.chunk_ms) as stub:
        with patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {"openai:fixture": (0.01, 0.01)}):
            for _ in range(args.runs):
                rows.append(await run(stub, args.app_ms, telemetry))
        print(f"SIMULATED. Fixed delays: connection {args.handshake_ms} ms, first token {args.first_token_ms} ms, "
              f"chunk {args.chunk_ms} ms, app {args.app_ms} ms. {args.runs} runs of {len(LABELS)} steps.")
        print(f"Model requests per run {stub.requests / args.runs:g}, connections per run {stub.connections / args.runs:g}")
    for name, values in zip(("Submit to first verified step", "Submit to finished task"), list(zip(*rows))[:2]):
        print(f"{name}: p50 {percentile(values, 50):.1f} ms, p95 {percentile(values, 95):.1f} ms")
    print("First step by stage, p50 / p95 ms:")
    for name in rows[0][2]:
        values = [row[2][name] for row in rows]
        print(f"  {name}: {percentile(values, 50):.1f} / {percentile(values, 95):.1f}")
    # Telemetry marks each boundary on the brain's own clock.
    report = telemetry.replay_report()
    for name, row in [*report["spans"].items(), *report.get("measured_clocks", {}).items()]:
        print(f"  {name}: p50 {row['p50_ms']}, p95 {row['p95_ms']}, n={row['sample_count']}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--runs", type=int, default=30)
    parser.add_argument("--handshake-ms", type=float, default=120)
    parser.add_argument("--first-token-ms", type=float, default=400)
    parser.add_argument("--chunk-ms", type=float, default=10)
    parser.add_argument("--app-ms", type=float, default=20)
    parser.add_argument("--output", type=Path)
    asyncio.run(main(parser.parse_args()))
