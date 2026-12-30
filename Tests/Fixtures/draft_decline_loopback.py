"""Authenticated loopback for DraftDeclineLoopbackTests. No desktop or model."""
import asyncio
import os
import signal
import sys
from unittest.mock import patch

import httpx
import websockets

from canopy_brain.app_notes import AppNotesRouter
from canopy_brain.protocol import Envelope
from canopy_brain.providers import parse_provider_spec
from canopy_brain.server import CanopyBrainServer
from test_live_new_document import DocumentFixture
from test_preliminary_voice import Body, DONE, LocalScript, delta


async def run(case):
    provider = parse_provider_spec("ollama:fixture")
    server = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=True,
                               action_timeout=4, providers=[provider])
    create = server._create
    script = iter(DocumentFixture.script)
    speech = LocalScript("Canopy, open TextEdit", "Canopy, " + DocumentFixture.goal)
    actions = []
    reviews = []
    done = asyncio.Event()

    async def respond(_):
        return httpx.Response(200, stream=Body(delta(next(script)), DONE))

    def offline(*args):
        session, reply = create(*args)
        session.router = AppNotesRouter([provider], budget=session.budget, transport=httpx.MockTransport(respond))
        return session, reply

    async def handle(socket):
        class Trace:
            async def __aiter__(self):
                async for wire in socket:
                    if isinstance(wire, str):
                        data = Envelope.from_json(wire).data
                        if "draft_review" in data:
                            reviews.append(data["draft_review"])
                    yield wire

            async def send(self, wire):
                event = Envelope.from_json(wire)
                data = event.data
                if event.type == "action.execute":
                    actions.append(data["kind"])
                if event.type == "task.updated" and data["task"]["status"] == "declined":
                    if case == "legacy":
                        assert "draft_decline" not in data
                    else:
                        receipt = data["draft_decline"]
                        assert receipt["review_id"] == reviews[0]["review_id"]
                        if case == "absent":
                            del data["draft_decline"]
                        elif case == "malformed":
                            receipt["extra"] = True
                        elif case == "stale":
                            receipt["review_id"] = "12345678-ABCD-4ABC-8ABC-123456789012"
                        elif case == "wrongTask":
                            other = "task_ffffffff" if receipt["task_id"] != "task_ffffffff" else "task_00000000"
                            data["task"]["task_id"] = receipt["task_id"] = other
                        elif case == "ambiguous":
                            data["results"][-1]["dispatch_certainty"] = "possibly_sent"
                        elif case == "intervening":
                            await socket.send(Envelope("status", {}, session=event.session).to_json())
                        elif case == "duplicate":
                            await socket.send(wire)
                        wire = event.to_json()
                await socket.send(wire)

        try:
            await server.handle_connection(Trace())
        finally:
            done.set()

    with patch.object(server, "_create", offline), patch("canopy_brain.server.route.prepare", return_value=speech):
        async with websockets.serve(handle, "127.0.0.1", 0) as listener:
            print(listener.sockets[0].getsockname()[1], flush=True)
            await asyncio.wait_for(done.wait(), 15)

    assert actions == ["open", "new_document", "type"]
    assert len(reviews) == (0 if case == "legacy" else 1)
    if reviews:
        assert reviews[0]["field_ref"] == 7
    if case == "voice":
        assert speech.calls == 2


if __name__ == "__main__":
    signal.alarm(20)
    asyncio.run(run(sys.argv[1]))
