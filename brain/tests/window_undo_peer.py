"""Loopback bridge between the Swift controller and the Brain's in-memory test socket."""
import asyncio
import json
import signal
import sys
import uuid
from pathlib import Path
from unittest.mock import patch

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
    typed = outcome.removeprefix("typed-") if outcome.startswith("typed-") else None
    drive = typed in ("drive", "denyDrive", "delayed", "consentLost")
    case.options = dict(case.options, local_only=True, mode="drive" if drive else "background")
    await case.asyncSetUp()
    case.session.voice_v1 = True
    case.journal = case.session.journal = ActionJournal(Path(":memory:"))
    for side in ("left", "right"):
        cmd = await case.begin(f"move TextEdit {side}")
        await case.finish(cmd, "completed", ok=True, verified=True, partial_change=False,
                          retryable=False, dispatch_certainty="observed_effect",
                          evidence="AX position and size matched")
    older, newer = case.session.undo_stack
    if outcome == "timeout":
        # Force a lost receipt without waiting the full native review budget.
        case.enterContext(patch.object(type(case.session.desktop), "gesture_timeout", 0.5))
    if typed:
        case.session.desktop.timeout = 12

    async def bridge(ws):
        await ws.recv()
        await ws.send(case.created.to_json())

        if typed:
            request = await ws.recv()
            assert json.loads(request)["data"]["text"] == "undo"
            case.socket.inbox.put_nowait(request)
            await case.read("task.started")
            action = await case.read("action.execute")
            await ws.send(action.to_json())
            if typed in ("stopped", "disconnected", "consentLost"):
                await ws.wait_closed()
                return
            approved = typed in ("background", "drive", "delayed")
            while True:
                raw = await ws.recv()
                event = json.loads(raw)
                assert event["type"] in ("ax.elements", "action.result"), event
                assert event["data"]["cmd_id"] == action.data["cmd_id"]
                case.socket.inbox.put_nowait(raw)
                if event["type"] == "action.result":
                    break
            terminal = await case.read("task.updated")
            await case.read("budget.update")
            assert case.session.undo_stack == ([older] if event["data"]["ok"] else [older, newer])
            if event["data"]["ok"]:
                assert approved and event["data"]["approved"] and event["data"]["evidence"] == RESTORED
            else:
                assert event["data"]["dispatch_certainty"] == "not_sent"
            assert case.journal.unresolved_count() == 0
            await ws.send(terminal.to_json())
            await ws.wait_closed()
            return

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
                if outcome in ("timeout", "disconnect"):
                    return raw
                if outcome == "uncertain":
                    data.update(ok=False, verified=False, dispatch_certainty="possibly_sent")
                    raw = json.dumps(event)
            case.socket.inbox.put_nowait(raw)

        for entry in (newer, older):
            last = entry == older
            await forward("undo.request")
            await case.read("task.started")
            action = await case.read("action.execute")
            assert action.data["args"]["value"] == entry.cmd_id
            await ws.send(action.to_json())
            cmd = action.data["cmd_id"]
            if outcome == "stopFirst" or (last and outcome == "stop"):
                await forward("task.pause")
                await case.read("task.pausing")
                assert (await case.read("task.paused")).data["uncertain"]
                case.assert_unresolved(cmd)
                await ws.send(json.dumps(dict(type="status", session=case.sid, data=dict(text="uncertain"))))
                break

            wrong = outcome == "firstRejected" or (last and outcome == "wrongProof")
            await forward("ax.elements")
            withheld = await forward("action.result", change_proof=wrong)
            if outcome == "disconnect":
                await case.disconnect()
                assert case.journal.unresolved_count() == 1 and not case.server.sessions
                await ws.send(json.dumps(dict(type="status", session=case.sid, data=dict(text="detached"))))
                await ws.close()
                return

            terminal = await case.read("task.updated")
            task = terminal.data["task"]
            assert task["undo_cmd_id"] == cmd
            await case.read("budget.update")
            rejected = wrong or (last and outcome == "missingWindow") or outcome in ("timeout", "uncertain")
            expected = {"timeout": "timeout", "uncertain": "failed"}.get(outcome, "unverified" if rejected else "verified")
            assert task["status"] == expected, task
            assert case.session.undo_stack == ([] if last or rejected else [older])
            rows = ["verified"] * (4 if last else 3)
            if rejected:
                rows[0] = "uncertain"
                case.assert_unresolved(cmd)
                if outcome == "timeout":
                    case.socket.inbox.put_nowait(withheld)
                    assert (await case.read("error")).data["code"] == "unexpected_result"
                # Independent negative control, even if the UI correctly suppresses a click.
                case.submit("undo.request")
                await case.read("task.started")
                assert (await case.read("task.updated")).data["task"]["status"] == "handoff"
                await case.read("budget.update")
                case.assert_unresolved(cmd)
            assert [row.status.value for row in case.journal.recent()] == rows
            if outcome == "missingAck":
                await ws.send(json.dumps(dict(type="status", session=case.sid, data=dict(text="withheld"))))
                break
            if outcome == "genericCompletion":
                task["status"] = "completed"
            elif outcome == "missingID":
                del task["undo_cmd_id"]
            elif outcome == "wrongID":
                task["undo_cmd_id"] = older.cmd_id
            await ws.send(terminal.to_json())
            if outcome == "complete":
                await ws.send(terminal.to_json())
            if outcome not in ("complete", "stop", "wrongProof", "missingWindow"):
                break
        await ws.wait_closed()

    async with websockets.serve(bridge, "127.0.0.1", 0) as server:
        print(server.sockets[0].getsockname()[1], case.sid, older.cmd_id, newer.cmd_id, case.scope, flush=True)
        await asyncio.Future()


if __name__ == "__main__":
    signal.alarm(55 if sys.argv[1] in ("missingAck", "typed-expired") else 30)
    asyncio.run(main(sys.argv[1]))
