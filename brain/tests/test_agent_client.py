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
        args = Namespace(operation="run", id=uuid4(), view=None)
        owner = client._server._read_owner = AsyncMock(return_value=dict(task_id=str(uuid4()), status="finished"))
        with patch("sys.stdin.isatty", return_value=False):
            with self.assertRaises(PermissionError):
                await command(client, args)
        owner.assert_not_awaited()
        with patch("sys.stdin.isatty", return_value=True), patch("builtins.print"), patch(
            "canopy_brain.agent_client.terminal_line", side_effect=['["Arrange", "Edit"]', "no"]
        ):
            with self.assertRaises(RuntimeError):
                await command(client, args)
        self.assertEqual(owner.await_count, 1)

    async def test_pasted_confirmation_cannot_advance_a_canonical_terminal(self):
        import asyncio
        import os
        import pty
        from argparse import Namespace
        from unittest.mock import patch
        from canopy_brain.agent_client import command

        client = AgentClient(token="fixture")
        owner = client._server._read_owner = AsyncMock(return_value=dict(task_id=str(uuid4()), status="finished"))
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        with os.fdopen(slave) as terminal, patch("sys.stdin", terminal), patch("builtins.print"):
            os.write(master, b'["Arrange", "Edit"]\nverified\n')
            with self.assertRaisesRegex(RuntimeError, "verification"):
                await asyncio.wait_for(command(client, Namespace(operation="run", id=uuid4(), view=None)), 2)
        self.assertEqual(owner.await_count, 1)

    async def test_confirmation_is_generated_after_each_goal_and_cannot_be_replayed(self):
        from argparse import Namespace
        from unittest.mock import patch
        from canopy_brain.agent_client import command

        client = AgentClient(token="fixture")
        owner = client._server._read_owner = AsyncMock(side_effect=[
            dict(task_id=str(uuid4()), status="finished") for _ in range(3)])
        counts = []

        def fresh(size):
            counts.append(owner.await_count)
            return f"{len(counts):08x}"

        with patch("sys.stdin.isatty", return_value=True), patch("builtins.print"), patch(
            "canopy_brain.agent_client.secrets.token_hex", side_effect=fresh
        ), patch("canopy_brain.agent_client.terminal_line", side_effect=[
            '["Arrange", "Edit", "Inspect"]', "verified 00000001", "verified 00000001"
        ]) as prompt:
            with self.assertRaisesRegex(RuntimeError, "verification"):
                await command(client, Namespace(operation="run", id=uuid4(), view=None))
        self.assertEqual(counts, [1, 2])
        self.assertEqual(owner.await_count, 2)
        self.assertIn("verified 00000002", prompt.await_args.args[0])

    async def test_same_process_observation_during_dispatch(self):
        from unittest.mock import patch
        client = AgentClient(token="fixture")
        task = uuid4()
        owner = client._server._read_owner = AsyncMock(side_effect=[
            dict(task_id=str(task), status="dispatching"),
            dict(task_id=str(task), observation_version=1, steps=[], result=None),
            dict(task_id=str(task), status="finished")])
        received = []
        with patch("asyncio.sleep", new_callable=AsyncMock):
            await client.run(uuid4(), ["Edit"], AsyncMock(return_value=True),
                             observe_view="task", on_observation=received.append)
        self.assertTrue(received[0]["untrusted"])
        self.assertEqual([c.args[0]["operation"] for c in owner.await_args_list],
                         ["submit", "observe_task", "status"])

    async def test_verification_cannot_overrun_deadline(self):
        import time
        client = AgentClient(token="fixture")
        client._server._read_owner = AsyncMock(return_value=dict(task_id=str(uuid4()), status="finished"))

        async def late(*args):
            time.sleep(0.03)
            return True

        with self.assertRaises(TimeoutError):
            await client.run(uuid4(), ["Edit"], late, timeout=0.01)

    async def test_input_wait_can_be_cancelled(self):
        import asyncio
        import os
        from unittest.mock import patch
        from canopy_brain.agent_client import terminal_line

        read, write = os.pipe()
        with os.fdopen(read) as stream, os.fdopen(write, "w"), patch("sys.stdin", stream), patch("builtins.print"):
            with self.assertRaises(TimeoutError):
                await asyncio.wait_for(terminal_line("verify"), 0.02)
            self.assertFalse(asyncio.get_running_loop().remove_reader(read))
