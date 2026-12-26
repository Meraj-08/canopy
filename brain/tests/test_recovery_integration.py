"""Offline Brain integration with simulated planner, transport and native desktop.

From the repository root with the checkpoints extra installed, run
CANOPY_TIMED_RECOVERY=1 python -m unittest discover -s brain/tests -p test_recovery_integration.py
Omit the environment variable to skip the three real 42-second planner waits.
"""
import asyncio
import importlib.util
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock
from uuid import uuid4

if __package__:
    from .checkpoint_scenario import Segment, verified
    from .test_edit_review import APP, ReviewFixture
else:
    from checkpoint_scenario import Segment, verified
    from test_edit_review import APP, ReviewFixture

from canopy_brain.protocol import AXElement, make_owner_proof
from canopy_brain.providers import ProviderSpec
from canopy_brain.server import CanopyBrainServer

TIMED = os.environ.get("CANOPY_TIMED_RECOVERY") == "1"
# An explicitly requested timed run must fail if durable storage is unavailable.
durable = unittest.skipUnless(TIMED or importlib.util.find_spec("cryptography"), "install checkpoints extra")

DRAFT = APP, 41
NEIGHBOR = APP, 42
OTHER = "com.example.fixture", 53


class Peer(ReviewFixture):
    """One synthetic desktop connection. Identical accessible labels across windows."""

    async def connect(self, server, destination, options):
        self.incoming, self.outgoing = asyncio.Queue(), asyncio.Queue()
        self.handle = asyncio.create_task(server.handle_connection(self))
        self.sid = None
        nonce = str(uuid4())
        self.post("session.create", owner_nonce=nonce,
                  owner_proof=make_owner_proof(Segment.owner_token, nonce), **options)
        self.sid = (await self.read("session.created")).session
        self.session = server.sessions[self.sid]
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected plan"))
        self.app, self.window = destination
        self.field = AXElement(1, "AXTextArea", "Draft", (0, 0, 800, 500), focused=True).safe_summary()
        self.target = dict(active_app=self.app, window_id=self.window, scope_id=str(uuid4()),
                           scan_status="complete", elements=[self.field])
        self.post("ax.elements", **self.target)

    async def review_edit(self, text):
        self.post("input.text.append", text="Type " + text)
        self.assertEqual((await self.read("task.started")).data["target_app"], self.app)
        review = (await self.read("confirm.request")).data
        self.assertEqual(review["command"]["args"], {"text": text})
        self.assertIsNone(self.session.desktop.pending)
        return review["review_id"]

    async def reject_replay(self, key):
        self.approve(key, target_app=self.app, window_id=self.window)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.assertIsNone(self.session.desktop.pending)

    def receipt(self, command, evidence):
        self.post("ax.elements", **self.target, cmd_id=command["cmd_id"])
        self.post("action.result", cmd_id=command["cmd_id"], **verified(evidence))

    async def progress(self, count):
        data = (await self.read("task.progress")).data
        self.assertEqual([s["done"] for s in data["steps"]], [True] * count + [False] * (2 - count))
        return data["id"]


class RecoveryIntegration(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.documents = {DRAFT: [], NEIGHBOR: [], OTHER: []}
        self.permits = set()

    def server(self, **options):
        return CanopyBrainServer(providers=[ProviderSpec("ollama", "fixture")],
                                 owner_token=Segment.owner_token, **options)

    async def connect(self, server, destination=DRAFT, *, background=False):
        options = Segment.options
        if background:
            options = dict(mode="background", target_app=destination[0], confirmations=True,
                           capabilities=["task.started", "capture.invalidation", "background.scoped.v1"])
        peer = Peer()
        self.addAsyncCleanup(peer.close)
        await peer.connect(server, destination, options)
        return peer

    async def dispatch(self, peer, kind, destination):
        event = await asyncio.wait_for(peer.outgoing.get(), 50 if TIMED else 2)
        self.assertEqual(event.type, "action.execute")
        command = event.data
        self.assertEqual(command["kind"], kind)
        permit = command["permit"]
        self.assertEqual((peer.app, peer.window), destination)
        self.assertEqual((permit["target_app"], permit["window_id"]), destination)
        self.assertEqual((permit["session_id"], permit["cmd_id"]), (peer.sid, command["cmd_id"]))
        self.assertNotIn(permit["permit_id"], self.permits)
        self.permits.add(permit["permit_id"])
        return command

    async def write(self, peer, destination, text, *, review=None, resumed=False):
        command = await self.dispatch(peer, "type", destination)
        if review:
            self.assertEqual(command["cmd_id"], "review-" + review)
        if resumed:
            self.assertEqual(command["args"]["review"], "required")
        value = command["args"]["text"]
        self.assertEqual(value, text)
        document = self.documents[destination]
        self.assertNotIn(value, document)
        document.append(value)
        peer.receipt(command, "AX selection replacement matched")

    async def background(self, server):
        first = await self.connect(server, NEIGHBOR, background=True)
        key = await first.review_edit("Amber")
        first.approve(key, window_id=first.window)
        await self.write(first, NEIGHBOR, "Amber", review=key)
        await first.read("budget.update")
        await first.status("completed")
        await first.reject_replay(key)

        second = await self.connect(server, OTHER, background=True)
        fresh = await second.review_edit("Amber")
        self.assertNotEqual(key, fresh)
        await second.reject_replay(key)
        second.approve(fresh, target_app=OTHER[0], window_id=second.window)
        await self.write(second, OTHER, "Amber", review=fresh)
        await second.read("budget.update")
        await second.status("completed")
        for peer in (first, second):
            peer.session.router.stream_plan.assert_not_awaited()
            await peer.close()
            self.assertTrue(peer.outgoing.empty())
        return fresh

    @durable
    async def test_correct_after_interruption(self):
        started = time.monotonic()

        def planner(*commands):
            plans = iter(commands)

            async def plan(**kwargs):
                command = next(plans)
                if TIMED and command.startswith("type "):
                    await asyncio.sleep(42)
                return "local:fixture", [command], 1

            return plan

        with tempfile.TemporaryDirectory() as directory:
            db = Path(directory) / "pause.sqlite"
            server = self.server(checkpoint_db=db)
            drive = await self.connect(server)
            drive.session.router.stream_plan.side_effect = planner('type "Prefix"', 'type "Thursday"')
            drive.post("input.text.append", text='first type "Prefix" then type "Thursday"')
            await drive.read("task.started")
            token = await drive.progress(0)
            await self.write(drive, DRAFT, "Prefix")
            self.assertEqual(await drive.progress(1), token)
            pending = await self.dispatch(drive, "type", DRAFT)
            self.assertEqual(pending["args"]["text"], "Thursday")
            drive.post("task.pause")
            await drive.read("task.pausing")
            drive.post("task.unsent", cmd_id=pending["cmd_id"])
            self.assertEqual((await drive.read("task.paused")).data,
                             dict(resume_id=token, uncertain=False))
            await drive.close()
            self.assertTrue(drive.outgoing.empty())
            retired = await self.background(server)

            restarted = self.server(checkpoint_db=db)
            resume = await self.connect(restarted)
            await resume.reject_replay(retired)
            self.assertFalse(resume.session.tasks)
            resume.session.router.stream_plan.side_effect = planner('type "Friday"', 'done "Done"', "complete")
            resume.post("task.resume", resume_id=token, text="resume", correction="actually, use Friday")
            await resume.read("task.started")
            inspect = await self.dispatch(resume, "inspect", DRAFT)
            resume.session.router.stream_plan.assert_not_awaited()
            resume.receipt(inspect, "Inspected")
            current = await resume.progress(1)
            self.assertNotEqual(current, token)
            task, = resume.session.tasks.values()
            self.assertIn('type "Friday"', task.text)
            self.assertNotIn("Thursday", task.text)
            await self.write(resume, DRAFT, "Friday", resumed=True)
            self.assertEqual(await resume.progress(2), current)
            await resume.status("completed")
            await resume.read("budget.update")
            await resume.close()
            self.assertTrue(resume.outgoing.empty())
            replay = await self.connect(restarted)
            replay.post("task.resume", resume_id=token, text="resume")
            await replay.read("task.started")
            await replay.status("blocked")
            await replay.read("budget.update")
            await replay.close()
            self.assertTrue(replay.outgoing.empty())
            replay.session.router.stream_plan.assert_not_awaited()
            self.assertEqual(self.documents, {DRAFT: ["Prefix", "Friday"], NEIGHBOR: ["Amber"], OTHER: ["Amber"]})
        if TIMED:
            elapsed = time.monotonic() - started
            self.assertGreaterEqual(elapsed, 126)
            print(f"Offline corrected resume: {elapsed:.2f}s, 4 edits, {len(self.permits)} distinct permits")

    async def test_background_window_drift_and_stop(self):
        server = self.server()
        source = await self.connect(server, DRAFT, background=True)
        key = await source.review_edit("Blue")
        source.approve(key, window_id=NEIGHBOR[1])
        await source.read("budget.update")
        await source.status("stale")
        await source.reject_replay(key)

        neighbor = await self.connect(server, NEIGHBOR, background=True)
        pending = await neighbor.review_edit("Blue")
        await neighbor.reject_replay(key)
        neighbor.post("task.dismiss")
        await neighbor.status("stopped")
        await neighbor.reject_replay(pending)
        for peer in (source, neighbor):
            task, = peer.session.tasks.values()
            self.assertEqual(task.commands_dispatched, 0)
            await peer.close()
            self.assertFalse(task.resumable)
            self.assertTrue(peer.outgoing.empty())
        self.assertFalse(server.paused)

    @durable
    async def test_disconnect_with_and_without_receipt(self):
        for interruption in ("window", "focus", "lost_receipt"):
            with self.subTest(interruption=interruption), tempfile.TemporaryDirectory() as directory:
                lost = interruption == "lost_receipt"
                self.documents[DRAFT].clear()
                db = Path(directory) / "pause.sqlite"
                drive = await self.connect(self.server(checkpoint_db=db))
                waiting = asyncio.Event()

                async def plan(**kwargs):
                    if not self.documents[DRAFT]:
                        return "local:fixture", ['type "Blue"'], 1
                    if lost:
                        return "local:fixture", ['type "Green"'], 1
                    waiting.set()
                    await asyncio.Future()

                drive.session.router.stream_plan.side_effect = plan
                drive.post("input.text.append", text='first type "Blue" then type "Green"')
                await drive.read("task.started")
                token = await drive.progress(0)
                await self.write(drive, DRAFT, "Blue")
                self.assertEqual(await drive.progress(1), token)
                if lost:
                    pending = await self.dispatch(drive, "type", DRAFT)
                    self.assertEqual(pending["args"]["text"], "Green")
                    # The app committed the edit, but the socket died before readback.
                    self.documents[DRAFT].append(pending["args"]["text"])
                else:
                    await asyncio.wait_for(waiting.wait(), 2)
                await drive.close()

                fresh = await self.connect(self.server(checkpoint_db=db))
                # A rejected old reply acts as a barrier after reconnect.
                await fresh.reject_replay("retired")
                self.assertFalse(fresh.session.tasks)
                fresh.post("task.resume", resume_id=token, text="resume")
                await fresh.read("task.started")
                if not lost:
                    inspect = await self.dispatch(fresh, "inspect", DRAFT)
                    if interruption == "window":
                        fresh.target["window_id"] = NEIGHBOR[1]
                    else:
                        fresh.target["elements"] = [dict(fresh.field, focused=False),
                                                    dict(fresh.field, ref=2, label="Footer")]
                    fresh.receipt(inspect, "Inspected")
                await fresh.status("blocked")
                fresh.session.router.stream_plan.assert_not_awaited()
                await fresh.read("budget.update")
                await fresh.close()
                self.assertTrue(fresh.outgoing.empty())
                self.assertEqual(self.documents, {DRAFT: ["Blue", "Green"] if lost else ["Blue"],
                                                  NEIGHBOR: [], OTHER: []})
