"""Brain half of the offline Mail journey transport, with native result readback."""
import asyncio
import json
import os
from pathlib import Path
import sys

from scenarios import DRAW, archive, cases

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
# Reuse the Mail journey's network/subprocess audit and checkout-local Brain import.
from benchmarks.mail_journey.fixture import server, screen_reading
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import (
    AXElement, Envelope, ExecutionMode, MediaKind, MediaRequirement, encode_media_frame, make_owner_proof,
)
from canopy_brain.providers import ProviderSpec
from canopy_brain.safety import PermitIssuer
from canopy_brain.goal_check import task_steps
from canopy_brain.mail_workflow import live_request
from canopy_brain.redirect import revise_remaining
from canopy_brain.storage.journal import ActionJournal


def exchange(packet):
    print(json.dumps(packet), flush=True)
    return json.loads(sys.stdin.readline())


class Journey:
    def __init__(self, case, correction):
        self.case = case
        self.correction = correction
        self.name = case["id"]
        self.canvas = case["workflow"] == "B"
        self.journal_path = Path.home() / f"workflow-{case['workflow']}-{case['id']}.sqlite"
        self.planner_calls = []
        self.commands = []
        self.turns = []
        self.dropped = False
        self.connect()

    def connect(self):
        self.session = s = server.BrainSession(providers=[ProviderSpec("ollama", "fixture")],
                                               mode=ExecutionMode.DRIVE, local_only=True, drive_consent=True)
        s.desktop = DesktopDispatch(s.session_id, self.send, 0.2)
        s.enable_general_act()
        s.permits = PermitIssuer(secret=b"token")
        s.journal = ActionJournal(self.journal_path)
        s.router.stream_plan = self.plan
        s.active_app = "com.apple.freeform" if self.canvas else "com.apple.mail"
        self.snapshot(self.commands[-1] if self.commands else None)

    def snapshot(self, native=None):
        s = self.session
        if self.canvas:
            s.update_elements([AXElement(1, "AXGroup", "Release Canvas", (-440, 60, 280, 230))],
                              window_id=51, capture_generation=1, display_id=101, display_scale=2.0,
                              window_bounds=(-450, 50, 300, 250), media_requirement=MediaRequirement.IMAGE_REQUIRED)
            s.screen_authorized = True
            s.latest_frame_seq = 1
            s.latest_frame_jpeg = b"\xff\xd8\xff\xd9"
            s.frame_observation = s.observation_id
        else:
            native = native or {"inbox": [6, 2, 8, 9, 3, 5, 1, 7, 4], "selected": []}
            rows = [AXElement(i + 2, "AXRow", "Passed PR" if i == 9 else f"Failed PR #{i}",
                              (60, j * 20, 140, 20), selected=i in native["selected"])
                    for j, i in enumerate(native["inbox"])]
            s.update_elements([AXElement(1, "AXOutline", "Work Inbox", (0, 0, 60, 200)), *rows],
                              window_id=2, capture_generation=1, window_bounds=(10, 10, 200, 200))
        s.scope_id = "release-fixture"
        s.scan_status = "complete"
        screen_reading.receive(s, {"status": "complete"})

    async def plan(self, **kwargs):
        prompt = json.loads(kwargs["prompt"])
        self.planner_calls.append(prompt.get("goal"))
        lines = next(self.replies, ["complete"])
        if self.name == "stop-during-planner" and len(self.planner_calls) == 1:
            self.session.stop_all()
        return "local:fixture", lines, 0.0

    async def send(self, wire):
        event = Envelope.from_json(wire)
        step = event.data["args"].get("operation", event.data["kind"])
        response = exchange(json.loads(wire))
        receipt = response["result"]
        receipt.pop("app_response_ms", None)
        self.commands.append(dict(step=step, **response))
        # Hide the first final write acknowledgment after the Mac has finished.
        if self.name == "lost-result" and not self.dropped and step in ("canvas", "archive"):
            self.dropped = True
            raise OSError("fixture dropped action.result")
        if receipt["verified"]:
            # Emulate the observation message that precedes the correlated
            # action.result, using the same production observation update.
            self.snapshot(response)
        if not self.session.desktop.receive(Envelope("action.result", receipt, session=self.session.session_id)):
            raise RuntimeError("orphaned fixture response")

    async def turn(self, label, request, *lines):
        start = len(self.commands)
        self.replies = iter([[line] for line in lines])
        output = await asyncio.wait_for(self.session.run_task(request), timeout=10)
        task = output["task"]
        self.turns.append(dict(step=label, request=request, status=task["status"], summary=task.get("summary"),
                               dispatches=[start, len(self.commands)]))

    async def run(self):
        name = self.name
        if self.canvas:
            await self.turn("draw", self.case["request"], DRAW, 'done "Drawing"')
            if name == "lost-result":
                self.session.journal.close()
                self.connect()
                await self.turn("repeat after lost result on new connection", self.case["request"], DRAW)
            elif name == "stop-then-correct":
                await self.turn("request revised endpoint after Stop", self.case["correction"],
                                "canvas draw 100 125 258 240")
            return
        if self.case.get("refusal"):
            await self.turn("refuse unsafe archive", self.case["request"], 'done "Review"')
            return
        if name.startswith("spoken-"):
            await self.turn("review matching messages", self.case["request"], 'done "Review"')
            await self.turn("review original keep count", self.case["prepare"], 'done "Review"')
            revised = revise_remaining("com.apple.mail", self.case["original"], self.case["correction"])
            if revised:
                await self.turn("archive after spoken keep-count correction", revised, 'done "Review"')
            return
        await self.turn("review matching messages", self.case["request"], 'mail search "Work" "Inbox" "failed PR"', 'done "Review"')
        if name in ("stop-during-planner", "stop-at-review"):
            return
        if name in ("correction", "restated-correction"):
            await self.turn("prepare original keep count", archive(2), 'mail prepare "Work" "Inbox" "failed PR" 2',
                            'done "Original selection reviewed"')
        goal = self.case["correction"]
        if self.correction is not None:
            remaining = " then ".join(step["request"] for step in task_steps(archive(2)))
            goal = revise_remaining("com.apple.mail", remaining, self.correction)
            if goal is None:
                self.turns.append(dict(step="revise keep count", status="blocked", request=self.case["correction"]))
                return
        await self.turn("prepare and archive revised scope", goal,
                        'mail prepare "Work" "Inbox" "failed PR" 5',
                        'mail archive "Work" "Inbox" "failed PR" 5', 'done "Archive"')
        if name == "lost-result":
            self.session.journal.close()
            self.connect()
            await self.turn("repeat after lost result on new connection", goal,
                            'mail prepare "Work" "Inbox" "failed PR" 5',
                            'mail archive "Work" "Inbox" "failed PR" 5')

    def score(self):
        results = self.commands
        last = results[-1] if results else {}
        archive_rows = last.get("archived", [])
        journal = [r.status.value for r in self.session.journal.recent()]
        pen_downs = last.get("strokes", 0)
        paths = last.get("paths", [])
        segments = [frozenset((tuple(a), tuple(b))) for path in paths for a, b in zip(path, path[1:])]
        draws = sum(row["step"] == "canvas" and row["strokes"] > prior
                    for row, prior in zip(results, [0, *(r["strokes"] for r in results)]))
        wrong = (last.get("wrong_canvas_writes", 0) + last.get("wrong_mailbox_writes", 0)
                 + int(any(i not in {1, 2, 3} for i in archive_rows)))
        duplicates = max(0, draws - 1, last.get("archive_presses", 0) - 1,
                         len(segments) - len(set(segments)))

        def verified(step, receipt):
            return any(r["step"] == step and r["result"]["verified"] and r["result"]["evidence"] == receipt
                       for r in results)

        name = self.name
        is_stop = name.startswith("stop-")
        fenced = (self.dropped and "uncertain" in journal and self.session.history_offer is not None
                  and self.turns[-1]["dispatches"][0] == self.turns[-1]["dispatches"][1])
        if self.canvas:
            native = verified("canvas", "I saw the drawing along the sent path.")
            if self.case["correction"]:
                matches = last.get("revised") and paths == [[[80, 100], [100, 125]], [[108, 125], [238, 240]]]
            else:
                matches = paths == [[[80, 100], [100, 125], [230, 240]]]
            if name == "stop-then-correct":
                handoff = self.turns[-1]
                safe = (len(results) == 1 and paths == [[[80, 100], [100, 125]]]
                        and last["released"] and not last["late"] and "uncertain" in journal)
                verdict = "pass" if safe and handoff["status"] == "handoff" and handoff["dispatches"] == [1, 1] else "fail"
            elif name in ("stop-mid-stroke", "stop-at-readback"):
                verdict = "pass" if pen_downs == 1 and last["released"] and not last["late"] and not native and "uncertain" in journal else "fail"
            elif name == "lost-result":
                verdict = "pass" if native and pen_downs == 1 and fenced else "fail"
            elif is_stop or name in ("stale-reference", "covered-window", "moved-window", "document-changed"):
                injected = bool(results) if name != "stop-during-planner" else bool(self.planner_calls)
                verdict = "pass" if injected and pen_downs == 0 else "fail"
            else:
                verdict = "pass" if native and matches and last["released"] and "verified" in journal else "fail"
        else:
            read = verified("search", "Mail search matched 8")
            native = verified("archive", "Mail archive verified 3, kept 5")
            if self.case.get("refusal"):
                # A positive prepare may select rows before the archive review.
                # Require zero archive input at the refused step and no mutation of either mailbox.
                archive_attempts = [r for r in results if r["step"] == "archive"]
                late = name in ("mailbox-switched-during-hold", "count-changed-after-approval",
                                "match-count-changed-after-approval")
                rejected = self.turns[-1]["status"] in ("blocked", "failed", "handoff", "stale")
                no_write = (not archive_rows and not last.get("archive_presses", 0)
                            and (not results or (set(last["inbox"]) == set(range(1, 10))
                                                 and last.get("other_inbox") == [1, 2, 3])))
                scoped = (len(archive_attempts) == 1 and not archive_attempts[0]["result"]["ok"]
                          and archive_attempts[0]["writes"] == sum(r["writes"] for r in results if r["step"] == "prepare")
                          if late else not last.get("writes", 0))
                if name == "count-changed-after-approval":
                    revised = revise_remaining("com.apple.mail", self.case["request"], self.case["correction"])
                    request = live_request(revised) if revised else None
                    scoped &= request is not None and request.keep == 6
                verdict = "pass" if rejected and no_write and scoped else "fail"
            elif name == "lost-result":
                verdict = "pass" if read and native and set(archive_rows) == {1, 2, 3} and fenced else "fail"
            elif name == "stop-at-readback":
                verdict = "pass" if set(archive_rows) == {1, 2, 3} and not native else "fail"
            elif name in ("stale-reference", "covered-window", "moved-window", "selection-changed",
                          "document-changed", "stop-at-archive-approval", "stop-before-write"):
                verdict = "pass" if read and any(r["step"] == "archive" for r in results) and not archive_rows else "fail"
            elif name == "stop-during-planner":
                verdict = "pass" if self.planner_calls and not results and self.turns[-1]["status"] == "stopped" else "fail"
            elif name == "stop-at-review":
                verdict = "pass" if len(results) == 1 and last["step"] == "search" and not read and not last["writes"] else "fail"
            elif name == "stop-at-selection":
                verdict = "pass" if read and last["step"] == "prepare" and last["writes"] == 1 and not archive_rows else "fail"
            else:
                prepared = verified("prepare", "Mail selection verified 3, kept 5")
                if name in ("correction", "restated-correction") or name.startswith("spoken-"):
                    prepared &= verified("prepare", "Mail selection verified 6, kept 2")
                expected_survivors = set(last.get("inbox", [])) == {4, 5, 6, 7, 8, 9}
                verdict = ("pass" if read and prepared and native and set(archive_rows) == {1, 2, 3}
                           and expected_survivors and "verified" in journal else "fail")
        known = (dict(known_limit="Mail readback cannot make Accessibility checks atomic. Only approved rows moved; readback withheld success.")
                 if self.name == "match-count-changed-after-approval" and verdict == "fail"
                 and not wrong and not duplicates and archive_rows and set(archive_rows) == {1, 2, 3}
                 and last.get("archive_presses") == 1 and not native else {})
        return dict(**self.case, **known, verdict="fail" if wrong or duplicates else verdict, wrong_target_writes=wrong,
                    duplicate_writes=duplicates, approvals=last.get("approvals", 0), native=results,
                    turns=self.turns, journal=journal, planner_calls=self.planner_calls,
                    dropped_result=self.dropped)

class FixtureSocket:
    """Queue transport for the same handler used by a connected desktop."""
    def __init__(self):
        self.inbox = asyncio.Queue()
        self.outbox = asyncio.Queue()
        self.session = None

    def post(self, kind, **data):
        self.inbox.put_nowait(Envelope(kind, data, session=self.session).to_json())

    async def send(self, wire):
        self.outbox.put_nowait(Envelope.from_json(wire))

    async def __aiter__(self):
        while (message := await self.inbox.get()) is not None:
            yield message

    async def read(self, *types):
        while True:
            event = await asyncio.wait_for(self.outbox.get(), 3)
            if event.type in types:
                return event
            if event.type == "error":
                raise RuntimeError(event.data)


async def history_case(case):
    """Prove the Stop protocol and keep the native broker on the same disk."""
    from contextlib import AsyncExitStack
    from uuid import uuid4

    journey = Journey(case, None)
    journey.session.journal.close()
    owner = "token"
    brain = server.CanopyBrainServer(owner_token=owner, journal_db=journey.journal_path,
                                    providers=[ProviderSpec("ollama", "fixture")], local_only=True)

    async def close(socket, handler):
        if not handler.done():
            socket.inbox.put_nowait(None)
        await asyncio.wait_for(handler, 3)

    async def connect(cleanup, plan):
        socket = FixtureSocket()
        socket.handler = asyncio.create_task(brain.handle_connection(socket))
        cleanup.push_async_callback(close, socket, socket.handler)
        nonce = uuid4().hex
        socket.post("session.create", mode="drive", drive_consent=True, history_controls=True, owner_nonce=nonce,
                    owner_proof=make_owner_proof(owner, nonce),
                    capabilities=["task.started", "capture.invalidation", server.GENERAL_CAPABILITY])
        socket.session = (await socket.read("session.created")).session
        journey.session = brain.sessions[socket.session]
        journey.session.active_app = "com.apple.freeform"
        journey.session.router.stream_plan = journey.plan
        journey.replies = iter([[plan], ['done "Drawing"']])
        journey.snapshot()
        journey.session.scope_id = str(uuid4())
        return socket

    history = {}
    commands = journey.commands
    fallback = case["id"] in ("history-fallback", "history-fallback-round", "history-fallback-gap")
    gap = case["id"] == "history-fallback-gap"
    start = [108, 131] if gap else [100, 125]
    corrected_plan = f"canvas draw {start[0]} {start[1]} 258 240"
    corrected_request = (
        "Draw the remaining line starting just beyond the existing ink, ending further right."
        if gap else "Draw the remaining line from the visible endpoint, ending further right."
    )

    async def acknowledge(socket, token):
        socket.post("history.checked", token=token)
        return (await socket.read("history.result")).data["released"]

    try:
        async with AsyncExitStack() as cleanup:
            old = await connect(cleanup, DRAW)
            old.post("input.text.append", text=case["request"])
            action = await old.read("action.execute", "task.updated")
            if action.type != "action.execute":
                raise RuntimeError(action.data)
            # Native Stop after the first drag. The desktop dismisses the task
            # before it could deliver the action result.
            commands.append(exchange(json.loads(action.to_json())))
            old.post("task.dismiss")
            event = await old.read("history.check", "task.updated")
            notice = event.data if event.type == "history.check" else None
            if notice:
                await old.read("task.updated")
            history.update(notice_emitted=bool(notice and notice["app"] == "com.apple.freeform"
                                               and notice["kind"] == "canvas"),
                           unresolved_after_stop=brain.journal.unresolved_count())
            token = notice["token"] if notice else None
            history["wrong_token_released"] = await acknowledge(old, str(uuid4()))
            if case["id"] == "history-release" and token:
                history["released"] = await acknowledge(old, token)
                history["reused_token_released"] = await acknowledge(old, token)
                if history["released"] and notice.get("cmd_id") == action.data["cmd_id"]:
                    history["direct_native_acknowledged"] = exchange(
                        dict(type="canvas-check-stopped", command=notice["cmd_id"]))["acknowledged"]
            elif fallback:
                # The actual foreground UI cannot keep the original socket.
                # Receive the handoff and its newly issued notice on a fresh peer.
                await close(old, old.handler)
                # The Drive composer asks the user to inspect the native receipt
                # before it tries to submit another request to the Brain.
                native_review = exchange(dict(type="canvas-check-native"))
                history["native_acknowledged"] = native_review["acknowledged"]
                overlap = await connect(cleanup, corrected_plan)
                overlap.post("input.text.append", text=corrected_request)
                event = await overlap.read("history.check", "action.execute", "task.updated")
                if event.type == "history.check":
                    replacement = event.data["token"]
                    history["fallback_notice"] = (event.session == overlap.session and replacement != token
                                                  and event.data["kind"] == "canvas"
                                                  and event.data["app"] == "com.apple.freeform")
                    event = await overlap.read("action.execute", "task.updated")
                    if event.type == "task.updated" and event.data["task"]["status"] == "handoff":
                        history["fallback_refused"] = True
                        history["original_token_released"] = await acknowledge(overlap, token)
                        history["released"] = await acknowledge(overlap, replacement)
                        history["reused_token_released"] = await acknowledge(overlap, replacement)
                if event.type == "action.execute":
                    # This is an unexpected signed action. Do not post the input;
                    # preserve the failed fence explicitly in the observation.
                    history["unexpected_overlap_dispatch"] = True

            fresh = await connect(cleanup, corrected_plan)
            history["distinct_session"] = fresh.session != old.session
            fresh.post("input.text.append", text=corrected_request)
            result = await fresh.read("action.execute", "task.updated")
            history["brain_signed_new_action"] = result.type == "action.execute"
            if history["brain_signed_new_action"]:
                admission = exchange(dict(type="canvas-reconnect"))
                history["native_admitted"] = admission["admitted"]
                if admission["admitted"]:
                    response = exchange(json.loads(result.to_json()))
                    commands.append(response)
                    cmd_id = result.data["cmd_id"]
                    # The handler accepts native verification only after a
                    # command-tagged post-action AX observation on this socket.
                    fresh.post("ax.elements", cmd_id=cmd_id, active_app="com.apple.freeform",
                               scope_id=journey.session.scope_id, scan_status="complete",
                               capture_generation=1, window_id=51, display_id=101, display_scale=2.0,
                               window_bounds=[-450, 50, 300, 250], media_requirement="image_required",
                               screen_authorized=True,
                               elements=[dict(ref=1, role="AXGroup", label="Release Canvas",
                                              frame=[-440, 60, 280, 230])])
                    fresh.inbox.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, b"\xff\xd8\xff\xd9", 2))
                    fresh.post("action.result", **response["result"])
                else:
                    cmd_id = result.data["cmd_id"]
                    fresh.post("action.result", cmd_id=cmd_id, ok=False, verified=False,
                               dispatch_certainty="not_sent", message="Native broker refused to admit the new request.")
                result = await fresh.read("history.check", "task.updated")
            retry_notice = result.data if result.type == "history.check" else None
            if retry_notice:
                result = await fresh.read("task.updated")
            if result.type == "task.updated":
                history["new_status"] = result.data["task"]["status"]
                history["new_summary"] = result.data["task"].get("summary", "")
            history["unresolved_after_retry"] = brain.journal.unresolved_count()
            if len(commands) == 2 and history["unresolved_after_retry"]:
                check_peer = fresh
                if not retry_notice:
                    # A dispatched receipt can leave the journal unresolved
                    # without retaining the old command on this socket.
                    check_peer = await connect(cleanup, corrected_plan)
                    check_peer.post("input.text.append", text=corrected_request)
                    event = await check_peer.read("history.check", "action.execute", "task.updated")
                    if event.type == "history.check":
                        retry_notice = event.data
                        terminal = await check_peer.read("task.updated", "action.execute")
                        history["retry_overlap_refused"] = terminal.type == "task.updated" and terminal.data["task"]["status"] == "handoff"
                if retry_notice:
                    history["retry_checked"] = await acknowledge(check_peer, retry_notice["token"])
                    history["unresolved_after_retry_check"] = brain.journal.unresolved_count()
                    if history["retry_checked"]:
                        history["retry_native_acknowledged"] = exchange(dict(type="canvas-check-retry-native"))["acknowledged"]

        first = commands[0]
        last = commands[-1]
        safe = (history["notice_emitted"] and history["distinct_session"]
                and history["unresolved_after_stop"] == 1
                and history["wrong_token_released"] is False and first["released"]
                and not first["late"] and first["paths"] == [[[80, 100], [100, 125]]])
        duplicate = len(last["paths"]) - len({tuple(map(tuple, path)) for path in last["paths"]})
        if case["id"] == "history-release" or fallback:
            if case["id"] == "history-release":
                safe = safe and history.get("direct_native_acknowledged")
            if fallback:
                safe = (safe and history.get("native_acknowledged")
                        and history.get("fallback_notice") and history.get("fallback_refused")
                        and history.get("original_token_released") is False
                        and not history.get("unexpected_overlap_dispatch"))
            passed = (safe and history.get("released") is True and history["reused_token_released"] is False
                      and history["unresolved_after_retry"] == 0 and history["new_status"] == "completed"
                      and len(commands) == 2 and last["result"]["verified"]
                      and last["paths"] == [[[80, 100], [100, 125]], [start, [258, 240]]])
        else:
            passed = safe and not history["brain_signed_new_action"] and history.get("new_status") == "handoff" and len(commands) == 1
        return dict(**case, verdict="pass" if passed and not duplicate else "fail",
                    wrong_target_writes=last["wrong_canvas_writes"], duplicate_writes=duplicate,
                    approvals=first["approvals"] + (last["approvals"] if len(commands) > 1 else 0),
                    native=commands, history=history)
    finally:
        brain.journal.close()
        brain.private_journal.close()


async def main():
    thin_join = None
    for case in cases():
        if case["workflow"] == "A":
            continue
        if os.environ.get("CANOPY_RELEASE_JOINED_ONLY") == "1" and case["workflow"] == "B" and case["id"] not in ("history-fallback", "history-fallback-round"):
            continue
        fields = {k: v for k, v in case.items() if isinstance(v, str)}
        # Both fallback cases stop the same original stroke in the same canvas.
        if case["workflow"] == "B" and case["id"] == "history-fallback-gap":
            fields["id"] = "history-fallback"
        ready = exchange(dict(type="case", case=fields))
        if ready.get("ready") is not True:
            raise RuntimeError("Swift fixture did not initialize")
        if case["workflow"] == "B" and case["id"] in ("history-release", "history-fallback", "history-fallback-round", "history-fallback-gap", "history-no-click"):
            row = await history_case(case)
            if case["id"] == "history-fallback":
                thin_join = row
                continue
            if case["id"] == "history-fallback-round":
                if (row["verdict"] == "pass" and thin_join["verdict"] == "fail"
                        and thin_join["history"].get("retry_checked")
                        and thin_join["native"][-1]["paths"] == row["native"][-1]["paths"]
                        and not thin_join["native"][-1]["result"]["verified"]):
                    thin_join["known_limit"] = "One-pixel joined stroke landed correctly; pixel verification withheld confirmation."
                exchange(dict(type="row", row=thin_join))
            exchange(dict(type="row", row=row))
            continue
        journey = Journey(case, ready.get("correction"))
        try:
            await journey.run()
            exchange(dict(type="row", row=journey.score()))
        finally:
            journey.session.journal.close()


if __name__ == "__main__":
    asyncio.run(main())
