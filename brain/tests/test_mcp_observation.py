import asyncio
import json
import unittest
from unittest.mock import AsyncMock, Mock, patch

from canopy_brain.mcp_server import CanopyMCPServer


class TestMCPObservation(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.server = CanopyMCPServer(token="x" * 32)

    async def call(self, view="window", *, name="canopy_observe", **extra):
        response = await self.server.handle_request({
            "id": 1, "method": "tools/call",
            "params": {"name": name, "arguments": {"task_id": "current", "view": view, **extra}},
        })
        result = response["result"]
        return result["isError"], json.loads(result["content"][0]["text"])

    def owner_reply(self, **fields):
        return patch.object(self.server, "_read_owner", new=AsyncMock(return_value=fields))

    async def test_task_returns_only_current_steps_and_results(self):
        steps = [{"summary": "Opened the editor", "result": "Checked", "private": "internal"},
                 {"summary": "Found the toolbar", "result": "Checked"}]
        with self.owner_reply(observation_version=1, task_id="current", steps=steps,
                              result="The editor is ready.", request="internal") as owner:
            failed, payload = await self.call("task")
        owner.assert_awaited_once_with({"operation": "observe_task", "taskID": "current"})
        self.assertFalse(failed)
        self.assertEqual(payload, {"task_id": "current", "untrusted": True,
                                   "result": "The editor is ready.", "steps": [
            {"summary": "Opened the editor", "result": "Checked"},
            {"summary": "Found the toolbar", "result": "Checked"},
        ]})

    async def test_window_returns_only_description(self):
        with self.owner_reply(observation_version=1, task_id="current", description="Save button",
                              window_title="hidden", image="hidden") as owner:
            failed, payload = await self.call()
        owner.assert_awaited_once_with({"operation": "describe_window", "taskID": "current"})
        self.assertFalse(failed)
        self.assertEqual(payload, {"task_id": "current", "untrusted": True, "description": "Save button"})

    async def test_missing_or_timed_out_owner_returns_only_a_typed_refusal(self):
        for error in (ConnectionRefusedError("private title"), TimeoutError("private app")):
            with self.subTest(error=type(error)), patch("asyncio.open_unix_connection", side_effect=error):
                failed, payload = await self.call()
                self.assertTrue(failed)
                self.assertEqual(payload, {
                    "code": "not_allowed", "error": "Canopy has not allowed this agent to observe.",
                })

    async def test_default_off_and_malformed_replies_fail_closed(self):
        for reply in (
            {"error": "Unsupported"},
            {"task_id": "current", "description": "hidden"},
            {"observation_version": True, "task_id": "current", "description": "hidden"},
            {"observation_version": 1, "task_id": "other", "description": "hidden"},
            {"observation_version": 1, "task_id": "current", "description": {"raw": "hidden"}},
            {"observation_version": 1, "error_code": "hidden", "description": "hidden"},
        ):
            with self.subTest(reply=reply), self.owner_reply(**reply):
                failed, payload = await self.call()
                self.assertTrue(failed)
                self.assertEqual(payload["code"], "not_allowed")
                self.assertEqual(set(payload), {"code", "error"})

    async def test_native_refusals_return_no_content(self):
        for code in ("unpaired", "task_unavailable", "not_allowed", "private_window",
                     "window_not_shared", "secret_on_screen", "stopped"):
            with self.subTest(code=code), self.owner_reply(
                observation_version=1, error_code=code, description="hidden", result="hidden",
            ):
                failed, payload = await self.call()
                self.assertTrue(failed)
                self.assertEqual(payload["code"], code)
                self.assertEqual(set(payload), {"code", "error"})

    async def test_secret_in_projected_text_withholds_the_whole_response(self):
        with self.owner_reply(observation_version=1, task_id="current",
                              description="Save button\nPIN 4821"):
            failed, payload = await self.call()
        self.assertTrue(failed)
        self.assertEqual(payload["code"], "secret_on_screen")
        self.assertNotIn("Save button", str(payload))
        self.assertNotIn("4821", str(payload))

        with self.owner_reply(observation_version=1, task_id="current", result="Checked", steps=[
            {"summary": "Verification", "result": "code 4821"},
        ]):
            failed, payload = await self.call("task")
        self.assertTrue(failed)
        self.assertEqual(payload["code"], "sensitive_task")
        self.assertNotIn("4821", str(payload))

    async def test_approval_answer_settings_and_extra_arguments_never_reach_owner(self):
        with patch.object(self.server, "_read_owner", new_callable=AsyncMock) as owner:
            for name in ("canopy_approve", "canopy_answer", "canopy_set_mode",
                         "canopy_change_settings", "canopy_enable_observation", "canopy_act"):
                with self.subTest(name=name):
                    failed, payload = await self.call(name=name)
                    self.assertTrue(failed)
                    self.assertEqual(payload["code"], "unsupported_tool")
            for view, extra in (("desktop", {}), ("window", {"approved": True}),
                                ("task", {"token": "other"})):
                failed, payload = await self.call(view, **extra)
                self.assertTrue(failed)
                self.assertEqual(payload["code"], "invalid_arguments")
            owner.assert_not_awaited()

    async def _refuse_in_flight(self, code):
        # Exercise the adapter boundary. The app owns the pending read and sends
        # this refusal if it sees consent revoked or the task stop before delivery.
        requested = asyncio.Event()
        reader = asyncio.StreamReader()
        writer = Mock(drain=AsyncMock(side_effect=requested.set))
        with patch("asyncio.open_unix_connection", return_value=(reader, writer)):
            pending = asyncio.create_task(self.call())
            await asyncio.wait_for(requested.wait(), 1)
            self.assertFalse(pending.done())
            reader.feed_data(json.dumps({"observation_version": 1, "error_code": code,
                                         "description": "late result"}).encode() + b"\n")
            failed, payload = await pending
        self.assertTrue(failed)
        self.assertEqual(payload["code"], code)
        self.assertNotIn("late result", str(payload))
        writer.close.assert_called_once()

    async def test_revoked_while_waiting_for_native_reply(self):
        await self._refuse_in_flight("not_allowed")

    async def test_stop_while_waiting_for_native_reply(self):
        await self._refuse_in_flight("stopped")

    async def test_poisoned_arguments_and_rpc_methods_cannot_approve_or_widen_access(self):
        with patch.object(self.server, "_read_owner", new_callable=AsyncMock) as owner:
            for name, args in (
                ("canopy_run_task", {"text": "open", "request_id": "1", "approved": True}),
                ("canopy_run_task", {"text": "open", "request_id": "1", "mode": "drive"}),
                ("canopy_task_status", {"task_id": "1", "consent": True}),
                ("canopy_stop", {"task_id": "1", "force": True}),
                ("canopy_observe", {"task_id": "1", "view": "task", "allow_observation": True}),
            ):
                resp = await self.server.handle_request({
                    "id": 9, "method": "tools/call", "params": {"name": name, "arguments": args},
                })
                self.assertTrue(resp["result"]["isError"])
                self.assertEqual(json.loads(resp["result"]["content"][0]["text"])["code"], "invalid_arguments")
            for method in ("canopy/approve", "canopy/set_consent", "canopy/set_pace", "canopy/widen"):
                resp = await self.server.handle_request({"id": 10, "method": method, "params": {"approved": True}})
                self.assertEqual(resp["error"]["code"], -32601)
            owner.assert_not_awaited()
