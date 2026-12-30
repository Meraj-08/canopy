"""Offline signed move through the real connection handler and a fixed planner."""
import asyncio
import os
import signal
import sys
from pathlib import Path
from unittest.mock import AsyncMock, patch
from uuid import UUID

import websockets

from canopy_brain.protocol import Envelope, make_owner_proof
from canopy_brain.providers import parse_provider_spec
from canopy_brain.server import CanopyBrainServer


async def run(case):
    server = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=True,
                               action_timeout=4, providers=[parse_provider_spec("ollama:fixture")])
    create = server._create
    done = asyncio.get_running_loop().create_future()
    tasks = []
    actions = []
    terminals = []
    checks = []
    moves = []
    offered = []
    planner = AsyncMock(return_value=("local:fixture", ['visual_act move 80 100 "Custom surface"'], 1.0))

    def offline(*args):
        session, reply = create(*args)
        tasks.append(session.tasks)
        session.router.stream_plan = planner
        return session, reply

    class TransientPeer:
        async def __aiter__(self):
            nonce = "motion-peer"
            proof = make_owner_proof(server.owner_token, nonce)
            yield Envelope("session.create", dict(mode="drive", drive_consent=True,
                                                   owner_nonce=nonce, owner_proof=proof)).to_json()

        async def send(self, wire):
            assert Envelope.from_json(wire).type == "session.created"
            assert len(server.sessions) == 2

    async def handle(socket):
        class Trace:
            async def __aiter__(self):
                async for wire in socket:
                    assert not terminals or isinstance(wire, str)
                    if isinstance(wire, str):
                        request = Envelope.from_json(wire)
                        if terminals:
                            expected = dict(request_id=offered[0], task_id=terminals[0], cmd_id=actions[0])
                            if request.type == "motion.move":
                                assert checks and not moves
                                evidence = request.data["request_id"]
                                assert UUID(evidence).version == 4 and evidence != offered[0]
                                assert request.data == dict(expected, check_id=offered[0], request_id=evidence)
                                moves.append(evidence)
                            else:
                                assert request.type == "motion.check" and request.data == expected
                                checks.append(request.data)
                            if case == "peer" or (moves and case == "movePeer"):
                                await server.handle_connection(TransientPeer())
                                assert set(server.sessions) == {request.session}
                        if request.type == "action.result":
                            assert request.data.keys() == {"cmd_id", "ok", "verified", "message", "evidence",
                                                           "approved", "retryable", "partial_change", "dispatch_certainty"}
                            assert request.data["evidence"] == ""
                            assert request.data["approved"] is True
                            assert request.data["dispatch_certainty"] == "not_sent"
                            assert request.data["retryable"] is False
                            if case == "invalid":
                                request.data["approved"] = 1
                                wire = request.to_json()
                    yield wire

            async def send(self, wire):
                event = Envelope.from_json(wire)
                if event.type == "action.execute":
                    assert event.data["action_proof"]
                    actions.append(event.data["cmd_id"])
                if event.type == "task.updated":
                    task = event.data["task"]
                    assert task["status"] == "failed" and not task.get("resumable")
                    row, = event.data["results"]
                    assert row.get("cmd_id") == (None if case == "invalid" else actions[0])
                    terminals.append(task["task_id"])
                    if case == "invalid":
                        assert "motion_check" not in event.data
                    else:
                        offered.append(event.data["motion_check"])
                        assert UUID(offered[0]).version == 4
                        if case == "legacy":
                            del event.data["motion_check"]
                            wire = event.to_json()
                if event.type == "motion.signed":
                    if case == "movePeer":
                        assert event.data == {}
                    else:
                        assert event.data.keys() == {"command", "until", "proof"}
                    if case == "moveLate":
                        await asyncio.sleep(1.1)
                    if case == "moveDisconnect":
                        await socket.close()
                        return
                    if case == "moveTamper":
                        event.data["command"] = str(UUID(int=1))
                        wire = event.to_json()
                    if case == "moveReplay":
                        await socket.send(Envelope(event.type, {}, session=event.session).to_json())
                if event.type == "motion.checked":
                    assert event.data == dict(request_id=offered[0], matched=case != "peer")
                    if case in ("stop", "scope", "replacement"):
                        Path("pending").touch()
                        async with asyncio.timeout(3):
                            while not Path("release").exists():
                                await asyncio.sleep(.005)
                    if case == "disconnect":
                        await socket.close()
                        return
                    if case == "missing":
                        return
                    if case == "wrong":
                        event.data["request_id"] = str(UUID(int=1))
                    if case == "session":
                        event.session = "other"
                    if case == "number":
                        event.data["matched"] = 1
                    if case == "extra":
                        event.data["approved"] = True
                    if case == "replay":
                        await socket.send(Envelope(event.type, dict(event.data, matched=False),
                                                   session=event.session).to_json())
                    wire = event.to_json()
                await socket.send(wire)

        try:
            await server.handle_connection(Trace())
        except Exception as error:
            done.set_exception(error)
        else:
            done.set_result(None)

    with patch.object(server, "_create", offline):
        async with websockets.serve(handle, "127.0.0.1", 0) as listener:
            print(listener.sockets[0].getsockname()[1], flush=True)
            await asyncio.wait_for(done, 12)
    assert len(checks) == (0 if case in ("invalid", "superseded", "legacy", "target") else 1)
    assert len(moves) == int(case.startswith("moveDelivery") or case in ("ok", "moveBoundary", "moveUnknown", "moveFar", "movePeer", "moveLate",
                                      "moveTamper", "moveReplay", "moveDisconnect", "moveFinal",
                                      "moveVisibilityMissing", "moveVisibilityInvalid",
                                      "moveVisibilityShift", "moveVisibilityResize",
                                      "moveVisibilityStop", "moveVisibilityCancel", "moveVisibilityLate",
                                      "moveHitCover", "movePanelCover", "moveStop", "moveTakeover", "moveWriter", "moveHitStop", "moveHitStall"))
    planner.assert_awaited_once()
    assert len(actions) == len(terminals) == 1
    task = tasks[0][terminals[0]]
    assert not task.resumable and not task.resumed and task.commands_dispatched == 1


if __name__ == "__main__":
    signal.alarm(16)
    asyncio.run(run(sys.argv[1]))
