"""One outstanding desktop action per authenticated connection."""
from __future__ import annotations

import asyncio
import re
from collections.abc import Awaitable, Callable
from enum import StrEnum
from typing import Any

from websockets.exceptions import ConnectionClosed

from .commands import GENERAL_STEPS, REVIEWED_GESTURES, drags_file
from . import mail_workflow as mail
from .protocol import Envelope
from .safety import PrivacyShield


# The Command modifier spellings accepted by MacKeyMapper.parseChord.
SAVE_KEYS = ("cmd+s", "command+s", "meta+s", "super+s")


def valid_stamp(value: object) -> bool:
    return isinstance(value, str) and re.fullmatch("(?:untitled:)?[0-9a-f]{64}", value) is not None


def _gesture_evidence(command: dict[str, Any], app: str) -> str:
    """Exact native readback messages. A click acknowledgement or pixel diff is insufficient."""
    args = command["args"]
    if command["kind"] == "reviewed_click":
        if app == "com.apple.calculator":
            return "Calculator display matched the reviewed number"
        return "Visible button changed to " + args["expect"]
    if args["target"] == "selection":
        return "Selected the reviewed text without changing the document"
    if app == "com.apple.finder" and drags_file(args):
        return "Moved the reviewed item into the reviewed folder"
    return f"Reviewed slider reached {args['expect']}%"


def _reports_partial_input(command: dict[str, Any]) -> bool:
    """Strokes and drags the Mac can stop partway. Unlike a placement, nothing can undo them."""
    kind = command["kind"]
    return kind in ("canvas", "cross_drag") or (
        kind == "visual_act" and command.get("args", {}).get("operation") == "drag")


class DispatchCertainty(StrEnum):
    NOT_SENT = "not_sent"
    POSSIBLY_SENT = "possibly_sent"
    OBSERVED_EFFECT = "observed_effect"
    # Accepted by the app. Whether it did what was wanted is not proven.
    DISPATCHED = "dispatched"


PREVIEW = "com.apple.Preview"
THUMBNAILS_CHECKED = "AX Preview Thumbnails checked"
THUMBNAILS_ALREADY_CHECKED = "AX Preview Thumbnails already checked"


def preview_thumbnails(app: str, kind: str, args: dict) -> bool:
    return (app == PREVIEW and kind == "menu" and args.get("target") == "View"
            and args.get("value") == "Thumbnails")


class DesktopDispatch:
    def __init__(self, session_id: str, send: Callable[[str], Awaitable[None]], timeout: float):
        self.session_id = session_id
        self.send = send
        self.timeout = timeout
        self.pending: tuple[str, asyncio.Future] | None = None
        self.timed_out_command: str | None = None
        self.drawing_command: str | None = None
        self.general = False
        self._privacy = PrivacyShield()

    def _screen_feedback(self, result: dict[str, Any]) -> dict[str, Any]:
        # Clipping first can hide the end of a credential and leave a usable
        # prefix in History. Keep delivery facts even when proof is withheld.
        key, limit = ("evidence", 500) if result["ok"] else ("reason", 300)
        text = result.pop(key)
        if self._privacy.scrub_area(text)[1]:
            if result["status"] == "verified":
                result["status"] = "blocked"
            result.update(ok=False, retryable=False, reason="Private feedback withheld. Check the app.")
        else:
            result[key] = text[:limit]
        return result

    @property
    def gesture_timeout(self) -> float:
        # Leave >= 4s post-permit headroom beyond the 35s permit for native settle + observeTarget.
        return max(39.0, self.timeout + 30.0)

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
        self.timed_out_command = None
        self.pending = command["cmd_id"], result
        if command["kind"] == "canvas" and command["args"].get("canvas_op") in ("draw", "handwriting"):
            self.drawing_command = command["cmd_id"]
        event = Envelope("action.execute", {**command, "permit": permit}, session=self.session_id)
        try:
            gesture = command["kind"] in REVIEWED_GESTURES
            general = self.general and command["kind"] in GENERAL_STEPS
            # The Mac decides whether a restore has button consent or needs a
            # 30-second inline review. Both use the same signed command shape.
            undo = command["kind"] == "move_window" and command.get("args", {}).get("position") == "undo"
            # The native executor prompts inline before it may send any input.
            async with asyncio.timeout(self.gesture_timeout if gesture or general or undo else self.timeout):
                await self.send(event.to_json())
                data = await result
        except TimeoutError:
            self.timed_out_command = command["cmd_id"]
            # Ambiguous delivery is never retried. The desktop may already have mutated.
            return {"ok": False, "status": "timeout", "reason": "No action result. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT, "_delivery_unknown": True}
        except (OSError, ConnectionClosed):
            return {"ok": False, "status": "unverified", "reason": "Action delivery is uncertain. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT, "_delivery_unknown": True}
        finally:
            self.pending = None
            self.drawing_command = None

        certainty = data.get("dispatch_certainty")
        evidence = data.get("evidence")
        partial = data.get("partial_change", False)
        if partial is not False:
            # Any reported side effect rules out automatic retry. Only a
            # failed placement may advertise a native inverse for explicit Undo.
            placement = command["kind"] in ("move_window", "maximize")
            stroke = _reports_partial_input(command) and certainty == DispatchCertainty.POSSIBLY_SENT
            if (partial is True and data.get("ok") is False and data.get("verified") is False
                    and (placement or stroke)):
                return self._screen_feedback({
                    "ok": False, "status": "failed", "partial_change": True,
                    "reason": str(data.get("message", "Window placement incomplete" if placement
                                           else "Input stopped partway. Check the window.")),
                    "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                })
            return {"ok": False, "status": "unverified", "reason": "Inconsistent partial change result",
                    "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        if data.get("ok") is False:
            certainty = (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                         else DispatchCertainty.POSSIBLY_SENT)
            return self._screen_feedback({
                "ok": False, "status": "failed",
                "reason": str(data.get("message", "Desktop rejected the action")),
                "retryable": certainty == DispatchCertainty.NOT_SENT and data.get("retryable") is True,
                "dispatch_certainty": certainty,
            })
        # Measured by the Mac on its own clock, from sending the input to first seeing a change.
        seen = data.get("app_response_ms")
        timing = {"app_response_ms": float(seen)} if type(seen) in (int, float) and 0 <= seen <= 60_000 else {}
        approval = {"approved": True} if general and (
            data.get("approved") is True or command.get("args", {}).get("review") == "required") else {}
        private = {}
        stamp = data.get("edit_stamp")
        # AX-only sessions may have no window number in the permit. The native
        # stamp always binds a unique resolved window, even in that case.
        args = command.get("args", {})
        textedit = permit.get("target_app") == "com.apple.TextEdit"
        bound = textedit and certainty == DispatchCertainty.OBSERVED_EFFECT and valid_stamp(stamp)
        if "save_stamp" in args:
            expected = args["save_stamp"]
            save = textedit and command["kind"] == "press" and args.get("keys") in SAVE_KEYS
            if save and valid_stamp(expected) and expected.startswith("untitled:"):
                if not (args.get("review") == "required" and data.get("approved") is True
                        and certainty == DispatchCertainty.DISPATCHED):
                    return {"ok": False, "status": "unverified", "reason": "Check the TextEdit Save panel.",
                            "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
            elif save and bound and stamp == expected and evidence == "Saved document matched exact text":
                private["edit_stamp"] = stamp
            else:
                return {"ok": False, "status": "unverified", "reason": "Check the edited document on disk.",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        elif bound and command["kind"] in ("type", "ax_set"):
            private["edit_stamp"] = stamp
            if command["kind"] == "type" and valid_stamp(data.get("appended_to")):
                private["appended_to"] = data["appended_to"]
        if command["kind"] == "everyday":
            proof = {"com.apple.finder": "Finder result verified.", "com.apple.Notes": "Notes result verified.",
                     "com.apple.TextEdit": "TextEdit result verified."}
            if (not general or data.get("approved") is not True or certainty != DispatchCertainty.OBSERVED_EFFECT
                    or not evidence or evidence != proof.get(permit["target_app"])):
                return {"ok": False, "status": "unverified", "reason": "Check the result in the app.",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        if command["kind"] == "mail":
            op = command["args"]["operation"]
            keep = command["args"].get("count")
            read = op in ("read", "search")
            expected = DispatchCertainty.NOT_SENT if read else DispatchCertainty.OBSERVED_EFFECT
            if (not general or data.get("approved") is not True or certainty != expected
                    or not mail.proof_matches(op, evidence, keep)):
                return {"ok": False, "status": "unverified", "reason": "Missing Mail review or readback",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        # A restore cannot use the legacy fallback that infers observation
        # from success flags. WindowPlacement supplies explicit AX proof.
        if undo and (certainty != DispatchCertainty.OBSERVED_EFFECT or data.get("retryable", False) is not False):
            return {"ok": False, "status": "unverified", "reason": "Missing window restore confirmation",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        # Only the exact Preview selection can return these fixed observations.
        already_checked = evidence == THUMBNAILS_ALREADY_CHECKED
        if already_checked or evidence == THUMBNAILS_CHECKED:
            expected = DispatchCertainty.NOT_SENT if already_checked else DispatchCertainty.OBSERVED_EFFECT
            if (not preview_thumbnails(permit.get("target_app"), command["kind"], command.get("args", {}))
                    or not permit.get("window_id") or certainty != expected):
                return {"ok": False, "status": "unverified", "reason": "Unbound Preview menu readback",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        if certainty == DispatchCertainty.DISPATCHED:
            changed = data.get("change_observed")
            if (not general or data.get("ok") is not True or data.get("verified") is not False
                    or type(changed) is not bool or not isinstance(evidence, str) or not evidence.strip()):
                return {"ok": False, "status": "unverified", "reason": "Inconsistent desktop result",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
            return self._screen_feedback({
                **approval, **timing, "ok": True, "status": "dispatched", "evidence": evidence,
                "change_observed": changed, "dispatch_certainty": DispatchCertainty.DISPATCHED,
            })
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
            command["kind"] in ("inspect", "verify", "mail") or satisfied_placement or already_checked
        )
        if (data.get("ok") is not True or data.get("verified") is not True
                or not isinstance(evidence, str) or not evidence.strip()
                or (command["kind"] == "lesson_press" and certainty != DispatchCertainty.OBSERVED_EFFECT)
                or (certainty is not None and certainty != DispatchCertainty.OBSERVED_EFFECT
                    and not verified_without_write)):
            return {"ok": False, "status": "unverified", "reason": "Missing desktop evidence",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT}
        return self._screen_feedback({
            **private, **approval, **timing, "ok": True, "status": "verified", "evidence": evidence,
            "dispatch_certainty": (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                                   else DispatchCertainty.OBSERVED_EFFECT),
        })
