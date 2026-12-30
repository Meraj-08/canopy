"""Authenticated loopback for DraftDeclineLoopbackTests. No desktop or model."""
import asyncio
import os
import signal
import sys
from pathlib import Path
from unittest.mock import patch
from uuid import UUID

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
    receipts = []
    checks = []
    settled = []
    budget = []
    checked = case.startswith("check-")
    done = asyncio.get_running_loop().create_future()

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
                        request = Envelope.from_json(wire)
                        data = request.data
                        if checked and receipts:
                            if case in ("check-outbound", "check-card-outbound", "check-insert-outbound") and request.type == "ax.invalidated":
                                yield wire
                                continue
                            assert request.type == "draft.correction.check"
                            assert settled == [request.session] and not checks
                            assert data.keys() == {"request_id", "draft_decline"}
                            key = UUID(data["request_id"])
                            assert key.version == 4 and key != UUID(receipts[0]["review_id"])
                            assert data["draft_decline"] == receipts[0]
                            checks.append(data["request_id"])
                            if case.startswith("check-insert-"):
                                Path("checked-id").write_text(str(key))
                        if "draft_review" in data:
                            reviews.append(data["draft_review"])
                    yield wire

            async def send(self, wire):
                event = Envelope.from_json(wire)
                data = event.data
                if checked and receipts and not settled:
                    assert event.type == "budget.update" and event.session == receipts[0]["session_id"]
                    settled.append(event.session)
                if event.type == "draft.correction.checked":
                    assert data == {"request_id": checks[0], "matched": True}
                    if case == "check-missing":
                        return
                    if case == "check-disconnect":
                        await socket.close()
                        return
                    if case == "check-intervening":
                        await socket.send(Envelope("status", {"text": "ordinary"}, session=event.session).to_json())
                    if case == "check-budget":
                        await socket.send(budget[0])
                    if case == "check-session":
                        event.session = "different"
                    if case == "check-request":
                        data["request_id"] = str(UUID(int=1))
                    if case == "check-false":
                        data["matched"] = False
                    if case == "check-number":
                        data["matched"] = 1
                    if case == "check-extra":
                        data["extra"] = True
                    if case in ("check-mic", "check-transcript", "check-takeover",
                                "check-stop", "check-scope", "check-supersede", "check-outbound", "check-blur",
                                "check-replacement", "check-session-change", "check-observation", "check-edit", "check-panel"):
                        Path("received").touch()
                        async with asyncio.timeout(3):
                            while not Path("release").exists():
                                await asyncio.sleep(.01)
                    if case == "check-late":
                        await asyncio.sleep(1.2)
                    if case == "check-replay":
                        await socket.send(Envelope(event.type, dict(data, matched=False), session=event.session).to_json())
                    wire = event.to_json()
                if event.type == "budget.update":
                    budget[:] = [wire]
                    if case == "check-preempted" and receipts:
                        await socket.send(wire)
                if event.type == "action.execute":
                    actions.append(data["kind"])
                if event.type == "task.updated" and data["task"]["status"] == "declined":
                    if case == "legacy":
                        assert "draft_decline" not in data
                    else:
                        receipt = data["draft_decline"]
                        receipts.append(receipt.copy())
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
                if case == "check-card-status" and event.type == "draft.correction.checked":
                    async with asyncio.timeout(3):
                        while not Path("card-open").exists():
                            await asyncio.sleep(.01)
                    await socket.send(Envelope("status", {"text": "New status"}, session=event.session).to_json())

        try:
            await server.handle_connection(Trace())
        except Exception as error:
            done.set_exception(error)
        else:
            done.set_result(None)

    with patch.object(server, "_create", offline), patch("canopy_brain.server.route.prepare", return_value=speech):
        async with websockets.serve(handle, "127.0.0.1", 0) as listener:
            print(listener.sockets[0].getsockname()[1], flush=True)
            await asyncio.wait_for(done, 15)

    if checked:
        assert len(settled) == 1
        local_only = ("check-same", "check-reload-read", "check-field", "check-window", "check-revoked", "check-preempted")
        assert len(checks) == (0 if case in local_only else 1)
    assert actions == ["open", "new_document", "type"]
    assert len(reviews) == (0 if case == "legacy" else 1)
    if reviews:
        assert reviews[0]["field_ref"] == 7
    if case == "voice":
        assert speech.calls == 2


if __name__ == "__main__":
    signal.alarm(20)
    asyncio.run(run(sys.argv[1]))
