"""Exercise the standalone MCP launcher without an account, model, or desktop."""

import asyncio
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest


LAUNCHER = Path(__file__).resolve().parents[2] / "scripts" / "claude-mcp.py"


@unittest.skipUnless(sys.platform in ("darwin", "linux"), "Requires Unix sockets")
class StandaloneClaudeMCPTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        # Keep the Unix socket path below macOS's sockaddr_un limit.
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.token = self.home / ".config/canopy/claude-mcp.token"

    async def launch(self, *args, messages=(), expected=0):
        proc = await asyncio.create_subprocess_exec(
            sys.executable, "-I", str(LAUNCHER), *args, cwd=self.home,
            env={"HOME": str(self.home), "CANOPY_MCP_TOKEN": "ambient-token"},
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            wire = "".join(json.dumps(message) + "\n" for message in messages)
            stdout, stderr = await asyncio.wait_for(proc.communicate(wire.encode()), 20)
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        if self.token.exists():
            self.assertFalse(self.token.read_bytes() in stdout + stderr, "Pairing token leaked")
        self.assertEqual(proc.returncode, expected, stderr.decode())
        return stdout.decode().strip()

    async def test_identity_private_stable_and_required(self):
        await self.launch(expected=2)
        digest = await self.launch("--init")
        self.assertEqual(digest, hashlib.sha256(self.token.read_bytes()).hexdigest())
        self.assertEqual(self.token.stat().st_mode & 0o777, 0o600)
        self.assertEqual(await self.launch("--init"), digest)
        self.token.chmod(0o644)
        await self.launch("--status", expected=2)

    async def test_real_stdio_to_isolated_owner(self):
        digest = await self.launch("--init")
        socket = self.home / "Library/Application Support/Canopy/Writer/goals.sock"
        socket.parent.mkdir(parents=True)
        operations = []
        paired = True

        async def owner(reader, writer):
            req = json.loads(await reader.readline())
            operations.append(req["operation"])
            if not paired or hashlib.sha256(req["token"].encode()).hexdigest() != digest:
                reply = {"error": "Unpaired"}
            elif req["operation"] == "availability":
                reply = {"status": "available"}
            elif req["operation"] == "describe_window":
                reply = {"error": "Unsupported"}
            else:
                status = "stopped" if req["operation"] == "cancel" else "admitted"
                reply = {"task_id": "opaque", "status": status, "private": "hidden"}
            writer.write(json.dumps(reply).encode() + b"\n")
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        async with await asyncio.start_unix_server(owner, path=str(socket)):
            self.assertEqual(json.loads(await self.launch("--status"))["native"], "available")
            messages = [
                {"jsonrpc": "2.0", "method": "initialize", "id": 1},
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                {"jsonrpc": "2.0", "method": "tools/list", "id": 2},
            ]
            for name, args in [
                ("canopy_run_task", {"text": "fixture", "request_id": "one"}),
                ("canopy_task_status", {"task_id": "opaque"}),
                ("canopy_stop", {"task_id": "opaque"}),
                ("canopy_observe", {"task_id": "opaque", "view": "window"}),
            ]:
                messages.append({"jsonrpc": "2.0", "method": "tools/call", "id": len(messages),
                                 "params": {"name": name, "arguments": args}})
            output = await self.launch(messages=messages)
            replies = [json.loads(line) for line in output.splitlines()]
            self.assertEqual([reply["id"] for reply in replies], [1, 2, 3, 4, 5, 6])
            self.assertEqual({t["name"] for t in replies[1]["result"]["tools"]},
                             {"canopy_run_task", "canopy_task_status", "canopy_stop", "canopy_observe"})
            self.assertNotIn("hidden", output)
            self.assertEqual(operations, ["availability", "submit", "status", "cancel", "describe_window"])
            results = [json.loads(r["result"]["content"][0]["text"]) for r in replies[2:]]
            self.assertEqual([row["status"] for row in results[:3]], ["admitted", "admitted", "stopped"])
            self.assertTrue(replies[-1]["result"]["isError"])
            self.assertEqual(results[-1]["code"], "not_allowed")
            paired = False
            self.assertEqual(json.loads(await self.launch("--status", expected=1))["native"], "unpaired")

    async def test_distinct_hosts_use_separate_private_tokens(self):
        claude_digest = await self.launch("--init", "--host", "claude-code")
        codex_digest = await self.launch("--init", "--host", "codex")
        self.assertNotEqual(claude_digest, codex_digest)
        codex_token = self.home / ".config/canopy/codex-mcp.token"
        self.assertTrue(self.token.exists() and codex_token.exists())
        self.assertEqual(codex_token.stat().st_mode & 0o777, 0o600)
        self.assertEqual(codex_digest, hashlib.sha256(codex_token.read_bytes()).hexdigest())
        self.assertEqual(await self.launch("--init"), claude_digest)
        for bad in ("../escape", "UPPER", "bad/host", ""):
            await self.launch("--init", "--host", bad, expected=2)

        socket = self.home / "Library/Application Support/Canopy/Writer/goals.sock"
        socket.parent.mkdir(parents=True)
        seen_digests = []

        async def owner(reader, writer):
            req = json.loads(await reader.readline())
            seen_digests.append(hashlib.sha256(req["token"].encode()).hexdigest())
            writer.write(json.dumps({"status": "available"}).encode() + b"\n")
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        async with await asyncio.start_unix_server(owner, path=str(socket)):
            self.assertEqual(json.loads(await self.launch("--status", "--host", "claude-code"))["native"], "available")
            self.assertEqual(json.loads(await self.launch("--status", "--host", "codex"))["native"], "available")
        self.assertEqual(seen_digests, [claude_digest, codex_digest])
