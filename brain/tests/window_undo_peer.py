"""Loopback bridge between the Swift controller and the Brain's in-memory test socket."""
import asyncio
import json
import signal
import sys
import uuid
from pathlib import Path

import websockets

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_partial_undo import ActionJournal, PartialUndoTests, RESTORED


class Moves(PartialUndoTests):
    # Mirror Swift's before and after AX observations for each synthetic move.
    frames = (0, 100, 100, 200)
    generation = 0
    scope = str(uuid.uuid4()).upper()

    def submit(self, kind, **data):
        if kind == "ax.elements":
            x = self.frames[self.generation]
            self.generation += 1
            data.update(scope_id=self.scope, capture_generation=self.generation, window_id=10, display_id=1,
                        display_scale=2.0, window_bounds=[x, 0, 400, 300])
        super().submit(kind, **data)


async def main(outcome):
    case = Moves()
    case.options = dict(case.options, local_only=True, mode="background")
    await case.asyncSetUp()
    case.session.voice_v1 = True
    case.journal = case.session.journal = ActionJournal(Path(":memory:"))
    for side in ("left", "right"):
        cmd = await case.begin(f"move TextEdit {side}")
        await case.finish(cmd, "completed", ok=True, verified=True, partial_change=False,
                          retryable=False, dispatch_certainty="observed_effect",
                          evidence="AX position and size matched")
    older, newer = case.session.undo_stack

    async def bridge(ws):
        await ws.recv()
        await ws.send(case.created.to_json())

        async def forward(expected, *, change_proof=False):
            raw = await ws.recv()
            event = json.loads(raw)
            assert event["session"] == case.sid and event["type"] == expected, event
            data = event["data"]
            if expected == "ax.elements":
                assert data["cmd_id"] == action.data["cmd_id"]
                assert data.get("window_id") == (None if last and outcome == "missingWindow" else 10)
                assert data["window_bounds"] == [0 if last else 100, 0, 400, 300]
            if expected == "action.result":
                assert data["cmd_id"] == action.data["cmd_id"] and data["approved"]
                assert data["verified"] and data["ok"] and data["dispatch_certainty"] == "observed_effect"
                assert data["evidence"] == RESTORED
                if change_proof:
                    data["evidence"] = "AX position and size matched"
                    raw = json.dumps(event)
            case.socket.inbox.put_nowait(raw)

        for entry in (newer, older):
            last = entry == older
            await forward("undo.request")
            await case.read("task.started")
            action = await case.read("action.execute")
            assert action.data["args"]["value"] == entry.cmd_id
            await ws.send(action.to_json())
            if last and outcome == "stop":
                await forward("task.pause")
                await case.read("task.pausing")
                assert (await case.read("task.paused")).data["uncertain"]
                case.assert_unresolved(action.data["cmd_id"])
                status = "uncertain"
            else:
                wrong = outcome == "firstRejected" or (last and outcome == "wrongProof")
                await forward("ax.elements")
                await forward("action.result", change_proof=wrong)
                status = (await case.read("task.updated")).data["task"]["status"]
                await case.read("budget.update")
                rejected = wrong or (last and outcome == "missingWindow")
                assert status == ("unverified" if rejected else "verified"), status
                assert case.session.undo_stack == ([] if last or rejected else [older])
                if rejected:
                    case.assert_unresolved(action.data["cmd_id"])
            expected = ["verified"] * 3
            if outcome == "firstRejected":
                expected[0] = "uncertain"
            elif last:
                expected.insert(0, "verified" if outcome == "complete" else "uncertain")
            assert [row.status.value for row in case.journal.recent()] == expected
            await ws.send(json.dumps(dict(type="status", session=case.sid, data=dict(text=status))))
            if outcome in ("firstRejected", "genericCompletion"):
                break
        await ws.wait_closed()

    async with websockets.serve(bridge, "127.0.0.1", 0) as server:
        print(server.sockets[0].getsockname()[1], case.sid, older.cmd_id, newer.cmd_id, case.scope, flush=True)
        await asyncio.Future()


if __name__ == "__main__":
    signal.alarm(30)
    asyncio.run(main(sys.argv[1]))
