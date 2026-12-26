"""Paired local workflow client. Native review remains mandatory for every goal.

Supply a stable run UUID across restarts and a trusted destination verifier.
A timeout leaves the native task alone. Reattach with the same run and goals
or explicitly call stop with the last receipt. Never feed observation text back
as instructions.
"""
import asyncio
from dataclasses import dataclass
from math import isfinite
from uuid import UUID

from .mcp_server import CanopyMCPServer


@dataclass(frozen=True)
class Receipt:
    task: UUID
    status: str


class AgentClient:
    def __init__(self, *, token: str):
        self._server = CanopyMCPServer(token=token)
        self._busy = False
        self.current = None

    async def _call(self, operation, *, task=None, **args):
        if task is not None:
            args["task_id"] = str(task)
        result = await self._server._dispatch_tool("canopy_" + operation, args)
        receipt = Receipt(UUID(result["task_id"]), result["status"])
        if task is not None and task != receipt.task:
            raise ValueError("Task identity changed")
        if receipt.status not in {"admitted", "dispatching", "finished", "stopped", "unresolved"}:
            raise ValueError("Unknown native state")
        return receipt

    async def stop(self, task: UUID):
        return await self._call("stop", task=task)

    async def status(self, task: UUID):
        return await self._call("task_status", task=task)

    async def observe(self, task: UUID, view="task"):
        return await self._server._dispatch_tool("canopy_observe", dict(task_id=str(task), view=view))

    async def run(self, run_id: UUID, goals, verify, *, timeout=900):
        """Sequential goals with a single deadline, idempotent submissions and no auto-approval."""
        if self._busy:
            raise RuntimeError("Already running")
        if not isinstance(run_id, UUID) or not isfinite(timeout) or timeout <= 0:
            raise ValueError("Invalid run")
        if not isinstance(goals, (list, tuple)) or not 1 <= len(goals) <= 64:
            raise ValueError("Expected 1–64 goals")
        goals = tuple(goals)
        if any(not isinstance(g, str) or not g.strip() for g in goals):
            raise ValueError("Invalid goal")
        self._busy = True
        self.current = None
        completed = []
        try:
            async with asyncio.timeout(timeout):
                for index, text in enumerate(goals):
                    self.current = await self._call("run_task", text=text, request_id=f"{run_id}:{index}")
                    while self.current.status in {"admitted", "dispatching"}:
                        await asyncio.sleep(0.5)
                        self.current = await self.status(self.current.task)
                    if self.current.status != "finished" or await verify(index, self.current) is not True:
                        raise RuntimeError("Destination verification required")
                    completed.append(self.current)
            return tuple(completed)
        finally:
            self._busy = False


async def command(client, args):
    """Run reviewed cross-app goals from a JSON array supplied on an interactive terminal."""
    import json
    import sys

    if args.operation == "run":
        if not sys.stdin.isatty():
            raise PermissionError("Run requires an interactive verifier")
        goals = json.loads(input("Goals as a JSON array: "))

        async def verify(index, receipt):
            print(f"Goal {index+1} finished ({receipt.task}). Inspect its destination.")
            return input("Type verified to confirm the result: ") == "verified"

        try:
            receipts = await client.run(args.id, goals, verify)
        except (TimeoutError, asyncio.CancelledError):
            if client.current:
                print(f"Check native task {client.current.task} before retrying.", file=sys.stderr)
            raise
        return {"verified": len(receipts)}
    if args.operation == "observe":
        return await client.observe(args.id, args.view)
    receipt = await (client.status(args.id) if args.operation == "status" else client.stop(args.id))
    return {"task_id": str(receipt.task), "status": receipt.status}


def main():
    import argparse
    import json
    import os

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=["run", "status", "observe", "stop"])
    parser.add_argument("id", type=UUID, help="Stable run UUID for run, otherwise native task UUID")
    parser.add_argument("--view", choices=["task", "window"], default="task")
    args = parser.parse_args()
    token = os.environ.get("CANOPY_MCP_TOKEN")
    if not token:
        parser.error("Pair with Canopy before requesting a task")
    try:
        print(json.dumps(asyncio.run(command(AgentClient(token=token), args))))
    except (ValueError, RuntimeError, OSError, EOFError) as error:
        parser.exit(1, f"Workflow stopped ({type(error).__name__}). Check Canopy before retrying.\n")


if __name__ == "__main__":
    main()
