"""One outstanding desktop action per authenticated connection."""
from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
from enum import StrEnum
from typing import Any

from websockets.exceptions import ConnectionClosed

from .commands import GENERAL_STEPS, REVIEWED_GESTURES
from .protocol import Envelope


def _gesture_evidence(command: dict[str, Any], app: str) -> str:
    """Exact native readback messages. A click acknowledgement or pixel diff is insufficient."""
    args = command["args"]
    if command["kind"] == "reviewed_click":
        if app == "com.apple.calculator":
            return "Calculator display matched the reviewed number"
        return "Visible button changed to " + args["expect"]
    if args["target"] == "selection":
        return "Selected the reviewed text without changing the document"
    return f"Reviewed slider reached {args['expect']}%"


class DispatchCertainty(StrEnum):
    NOT_SENT = "not_sent"
    POSSIBLY_SENT = "possibly_sent"
    OBSERVED_EFFECT = "observed_effect"
    # Accepted by the app. Whether it did what was wanted is not proven.
    DISPATCHED = "dispatched"


def _open_reply(data: dict, requested: str) -> dict | None:
    """Validate the native resolution independently of the foreground snapshot."""
    reply = data["open"]
    if not isinstance(reply, dict) or reply.get("requested") != requested:
        return None
    state = reply.get("state")
    bundle = reply.get("bundle_id")
    front = reply.get("came_forward")
    choices = reply.get("candidates", [])
    if not isinstance(choices, list) or len(choices) > 5 or any(
            not isinstance(name, str) or not name.strip() or len(name) > 512 or not name.isprintable()
            for name in choices):
        return None
    if state in ("ambiguous", "not_found"):
        if (bundle is not None or (front is not None and front is not False)
                or data.get("dispatch_certainty") != DispatchCertainty.NOT_SENT
                or data.get("verified") is not False or (state == "not_found" and choices)):
            return None
        # The Mac already has the choices. Never echo them into task data.
        return dict(requested=requested, state=state)
    if (state not in ("opened", "already_open") or choices or front is not True
            or not isinstance(bundle, str) or not bundle or len(bundle) > 255
            or not all(c.isascii() and (c.isalnum() or c in ".-") for c in bundle)
            or data.get("dispatch_certainty") != DispatchCertainty.OBSERVED_EFFECT):
        return None
    return dict(requested=requested, state=state, bundle_id=bundle, came_forward=True)


class DesktopDispatch:
    def __init__(self, session_id: str, send: Callable[[str], Awaitable[None]], timeout: float):
        self.session_id = session_id
        self.send = send
        self.timeout = timeout
        self.pending: tuple[str, asyncio.Future] | None = None
        self.general = False

    @property
    def gesture_timeout(self) -> float:
        # Keep even a short custom dispatch timeout beyond the 35s permit.
        return max(36.0, self.timeout + 30.0)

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
            gesture = command["kind"] in REVIEWED_GESTURES
            general = self.general and command["kind"] in GENERAL_STEPS
            # The native executor prompts inline before it may send any input.
            async with asyncio.timeout(self.gesture_timeout if gesture or general else self.timeout):
                await self.send(event.to_json())
                data = await result
        except TimeoutError:
            # Ambiguous delivery is never retried. The desktop may already have mutated.
            return {"ok": False, "status": "timeout", "reason": "No action result. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT, "_delivery_unknown": True}
        except (OSError, ConnectionClosed):
            return {"ok": False, "status": "unverified", "reason": "Action delivery is uncertain. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT, "_delivery_unknown": True}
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
        launch = {}
        if command["kind"] == "open" and "open" in data:
            reply = _open_reply(data, command["args"]["target"])
            if reply is None:
                return {"ok": False, "status": "unverified", "reason": "Invalid application receipt",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
            if reply["state"] in ("not_found", "ambiguous"):
                reason = (f"I can't find an app called {reply['requested']} on this Mac."
                          if reply["state"] == "not_found" else "Which app did you mean? Use its full name.")
                return {"ok": False, "status": "response", "reason": reason, "open": reply,
                        "dispatch_certainty": DispatchCertainty.NOT_SENT}
            launch = {"open": reply}
        if data.get("ok") is False:
            certainty = (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                         else DispatchCertainty.POSSIBLY_SENT)
            return {"ok": False, "status": "failed",
                    "reason": str(data.get("message", "Desktop rejected the action"))[:300],
                    "retryable": certainty == DispatchCertainty.NOT_SENT and data.get("retryable") is True,
                    "dispatch_certainty": certainty}
        approval = {"approved": True} if general and (
            data.get("approved") is True or command.get("args", {}).get("review") == "required") else {}
        if certainty == DispatchCertainty.DISPATCHED:
            changed = data.get("change_observed")
            if (not general or data.get("ok") is not True or data.get("verified") is not False
                    or type(changed) is not bool or not isinstance(evidence, str) or not evidence.strip()):
                return {"ok": False, "status": "unverified", "reason": "Inconsistent desktop result",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
            return {**approval, "ok": True, "status": "dispatched", "evidence": evidence[:500],
                    "change_observed": changed, "dispatch_certainty": DispatchCertainty.DISPATCHED}
        if gesture and (certainty != DispatchCertainty.OBSERVED_EFFECT
                        or evidence != _gesture_evidence(command, permit["target_app"])):
            return {"ok": False, "status": "unverified", "reason": "Missing reviewed gesture readback",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        satisfied_placement = (
            command["kind"] in ("move_window", "maximize")
            and command.get("args", {}).get("position") != "undo"
            and evidence == "AX placement already matched"
        )
        verified_without_write = certainty == DispatchCertainty.NOT_SENT and (
            command["kind"] in ("inspect", "verify") or satisfied_placement
        )
        if (data.get("ok") is not True or data.get("verified") is not True
                or not isinstance(evidence, str) or not evidence.strip()
                or (command["kind"] == "lesson_press" and certainty != DispatchCertainty.OBSERVED_EFFECT)
                or (certainty is not None and certainty != DispatchCertainty.OBSERVED_EFFECT
                    and not verified_without_write)):
            return {"ok": False, "status": "unverified", "reason": "Missing desktop evidence",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        return {**approval, **launch, "ok": True, "status": "verified", "evidence": evidence[:500],
                "dispatch_certainty": (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                                       else DispatchCertainty.OBSERVED_EFFECT)}
