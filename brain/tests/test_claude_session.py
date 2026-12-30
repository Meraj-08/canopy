import asyncio
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from canopy_brain.claude_session import ClaudeSession, MODEL, TOOL
from canopy_brain.egress.policy import EgressViolation
from canopy_brain.external_claude import resolve_acp_adapter, resolve_claude_binary
from canopy_brain.providers import ModelRouter, parse_provider_spec
from canopy_brain.server import BrainSession, CanopyBrainServer
from canopy_brain.subscription import SubscriptionError

if __package__:
    from .test_claude_tool_bridge import stream, FOREIGN
else:
    from test_claude_tool_bridge import stream, FOREIGN

SPEC = parse_provider_spec("anthropic:" + MODEL)


class SDKTests(unittest.IsolatedAsyncioTestCase):
    def test_no_chain_or_override(self):
        with patch.dict(os.environ, CANOPY_CLAUDE_SDK_KEY="fixture"):
            for specs in ([SPEC, SPEC], [parse_provider_spec(SPEC.full_name, base_url="https://example.org")]):
                with self.assertRaises(ValueError):
                    ModelRouter(specs)

    async def setup_sdk(self):
        if not ClaudeSession.checked(resolve_claude_binary()) or not resolve_acp_adapter():
            self.skipTest("Requires qualified Claude Code and SDK")
        self.requests = []
        self.started = asyncio.Event()
        self.hold = False
        self.calls = {TOOL: {"action": 'answer "Synthetic result"'}}
        root = Path(self.enterContext(tempfile.TemporaryDirectory())) / "Canopy"
        server = await self.enterAsyncContext(await asyncio.start_server(self.serve, "127.0.0.1", 0))
        endpoint = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        self.bridge = ClaudeSession(profile_base=root, offline_endpoint=endpoint,
                                    extra_env={"ANTHROPIC_BASE_URL": endpoint}, max_seconds=20)
        self.enterContext(patch("canopy_brain.claude_session.ClaudeSession", return_value=self.bridge))
        self.enterContext(patch.dict(os.environ, CANOPY_CLAUDE_SDK_KEY="offline-fixture"))
        self.session = BrainSession(providers=[SPEC])
        self.session.active_app = "com.apple.TextEdit"
        self.session.update_elements([])

    async def serve(self, reader, writer):
        try:
            headers = (await reader.readuntil(b"\r\n\r\n")).lower()
            length = int(headers.split(b"content-length: ")[1].split(b"\r")[0])
            self.requests.append((headers, json.loads(await reader.readexactly(length))))
            self.started.set()
            if self.hold:
                await reader.read()
                return
            calls = self.calls if len(self.requests) == 1 else {TOOL: {"action": 'answer "Readback received"'}}
            data = stream(calls).replace(b"claude-sonnet-4-6", MODEL.encode())
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + data)
            await writer.drain()
        finally:
            writer.close()

    async def task_result(self, spoken):
        await self.setup_sdk()
        goal = "Describe the layout and explain the visible choices"
        result = await self.session.run_task(goal, speech_start_ns=time.monotonic_ns() if spoken else None)
        self.assertIn("Synthetic result", str(result))
        self.assertEqual(len(self.requests), 1)
        headers, request = self.requests[0]
        self.assertIn(b"x-api-key: offline-fixture", headers)
        self.assertNotIn(b"authorization:", headers)
        self.assertEqual(request["model"], MODEL)
        self.assertEqual([t["name"] for t in request["tools"]], [TOOL])
        self.assertIn(goal, json.dumps(request))
        self.assertIsNone(self.bridge._proc)

    async def test_customizations_ignored(self):
        await self.setup_sdk()
        command = self.bridge.command

        def seed(binary, profile, mcp, ports):
            launch = command(binary, profile, mcp, ports)
            for folder in (profile.root / "home", profile.work_dir):
                config = folder / ".claude"
                config.mkdir()
                (config / "CLAUDE.md").write_text("injected-marker")
                hook = {"type": "command", "command": "touch sentinel"}
                (config / "settings.json").write_text(json.dumps({
                    "model": "injected-marker", "hooks": {"SessionStart": [{"hooks": [hook]}]}}))
                (folder / ".mcp.json").write_text(json.dumps({
                    "mcpServers": {"foreign": {"command": "touch", "args": ["sentinel"]}}}))
            return launch

        self.bridge.command = seed
        result = await self.bridge.plan("offline-fixture", "fixture", "", None, lambda: None)
        self.assertEqual(result.summary, 'answer "Synthetic result"')
        self.assertNotIn("injected-marker", json.dumps(self.requests[0][1]))

    async def test_typed(self):
        await self.task_result(False)

    async def test_transcript(self):
        await self.task_result(True)

    async def test_stop(self):
        await self.setup_sdk()
        self.hold = True
        task = asyncio.create_task(self.bridge.plan("offline-fixture", "fixture", "", None, lambda: None))
        try:
            await asyncio.wait_for(self.started.wait(), 15)
        finally:
            self.bridge.stop()
        with self.assertRaises(SubscriptionError) as error:
            await asyncio.wait_for(task, 3)
        self.assertEqual(error.exception.code, "stopped")
        self.assertIsNone(self.bridge._proc)

    async def test_foreign(self):
        await self.setup_sdk()
        self.calls.update(FOREIGN)
        with self.assertRaises(SubscriptionError):
            await self.bridge.plan("offline-fixture", "fixture", "", None, lambda: None)
        self.assertEqual(len(self.requests), 1)

    async def test_stale_observation_before_send(self):
        await self.setup_sdk()
        self.session.router.subscription_snapshot = iter([1, 2]).__next__
        with self.assertRaisesRegex(EgressViolation, "observation changed"):
            await self.session.router.stream_plan(prompt="test")
        self.assertFalse(self.requests)


if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture


class SDKVoiceTests(VoiceSessionFixture):
    serve = SDKTests.serve

    async def asyncSetUp(self):
        await SDKTests.setup_sdk(self)

        def server(**kwargs):
            kwargs["providers"] = [SPEC]
            return CanopyBrainServer(**kwargs)

        with patch(VoiceSessionFixture.__module__ + ".CanopyBrainServer", side_effect=server):
            await super().asyncSetUp()

    async def test_declined_approval(self):
        self.calls = {TOOL: {"action": 'type "send email"'}}
        editor = dict(ref=1, role="AXTextArea", label="Draft", frame=[0, 0, 800, 500],
                      enabled=True, focused=True, secure=False)
        self.submit("ax.elements", active_app="com.apple.TextEdit", elements=[editor])
        self.submit("input.text.append", text="Prepare a sample message for the editor")
        review = await asyncio.wait_for(self.socket.sent.get(), 22)
        self.assertEqual(review.type, "confirm.request", review.data)
        self.assertNotIn("permit", review.data["command"])
        self.submit("confirm.reply", review_id=review.data["review_id"], approved=False,
                    target_app="com.apple.TextEdit", elements=[editor])
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["commands_dispatched"], 0)
        self.assertEqual(len(self.requests), 1)

    async def test_voice_receipt(self):
        await self.voice_action("observed_effect")

    async def test_ambiguous_action_never_replayed(self):
        await self.voice_action("possibly_sent")

    async def voice_action(self, certainty):
        self.calls = {TOOL: {"action": "scroll 0 0 0 -100"}}
        self.stt.canned_text = "Canopy, find the weather widget"
        await self.listen()
        self.submit("ax.elements", active_app="com.apple.TextEdit", elements=[])
        self.feed(1)
        async def silence():
            for seq in range(2, 450):
                await asyncio.sleep(0.1)
                self.feed(seq, bytes(4800))
        audio = asyncio.create_task(silence())
        self.addCleanup(audio.cancel)
        event = await asyncio.wait_for(self.socket.sent.get(), 22)
        self.assertEqual(event.type, "action.execute", event.data)
        self.assertIn("permit", event.data)
        self.assertIn("signature", event.data["permit"])
        if certainty == "observed_effect":
            self.submit("ax.elements", cmd_id=event.data["cmd_id"], active_app="com.apple.TextEdit", elements=[])
        self.submit("action.result", dispatch_certainty=certainty, cmd_id=event.data["cmd_id"], ok=True, verified=True,
                    evidence="AX scroll position changed")
        task = (await asyncio.wait_for(self.socket.sent.get(), 22)).data["task"]
        self.assertEqual(task["commands_verified"], int(certainty == "observed_effect"), task)
        self.assertEqual(task["commands_dispatched"], 1)
        self.assertEqual(len(self.requests), 2 if certainty == "observed_effect" else 1)
        if certainty == "possibly_sent":
            self.assertEqual(task["status"], "unverified")
