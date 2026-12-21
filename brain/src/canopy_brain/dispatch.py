"""One outstanding desktop action per authenticated connection."""
from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
from enum import StrEnum
from typing import Any

from .protocol import Envelope


class DispatchCertainty(StrEnum):
    NOT_SENT = "not_sent"
    POSSIBLY_SENT = "possibly_sent"
    OBSERVED_EFFECT = "observed_effect"


class DesktopDispatch:
    def __init__(self, session_id: str, send: Callable[[str], Awaitable[None]], timeout: float):
        self.session_id = session_id
        self.send = send
        self.timeout = timeout
        self.pending: tuple[str, asyncio.Future] | None = None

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
        event = Envelope("action.execute", {**command, "permit": permit}, session=self.session_id)
        try:
            async with asyncio.timeout(self.timeout):
                await self.send(event.to_json())
                data = await result
        except TimeoutError:
            # Ambiguous delivery is never retried. The desktop may already have mutated.
            return {"ok": False, "status": "timeout", "reason": "No action result. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        finally:
            self.pending = None

        certainty = data.get("dispatch_certainty")
        evidence = data.get("evidence")
        partial = data.get("partial_change", False)
        if partial is not False:
            # Any reported side effect rules out automatic retry. Only a
            # failed placement may advertise a native inverse for explicit Undo.
            if (partial is True and data.get("ok") is False and data.get("verified") is False
                    and command["kind"] in ("move_window", "maximize")):
                return {"ok": False, "status": "failed", "partial_change": True,
                        "reason": str(data.get("message", "Window placement incomplete"))[:300],
                        "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
            return {"ok": False, "status": "unverified", "reason": "Inconsistent partial change result",
                    "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        if data.get("ok") is False:
            certainty = (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                         else DispatchCertainty.POSSIBLY_SENT)
            return {"ok": False, "status": "failed",
                    "reason": str(data.get("message", "Desktop rejected the action"))[:300],
                    "retryable": certainty == DispatchCertainty.NOT_SENT and data.get("retryable") is True,
                    "dispatch_certainty": certainty}
        if (data.get("ok") is not True or data.get("verified") is not True
                or not isinstance(evidence, str) or not evidence.strip()
                or (command["kind"] == "lesson_press" and certainty != DispatchCertainty.OBSERVED_EFFECT)
                or (certainty is not None and certainty != DispatchCertainty.OBSERVED_EFFECT
                    and not (certainty == DispatchCertainty.NOT_SENT and command["kind"] in ("inspect", "verify")))):
            return {"ok": False, "status": "unverified", "reason": "Missing desktop evidence",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        return {"ok": True, "status": "verified", "evidence": evidence[:500],
                "dispatch_certainty": (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                                       else DispatchCertainty.OBSERVED_EFFECT)}
