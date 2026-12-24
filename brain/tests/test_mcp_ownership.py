import asyncio
import json
import unittest
from unittest.mock import AsyncMock, Mock, patch

from canopy_brain.mcp_server import CanopyMCPServer


class TestMCPOwnership(unittest.IsolatedAsyncioTestCase):
    async def test_unpaired_never_reads_or_runs_injected_session(self):
        server = CanopyMCPServer(object(), token="")
        with patch.object(server, "_read_owner", new_callable=AsyncMock) as read_owner:
            listing = await server.handle_request({"id": 1, "method": "tools/list"})
            self.assertEqual(listing["result"]["tools"], [])
            for name in ("canopy_run_task", "canopy_observe", "canopy_stop", "canopy_task_status"):
                response = await server.handle_request({
                    "id": 2, "method": "tools/call", "params": {"name": name},
                })
                self.assertTrue(response["result"]["isError"])
                self.assertEqual(
                    json.loads(response["result"]["content"][0]["text"])["code"], "unpaired",
                )
            read_owner.assert_not_awaited()
            for name in ("canopy_budget", "canopy_set_mode", "canopy_act", "canopy_undo"):
                with self.assertRaisesRegex(ValueError, "This tool is not available"):
                    await server._dispatch_tool(name, {})

    async def test_paired_request_identity_outside_arguments(self):
        server = CanopyMCPServer(token="local")
        with patch.object(server, "_exchange", new_callable=AsyncMock) as send:
            for args in ({"text": "goal"}, {"text": "goal", "request_id": "1", "caller": "other"},
                         {"text": "goal", "request_id": "1", "drive_consent": True}):
                with self.assertRaises(ValueError):
                    await server._dispatch_tool("canopy_run_task", args)
            for name in ("canopy_set_mode", "canopy_approve", "canopy_act"):
                with self.assertRaises(ValueError):
                    await server._dispatch_tool(name, {})
            send.assert_not_called()
            await server._dispatch_tool("canopy_run_task", {"text": "goal", "request_id": "1"})
            send.assert_awaited_once_with({"operation": "submit", "requestID": "1", "text": "goal"})
            await server._dispatch_tool("canopy_task_status", {"task_id": "opaque"})
            send.assert_awaited_with({"operation": "status", "taskID": "opaque"})
            await server._dispatch_tool("canopy_stop", {"task_id": "opaque"})
            send.assert_awaited_with({"operation": "cancel", "taskID": "opaque"})

    async def test_framed_exchange_redacts_response(self):
        reader = asyncio.StreamReader()
        reader.feed_data(b'{"task_id":"opaque","status":"admitted","private":"hidden"}\n')
        writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock())
        server = CanopyMCPServer(token="paired-secret")
        with patch("asyncio.open_unix_connection", return_value=(reader, writer)):
            result = await server._dispatch_tool("canopy_run_task", {"text": "goal", "request_id": "1"})
        self.assertEqual(result, {"task_id": "opaque", "status": "admitted"})
        wire = writer.write.call_args.args[0]
        self.assertTrue(wire.endswith(b"\n"))
        self.assertEqual(json.loads(wire), {"operation": "submit", "token": "paired-secret",
                                           "requestID": "1", "text": "goal"})

    async def test_no_owner_no_fallback(self):
        server = CanopyMCPServer(token="local")
        with patch("asyncio.open_unix_connection", side_effect=ConnectionRefusedError):
            with self.assertRaisesRegex(ValueError, "Native owner unavailable"):
                await server._dispatch_tool("canopy_run_task", {"text": "goal", "request_id": "1"})

    async def test_availability_distinguishes_native_pairing_from_agent_registration(self):
        unpaired = CanopyMCPServer(token="")
        with patch.object(unpaired, "_exchange", new_callable=AsyncMock) as exchange:
            self.assertEqual(await unpaired.availability(),
                             {"native": "unpaired", "external_agent_mcp": "unknown"})
            exchange.assert_not_called()
        server = CanopyMCPServer(token="x" * 32)
        for reply, expected in (
            (b'{"status":"available","private":"hidden"}\n', "available"),
            (b'{"status":"busy"}\n', "busy"),
            (b'{"error":"Unpaired"}\n', "unpaired"),
            (b'{"status":"wrong"}\n', "unavailable"),
        ):
            with self.subTest(expected=expected):
                reader = asyncio.StreamReader()
                reader.feed_data(reply)
                writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock())
                with patch("asyncio.open_unix_connection", return_value=(reader, writer)):
                    self.assertEqual(await server.availability(),
                                     {"native": expected, "external_agent_mcp": "unknown"})
                self.assertEqual(json.loads(writer.write.call_args.args[0])["operation"], "availability")
        with patch("asyncio.open_unix_connection", side_effect=TimeoutError):
            self.assertEqual(await server.availability(),
                             {"native": "unavailable", "external_agent_mcp": "unknown"})
