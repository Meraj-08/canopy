"""Brain half of the offline Mail journey transport, with native result readback."""
import asyncio
import json
from pathlib import Path
import sys

from scenarios import DRAW, archive, cases

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
# Reuse the Mail journey's network/subprocess audit and checkout-local Brain import.
from benchmarks.mail_journey.fixture import server, screen_reading
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, MediaRequirement
from canopy_brain.providers import ProviderSpec
from canopy_brain.safety import PermitIssuer
from canopy_brain.goal_check import task_steps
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
                verdict = "pass" if native and matches else "fail"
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
            if name == "lost-result":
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
                if name in ("correction", "restated-correction"):
                    prepared &= verified("prepare", "Mail selection verified 6, kept 2")
                expected_survivors = set(last.get("inbox", [])) == {4, 5, 6, 7, 8, 9}
                verdict = ("pass" if read and prepared and native and set(archive_rows) == {1, 2, 3}
                           and expected_survivors and "verified" in journal else "fail")
        return dict(**self.case, verdict="fail" if wrong or duplicates else verdict, wrong_target_writes=wrong,
                    duplicate_writes=duplicates, approvals=last.get("approvals", 0), native=results,
                    turns=self.turns, journal=journal, planner_calls=self.planner_calls,
                    dropped_result=self.dropped)


async def main():
    for case in cases():
        if case["workflow"] == "A":
            continue
        fields = {k: v for k, v in case.items() if isinstance(v, str)}
        ready = exchange(dict(type="case", case=fields))
        if ready.get("ready") is not True:
            raise RuntimeError("Swift fixture did not initialize")
        journey = Journey(case, ready.get("correction"))
        try:
            await journey.run()
            exchange(dict(type="row", row=journey.score()))
        finally:
            journey.session.journal.close()


if __name__ == "__main__":
    asyncio.run(main())
