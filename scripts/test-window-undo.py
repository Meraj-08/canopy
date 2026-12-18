"""Exercise actual in-memory server cancellation, signed dispatch and synthetic Swift geometry."""
import asyncio
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "brain/tests"))
from test_voice_session import Socket, VoiceSessionFixture
from canopy_brain.protocol import Envelope, make_owner_proof

APP = "com.apple.TextEdit"


# Run with the installed brain environment: python scripts/test-window-undo.py -v
def setUpModule():
    global bridge
    temp = tempfile.TemporaryDirectory(prefix="canopy-window-undo-")
    unittest.addModuleCleanup(temp.cleanup)
    bridge = Path(temp.name) / "WindowUndoBridge"
    sources = sorted((ROOT / "Sources/CanopyBrainClient").glob("*.swift"))
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", "-whole-module-optimization", *sources,
                    ROOT / "scripts/WindowUndoBridge.swift", "-o", bridge], check=True)


class InterruptionTest(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started"]}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        await self.listen()  # In-memory fake STT, no microphone.
        self.submit("ax.elements", active_app=APP, elements=[])
        self.bridge = await asyncio.create_subprocess_exec(str(bridge),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
        self.bridge.stdin.write((self.sid + "\n").encode())
        self.addAsyncCleanup(self.finish_bridge)

    async def finish_bridge(self):
        self.bridge.stdin.close()
        self.assertEqual(await asyncio.wait_for(self.bridge.wait(), 3), 0)

    def stack(self):
        return [entry.cmd_id for entry in self.session.undo_stack]

    async def exchange(self, effect, payload):
        self.bridge.stdin.write((effect + "\n" + payload + "\n").encode())
        await self.bridge.stdin.drain()
        return json.loads(await asyncio.wait_for(self.bridge.stdout.readline(), 3))

    async def dispatch(self, position, effect="accept"):
        if position == "undo":
            self.submit("undo.request")
        else:
            self.submit("input.text.append", text="move TextEdit " + position)
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["permit"]["session_id"], self.sid)
        self.assertEqual(action["permit"]["target_app"], APP)
        if position == "undo":
            self.assertEqual(action["args"]["position"], "undo:" + self.stack()[-1])
        event = await self.exchange(effect, json.dumps(action))
        self.assertEqual(action["cmd_id"], event["result"]["cmd_id"])
        print("signed", action["cmd_id"], action["args"]["position"], "writes", event["writes"],
              "frame", event["frame"], "last placement eligible", event["pending"], event["result"]["message"])
        return event

    async def deliver(self, event):
        result = event["result"]
        self.submit("ax.elements", active_app=APP, elements=[], cmd_id=result["cmd_id"])
        self.submit("action.result", **result)
        status = (await self.read("task.updated")).data["task"]["status"]
        await self.read("budget.update")
        print("brain", status, "stack", self.stack())
        return status

    async def assert_undo_empty(self):
        self.assertEqual(self.stack(), [])
        self.submit("undo.request")
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "undo_empty")
        await self.read("budget.update")

    async def interrupt_after_a(self, position):
        a = await self.dispatch("left")
        self.assertEqual(await self.deliver(a), "completed")
        self.assertEqual(a["frame"], [0, 30, 800, 970])
        b = await self.dispatch(position, "cancel" if position == "right" else "accept")
        self.assertEqual(b["result"]["verified"], position != "right")
        self.assertTrue(b["pending"])
        if position == "right":
            self.assertEqual(b["frame"], [25, 30, 800, 970])
            self.assertFalse(b["result"]["partial_change"])
        await self.retire_before_delivery(b)
        return b

    async def retire_before_delivery(self, event):
        # The native effect may already exist. No inverse survives an unknown receipt.
        result = event["result"]
        self.submit("live.stop")
        terminal = await self.read("task.updated")
        task = terminal.data["task"]
        self.assertEqual(task["status"], "stopped")
        self.assertEqual(task["interrupted_cmd_id"], result["cmd_id"])
        await self.read("live.state")
        self.assertTrue(self.session.stopped)
        self.assertIsNone(self.session.desktop.pending)
        self.assertIsNone(self.session.active_app)
        self.assertEqual(self.stack(), [])
        retired = await self.exchange("retire", terminal.to_json())
        self.assertEqual(retired, {"retired": result["cmd_id"], "frame": event["frame"]})

        self.submit("ax.elements", cmd_id=result["cmd_id"], active_app=APP, elements=[])
        self.submit("action.result", **result)
        self.submit("undo.request")
        self.submit("input.text.append", text="move TextEdit center")
        for code in ("unexpected_observation", "unexpected_result", "inactive", "inactive"):
            self.assertEqual((await self.read("error")).data["code"], code)
        self.assertEqual(self.stack(), [])
        self.assertTrue(self.socket.sent.empty())
        print("retired", result["cmd_id"], "late observation, result, Undo and repeat rejected")

    async def test_interrupted_partial_must_not_restore_wrong_entry(self):
        b = await self.interrupt_after_a("right")
        self.assertEqual(b["writes"], 1)
        self.assertFalse(b["result"]["retryable"])

    async def test_lost_success_reply_also_refuses_wrong_inverse(self):
        b = await self.interrupt_after_a("center")
        self.assertEqual((b["writes"], b["frame"]), (1, [400, 30, 800, 970]))

    async def test_new_placement_after_interruption_is_independently_undoable(self):
        b = await self.interrupt_after_a("right")
        old = self.sid
        await self.disconnect()
        self.socket = Socket()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = "window-undo-reconnect"
        self.socket.inbox.put_nowait(Envelope("session.create", {
            **self.options, "target_app": APP, "owner_nonce": nonce,
            "owner_proof": make_owner_proof("test-owner", nonce),
        }).to_json())
        self.sid = (await self.read("session.created")).session
        self.assertNotEqual(self.sid, old)
        self.session = self.server.sessions[self.sid]
        self.assertEqual(self.stack(), [])
        # A configured bundle alone is insufficient for a new tracked session.
        self.submit("input.text.append", text="move TextEdit center")
        await self.read("task.started")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual((task["status"], task["commands_dispatched"]), ("stale", 0))
        await self.read("budget.update")
        fresh = await self.exchange("reconnect", self.sid)
        self.assertEqual(fresh["elements"][0]["frame"], b["frame"])
        self.submit("ax.elements", active_app=APP, elements=fresh["elements"])
        await self.assert_undo_empty()

        c = await self.dispatch("center")
        self.assertEqual(await self.deliver(c), "completed")
        self.assertEqual(self.stack(), [c["result"]["cmd_id"]])
        restore_c = await self.dispatch("undo")
        self.assertEqual(await self.deliver(restore_c), "verified")
        self.assertEqual((restore_c["writes"], restore_c["frame"]), (1, b["frame"]))
        await self.assert_undo_empty()

    async def test_signed_undo_never_searches_below_different_native_origin(self):
        move = await self.dispatch("left")
        self.assertEqual(await self.deliver(move), "completed")
        undo = await self.dispatch("undo", "different-origin")
        self.assertEqual((undo["writes"], undo["frame"]), (0, move["frame"]))
        self.assertEqual(await self.deliver(undo), "failed")
        self.assertFalse(self.session.stopped)
        await self.assert_undo_empty()

    async def test_interrupted_partial_restore_retires_even_older_history(self):
        for position in ("left", "center"):
            self.assertEqual(await self.deliver(await self.dispatch(position)), "completed")
        self.assertEqual(len(self.stack()), 2)
        undo = await self.dispatch("undo", "cancel")
        self.assertTrue(undo["pending"])
        self.assertFalse(undo["result"]["verified"])
        self.assertEqual((undo["writes"], undo["frame"]), (1, [425, 30, 800, 970]))
        await self.retire_before_delivery(undo)

    async def test_source_loss_does_not_publish_or_reactivate_history(self):
        self.assertEqual(await self.deliver(await self.dispatch("left")), "completed")
        self.assertEqual(len(self.stack()), 1)
        move = await self.dispatch("right on display 2", "disconnect-source")
        self.assertEqual((move["writes"], move["frame"]), (1, [2400, 30, 800, 970]))
        self.assertEqual(await self.deliver(move), "failed")
        self.assertFalse(move["pending"])
        self.assertIs(move["result"]["partial_change"], False)
        self.assertIs(move["result"]["retryable"], False)
        await self.assert_undo_empty()

    async def test_partial_move_and_partial_restore_keep_the_same_origin(self):
        ids = set()
        for position, effect in [("left", "partial"), ("undo", "partial"), ("undo", "accept")]:
            event = await self.dispatch(position, effect)
            result = event["result"]
            ids.add(result["cmd_id"])
            if position == "left":
                origin = result["cmd_id"]
            partial = effect == "partial"
            self.assertEqual(event["writes"], 1)
            self.assertIs(result["partial_change"], partial)
            self.assertIs(result["retryable"], False)
            self.assertIs(event["pending"], partial)
            self.assertEqual(await self.deliver(event), "failed" if partial else "verified")
            self.assertEqual(self.stack(), [origin] if partial else [])
        self.assertEqual(len(ids), 3)
        self.assertEqual(event["frame"], [100, 80, 820, 670])
        await self.assert_undo_empty()

    async def test_two_matching_entries_restore_in_reverse_order(self):
        a = await self.dispatch("left")
        self.assertEqual(await self.deliver(a), "completed")
        self.assertEqual(await self.deliver(await self.dispatch("center")), "completed")
        for frame in [a["frame"], [100, 80, 820, 670]]:
            undo = await self.dispatch("undo")
            self.assertEqual(await self.deliver(undo), "verified")
            self.assertEqual((undo["writes"], undo["frame"]), (1, frame))
        self.assertEqual(self.stack(), [])

if __name__ == "__main__":
    unittest.main()
