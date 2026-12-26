import unittest
from unittest.mock import AsyncMock
from uuid import uuid4

from canopy_brain.agent_client import AgentClient


class ClientTests(unittest.IsolatedAsyncioTestCase):
    async def test_resume_reuses_request_and_requires_readback(self):
        client = AgentClient(token="fixture")
        run = uuid4()
        tasks = [dict(task_id=str(uuid4()), status="finished") for _ in range(2)]
        owner = client._server._read_owner = AsyncMock(side_effect=[tasks[0], *tasks])
        goals = ["Arrange poster", "Review title"]
        with self.assertRaises(RuntimeError):
            await client.run(run, goals, AsyncMock(return_value=False))
        self.assertEqual(owner.await_count, 1)
        receipts = await client.run(run, goals, AsyncMock(return_value=True))
        self.assertEqual(len(receipts), 2)
        first, retry, second = owner.await_args_list
        self.assertEqual(first, retry)
        self.assertNotEqual(first.args[0]["requestID"], second.args[0]["requestID"])

    async def test_mismatch_and_unresolved_never_advance(self):
        client = AgentClient(token="fixture")
        verify = AsyncMock()
        client._server._read_owner = AsyncMock(return_value=dict(task_id=str(uuid4()), status="unresolved"))
        with self.assertRaises(RuntimeError):
            await client.run(uuid4(), ["a", "b"], verify)
        verify.assert_not_awaited()
        with self.assertRaises(ValueError):
            await client.status(uuid4())

    async def test_timeout_can_stop_owned_task(self):
        client = AgentClient(token="fixture")
        task = str(uuid4())
        owner = client._server._read_owner = AsyncMock(side_effect=[
            dict(task_id=task, status="admitted"), dict(task_id=task, status="stopped")])
        with self.assertRaises(TimeoutError):
            await client.run(uuid4(), ["a"], AsyncMock(), timeout=0.01)
        self.assertEqual((await client.stop(client.current.task)).status, "stopped")
        owner.assert_awaited_with(dict(operation="cancel", taskID=task))

    async def test_terminal_verification_gates_next_goal(self):
        from argparse import Namespace
        from unittest.mock import patch
        from canopy_brain.agent_client import command

        client = AgentClient(token="fixture")
        args = Namespace(operation="run", id=uuid4())
        owner = client._server._read_owner = AsyncMock(return_value=dict(task_id=str(uuid4()), status="finished"))
        with patch("sys.stdin.isatty", return_value=False):
            with self.assertRaises(PermissionError):
                await command(client, args)
        owner.assert_not_awaited()
        with patch("sys.stdin.isatty", return_value=True), patch("builtins.print"), patch(
            "builtins.input", side_effect=['["Arrange", "Edit"]', "no"]
        ):
            with self.assertRaises(RuntimeError):
                await command(client, args)
        self.assertEqual(owner.await_count, 1)
