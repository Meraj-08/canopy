"""One authenticated Swift test connection, synthetic planner and no desktop."""
import asyncio
import os
from pathlib import Path
import signal
import sys
from unittest.mock import AsyncMock, patch

import websockets

from canopy_brain.document_blankness import BlanknessCheck
from canopy_brain.protocol import Envelope
from canopy_brain.providers import ProviderSpec
from canopy_brain.server import CanopyBrainServer


async def run(case):
    server = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=True,
                               providers=[ProviderSpec("ollama", "fixture")])
    create = server._create
    plan = AsyncMock(side_effect=[("test:synthetic", [step], 1) for step in
                                  ("open TextEdit", "new_document", 'type "Canopy test"')])
    consumed, messages, actions, outcomes = [], [], [], []
    proofs = []
    consume = BlanknessCheck.consume
    done = asyncio.Event()

    def offline(*args):
        session, reply = create(*args)
        session.router.stream_plan = plan
        return session, reply

    def count(check, *args):
        result = consume(check, *args)
        consumed.append(result)
        assert not consume(check, *args)
        return result

    async def handle(socket):
        class Trace:
            async def send(self, wire):
                event = Envelope.from_json(wire)
                if event.type == "action.execute":
                    actions.append(event.data["kind"])
                if event.type == "task.updated":
                    outcomes.append(event.data["task"]["status"])
                await socket.send(wire)

            async def __aiter__(self):
                async for wire in socket:
                    event = Envelope.from_json(wire)
                    messages.append(event.type)
                    if "document_blankness" in event.data:
                        proofs.append(event.data["document_blankness"])
                    if case == "expired" and "document_blankness" in event.data:
                        # Simulate a delayed observation without sleeping past the action timeout.
                        server.sessions[event.session].pending_effect.blankness.deadline = 0
                    yield wire

        try:
            await server.handle_connection(Trace())
        finally:
            done.set()

    with patch.object(server, "_create", offline), patch.object(BlanknessCheck, "consume", count):
        async with websockets.serve(handle, "127.0.0.1", 0) as listener:
            print(listener.sockets[0].getsockname()[1], flush=True)
            await asyncio.wait_for(done.wait(), 20)

    print(case, messages, actions, outcomes, consumed, plan.await_count, flush=True)
    cancelled = case in ("moved", "resized")
    pair = ["ax.elements", "action.result"]
    expected = ["session.create", "ax.elements", "input.text.append"] + pair * 2 + ["confirm.reply"]
    if not cancelled:
        expected += pair[::-1] if case == "late" else pair
    if case == "replay":
        expected += pair
    assert messages == expected
    assert len(proofs) == (0 if cancelled else 2 if case == "replay" else 1)
    if case == "replay":
        assert proofs[0] == proofs[1]
    assert plan.await_count == 3
    assert actions == ["open", "new_document"] + ([] if cancelled else ["type"])
    assert consumed == ([True] if case in ("valid", "replay") else [])
    assert outcomes == ["declined" if cancelled else "failed" if case == "late" else "blocked"]


if __name__ == "__main__":
    signal.alarm(30)
    asyncio.run(run(sys.argv[1]))
