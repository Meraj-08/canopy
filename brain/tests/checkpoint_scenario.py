"""Offline disruption drill. Each segment starts a fresh Python brain and simulated Mac."""
import argparse
import asyncio
import json
import random
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import ReviewFixture, verified
else:
    from test_general_act import ReviewFixture, verified


class Segment(ReviewFixture):
    owner_token = "fixture-owner-for-isolated-recovery-tests"
    options = dict(mode="drive", drive_consent=True, confirmations=True, revoked_tasks=[],
                   capabilities=["task.started", "capture.invalidation", "act.general.v1", "task.progress"])

    async def play(self, *, db, words, index, token, delay, ref, disruption):
        self.server_options = dict(checkpoint_db=Path(db))
        await self.asyncSetUp()
        target = dict(active_app="com.apple.TextEdit", elements=[dict(self.field, ref=ref)],
                      window_id=41, scope_id=str(uuid.uuid4()), scan_status="complete")
        self.post("ax.elements", **target)
        word = words[index]
        proposal = f'type "{word}"'
        if disruption == "duplicate":
            proposal = f'ax_set #{ref} "{words[0]}"'
        plans = [proposal, f'type "{words[index + 1]}"' if index + 1 < len(words) else 'done "Done"', "complete"]

        waiting = asyncio.Event()

        async def plan(**kwargs):
            if len(plans) == 3:
                await asyncio.sleep(delay)
            elif disruption == "disconnect":
                waiting.set()
                await asyncio.Future()
            return "local:fixture", [plans.pop(0)], 1

        self.session.router.stream_plan = AsyncMock(side_effect=plan)
        if token:
            self.post("task.resume", resume_id=token, text="resume")
        else:
            self.post("input.text.append", text="first " + " then ".join(f'type "{w}"' for w in words))
        await self.read("task.started")
        if token:
            inspect = (await self.read("action.execute")).data
            self.assertEqual(inspect["kind"], "inspect")
            if disruption == "redirect":
                target["elements"][0]["label"] = "Different document"
            self.post("ax.elements", **target, cmd_id=inspect["cmd_id"])
            self.post("action.result", cmd_id=inspect["cmd_id"], **verified("Inspected"))
            if disruption == "redirect":
                await self.status("blocked")
                self.session.router.stream_plan.assert_not_awaited()
                return dict(result="blocked")
        progress = (await self.read("task.progress")).data
        current = progress["id"]
        self.assertNotEqual(current, token)
        self.assertEqual([s["done"] for s in progress["steps"]], [i < index for i in range(len(words))])
        event = await asyncio.wait_for(self.outgoing.get(), delay + 3)
        if disruption == "duplicate":
            self.assertEqual(event.type, "task.updated")
            self.assertIn("already verified", event.data["task"]["summary"])
            return dict(result="blocked")
        self.assertEqual(event.type, "action.execute", event.data)
        edit = event.data
        self.assertEqual((edit["kind"], edit["args"]["text"]), ("type", word))
        if token:
            self.assertEqual(edit["args"]["review"], "required")
        row = dict(word=word, permit=edit["permit"]["permit_id"])
        self.post("ax.elements", **target, cmd_id=edit["cmd_id"])
        self.post("action.result", cmd_id=edit["cmd_id"], **verified("AX selection replacement matched"))
        progress = (await self.read("task.progress")).data
        self.assertEqual(sum(s["done"] for s in progress["steps"]), index + 1)
        if index + 1 == len(words):
            await self.status("completed")
            return dict(row, result="completed")
        if disruption == "disconnect":
            await asyncio.wait_for(waiting.wait(), 2)
            # The transport disappears while the planner is waiting for its next answer.
            return dict(row, result="disconnected", token=current)
        pending = (await self.read("action.execute")).data
        self.post("task.pause")
        await self.read("task.pausing")
        self.post("task.unsent", cmd_id="stale")
        if disruption != "uncertain":
            self.post("task.unsent", cmd_id=pending["cmd_id"])
        paused = (await self.read("task.paused")).data
        if disruption == "uncertain":
            self.assertEqual(paused, {"resume_id": None, "uncertain": True})
            return dict(row, result="uncertain")
        self.assertEqual(paused, {"resume_id": current, "uncertain": False})
        self.post("action.result", cmd_id=pending["cmd_id"], **verified("Late result"))
        return dict(row, result="paused", token=current, retired=pending["permit"]["permit_id"])


async def segment(request):
    fixture = Segment()
    try:
        return await fixture.play(**request)
    finally:
        if hasattr(fixture, "handle"):
            await fixture.close()


def scenario(seed, duration, ending):
    rng = random.Random(seed)
    words = rng.sample("amber blue cyan dawn east fig gold hill ice jade kiwi lime moss navy opal".split(), 10)
    weights = [rng.uniform(0.5, 1.5) for _ in words]
    started = time.monotonic()
    permits, edits, token, disconnects = set(), [], None, 0
    with tempfile.TemporaryDirectory() as temp:
        for i, weight in enumerate(weights):
            request = dict(db=str(Path(temp) / "drive.sqlite"), words=words, index=i, token=token,
                           delay=duration * weight / sum(weights), ref=rng.randint(2, 900),
                           disruption=ending if i == len(words) - 1 else rng.choice(("pause", "disconnect")))
            child = subprocess.run([sys.executable, __file__, "--segment"], input=json.dumps(request),
                                   text=True, stdout=subprocess.PIPE, check=True, timeout=request["delay"] + 12)
            reply = json.loads(child.stdout)
            for key in ("permit", "retired"):
                if key in reply:
                    if reply[key] in permits:
                        raise AssertionError("Reused permit")
                    permits.add(reply[key])
            disconnects += reply["result"] == "disconnected"
            token = reply.get("token")
            if "word" in reply:
                edits.append(reply["word"])
            if not token:
                break
    expected = (words, "completed") if ending == "finish" else (words[:-1], "blocked")
    if (edits, reply["result"]) != expected:
        raise AssertionError("Wrong effects or verdict")
    print(json.dumps(dict(seed=seed, ending=ending, seconds=round(time.monotonic() - started, 2),
                          processes=i + 1, disconnects=disconnects, edits=len(edits), distinct_permits=len(permits), result=reply["result"])))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--segment", action="store_true")
    parser.add_argument("--seconds", type=float, default=150)
    parser.add_argument("--seed", type=int, default=206)
    parser.add_argument("--ending", choices=["finish", "redirect", "duplicate"], default="finish")
    args = parser.parse_args()
    if args.segment:
        print(json.dumps(asyncio.run(segment(json.load(sys.stdin)))))
    else:
        scenario(args.seed, args.seconds, args.ending)
