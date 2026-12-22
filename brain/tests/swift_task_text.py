"""Loopback peer for PairedTaskTextTests. All adapter boundaries are synthetic."""
import asyncio
import json
import os
from pathlib import Path
import sys
import uuid
from unittest.mock import AsyncMock, patch

import httpx
import websockets

here = Path(__file__).resolve().parent
sys.path[:0] = [str(here.parent / "src"), str(here)]
from test_task_text import (AXElement, Body, CanopyBrainServer, Envelope, EgressViolation,
                            GEMINI_WRITTEN, GOAL, GeminiAdapter, TOKEN, adapter, event,
                            parse_provider_spec)


def observe(session):
    session.update_elements([AXElement(1, "AXButton", "private.pdf", (1, 2, 3, 4))])
    session.latest_frame_jpeg = b"synthetic"
    session.frame_observation = session.observation_id


async def gemini(raw, allowed, repeat=False):
    data = Envelope.from_json(raw).data
    spec = parse_provider_spec(GEMINI_WRITTEN)
    server = CanopyBrainServer(providers=[spec] * (2 if repeat else 1), owner_token=TOKEN)
    session, _ = server._create(data, AsyncMock())
    assert (session.task_text_recipient == spec) == allowed
    assert not session.screen_authorized
    observe(session)
    # The router pins turns carrying a frame to slot zero before projection.
    # Exercise rejection/fallback on text-only turns, and frame removal on the others.
    if repeat:
        session.latest_frame_jpeg = None
    bodies = []

    def capture(request):
        bodies.append(json.loads(request.content))
        if repeat and len(bodies) == 1:
            return httpx.Response(403)
        reply = dict(content=dict(parts=[dict(text='say "Check"')]), finishReason="STOP")
        return httpx.Response(200, stream=Body(event(dict(candidates=[reply]))))

    session.router.adapters = [GeminiAdapter(s, transport=httpx.MockTransport(capture))
                               for s in session.router.specs]
    with patch.object(GeminiAdapter, "api_key", return_value="fixture"):
        await session.run_task("OTP 123456")
        assert not bodies
        await session.run_task(GOAL)
        assert len(bodies) == (2 if repeat else 1)
        for i, body in enumerate(bodies):
            content, = body["contents"]
            part, = content["parts"]
            assert set(part) == {"text"} and json.loads(part["text"])["goal"] == GOAL
            assert ("private.pdf" in json.dumps(body)) == (allowed and i == 0)
            assert "123456" not in json.dumps(body)
        session.update_elements([AXElement(1, "AXButton", "PIN 4821", (0, 0, 1, 1))])
        await session.run_task(GOAL)
        assert len(bodies) == (2 if repeat else 1)
    session.stop_all()
    assert session.task_text_recipient is None


async def subscription(raw):
    route = "antigravity-acp"
    spec = parse_provider_spec(route + ":model")
    server = CanopyBrainServer(providers=[spec], owner_token=TOKEN, subscription_allow_cloud=True)
    incoming, outgoing = asyncio.Queue(), asyncio.Queue()

    class Wire:
        async def __aiter__(self):
            while (message := await incoming.get()) is not None:
                yield message

        async def send(self, wire):
            outgoing.put_nowait(Envelope.from_json(wire))

    async def read(kind):
        event = await asyncio.wait_for(outgoing.get(), 2)
        assert event.type == kind, event.type
        return event

    connection = asyncio.create_task(server.handle_connection(Wire()))
    try:
        incoming.put_nowait(raw)
        sid = (await read("session.created")).session
        session = server.sessions[sid]
        assert session.task_text_recipient == spec
        observe(session)
        for vendor in ("codex-acp", route):
            sub = adapter(vendor)
            with patch("canopy_brain.subscription.make_adapter", return_value=sub):
                incoming.put_nowait(Envelope("planner.model.switch", dict(
                    request_id=str(uuid.uuid4()), provider=vendor + ":model",
                    subscription_allow_cloud=True), session=sid).to_json())
                for status in ("pending", "applied"):
                    assert (await read("planner.model.switch.result")).data["status"] == status
                assert session.task_text_recipient is None
                observe(session)
                await session.run_task(GOAL)
                await read("planner.model.active")
                request = sub.complete.await_args.kwargs
                assert "private.pdf" not in request["user"] and not request["images"]
                assert json.loads(request["user"])["goal"] == GOAL
    finally:
        incoming.put_nowait(None)
        await asyncio.wait_for(connection, 2)


async def revoke(raw):
    route = "antigravity-acp"
    spec = parse_provider_spec(route + ":model")
    server = CanopyBrainServer(providers=[spec], owner_token=TOKEN, subscription_allow_cloud=True)
    session, _ = server._create(Envelope.from_json(raw).data, AsyncMock())
    assert session.task_text_recipient == spec
    observe(session)
    sub = adapter(route)

    async def stop():
        session.stop_all()
        return sub.discover.return_value

    sub.discover.side_effect = stop
    with patch("canopy_brain.subscription.make_adapter", return_value=sub):
        try:
            await session.run_task(GOAL)
        except EgressViolation:
            pass
        else:
            raise AssertionError("Expected revocation")
    sub.discover.assert_awaited()
    sub.complete.assert_not_awaited()


async def main():
    messages = asyncio.Queue()

    async def receive(ws):
        raw = await ws.recv()
        assert Envelope.from_json(raw).type == "session.create"
        messages.put_nowait(raw)
        await ws.close()

    async with websockets.serve(receive, "127.0.0.1", 0) as server:
        Path("tmp").write_text(str(server.sockets[0].getsockname()[1]))
        os.replace("tmp", "port")
        off, on, changed, fallback, revoked, switch, pending = [await messages.get() for _ in range(7)]
    for wire in (off, changed, fallback, revoked):
        assert "task_text" not in Envelope.from_json(wire).data
        await gemini(wire, False, repeat=wire == fallback)
    await gemini(on, True)
    # Even if the server chain differs from the expected single route, a
    # repeated provider in the second slot must not inherit the primary grant.
    await gemini(on, True, repeat=True)
    await subscription(switch)
    await revoke(pending)
    Path("passed").touch()


if __name__ == "__main__":
    asyncio.run(asyncio.wait_for(main(), 20))
