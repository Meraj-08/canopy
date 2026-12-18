"""One outstanding desktop action per authenticated connection."""
from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
from typing import Any

from .protocol import Envelope


class DesktopDispatch:
    def __init__(self, session_id: str, send: Callable[[str], Awaitable[None]], timeout: float):
        self.session_id = session_id
        self.send = send
        self.timeout = timeout
        self.pending: tuple[str, asyncio.Future] | None = None
        # Unlike pending, this survives cleanup if send or the result wait fails.
        # A negative acknowledgement (including a partial change) is still a reply.
        self.unacknowledged: str | None = None

    def receive(self, event: Envelope) -> bool:
        if event.session != self.session_id or not self.pending:
            return False
        expected, future = self.pending
        if future.done() or event.data.get("cmd_id") != expected:
            return False
        future.set_result(event.data)
        return True

    async def execute(self, command: dict[str, Any], permit: dict[str, Any]) -> dict[str, Any]:
        if self.pending is not None:
            raise RuntimeError("dispatch already in flight")
        result = asyncio.get_running_loop().create_future()
        self.pending = command["cmd_id"], result
        self.unacknowledged = command["cmd_id"]
        event = Envelope("action.execute", {**command, "permit": permit}, session=self.session_id)
        try:
            async with asyncio.timeout(self.timeout):
                await self.send(event.to_json())
                data = await result
                self.unacknowledged = None
        except TimeoutError:
            # Ambiguous delivery is never retried. The desktop may already have mutated.
            return {"ok": False, "status": "timeout", "reason": "No action result. Check the desktop."}
        finally:
            self.pending = None

        evidence = data.get("evidence")
        partial = data.get("partial_change", False)
        if partial is not False:
            # Any reported side effect rules out automatic retry. Only a
            # failed placement may advertise a native inverse for explicit Undo.
            if (partial is True and data.get("ok") is False and data.get("verified") is False
                    and command["kind"] in ("move_window", "maximize")):
                return {"ok": False, "status": "failed", "partial_change": True,
                        "reason": str(data.get("message", "Window placement incomplete"))[:300],
                        "retryable": False}
            return {"ok": False, "status": "unverified", "reason": "Inconsistent partial change result",
                    "retryable": False}
        if data.get("ok") is False:
            return {"ok": False, "status": "failed",
                    "reason": str(data.get("message", "Desktop rejected the action"))[:300],
                    "retryable": data.get("retryable") is True}
        if (data.get("ok") is not True or data.get("verified") is not True
                or not isinstance(evidence, str) or not evidence.strip()):
            return {"ok": False, "status": "unverified", "reason": "Missing desktop evidence"}
        verified = {"ok": True, "status": "verified", "evidence": evidence[:500]}
        # Only structured facts from this command's authenticated result.
        if command["kind"] == "type" and data.get("edit_effect") in ("append", "insert", "replace_selection"):
            verified["edit_effect"] = data["edit_effect"]
        windows = data.get("windows")
        if isinstance(windows, dict) and len(windows) <= 10:
            verified["_windows"] = {
                app: facts for app, facts in windows.items()
                if isinstance(facts, list) and 2 <= len(facts) <= 12
                and all(isinstance(f, str) and 0 < len(f) <= 100 for f in facts)
            }
        return verified
