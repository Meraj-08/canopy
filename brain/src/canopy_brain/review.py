"""One expiring user decision for one editor mutation on one authenticated socket."""
from __future__ import annotations

import asyncio
import secrets
import time
import unicodedata
from dataclasses import dataclass, replace
from typing import TYPE_CHECKING

from .commands import Command, CommandKind
from .protocol import AXElement, Envelope
from .recovery import challenge_visible
from .safety import CONFIRM_ELEMENT_LABELS
from .screen_reading import MAX_ELEMENTS, ROW

if TYPE_CHECKING:
    from .server import BrainSession, TaskRecord


@dataclass
class PendingReview:
    identifier: str
    revision: int
    deadline: float
    response: asyncio.Future

    def resolve(self, event: Envelope) -> bool:
        if self.response.done() or event.data.get("review_id") != self.identifier:
            return False
        self.response.set_result(event.data)
        return True

    def invalidate(self) -> None:
        if not self.response.done():
            self.response.set_result(None)


def editor_for(session: BrainSession, cmd: Command) -> AXElement | None:
    if cmd.kind == CommandKind.TYPE:
        focused = [el for el in session.elements.values() if el.focused]
        editor = focused[0] if len(focused) == 1 else None
    elif cmd.kind == CommandKind.AX_SET:
        editor = session.elements.get(cmd.element_ref)
    else:
        return None
    if (not editor or editor.role not in ("AXTextField", "AXTextArea", "AXComboBox")
            or not editor.enabled or editor.secure or CONFIRM_ELEMENT_LABELS.search(editor.label)):
        return None
    return editor


def matches_snapshot(reply: dict, editor: AXElement, controls: dict[int, AXElement] | None = None) -> bool:
    # No field values travel back to the brain. The native executor compares
    # the old contents and selection locally, immediately before the write.
    elements = reply.get("elements")
    if not isinstance(elements, list) or not 1 <= len(elements) <= MAX_ELEMENTS:
        return False
    refreshed = {}
    for raw in elements:
        if not isinstance(raw, dict):
            return False
        ref = raw.get("ref")
        if (type(ref) is not int or ref in refreshed or not isinstance(raw.get("label"), str)
                or not isinstance(raw.get("role"), str) or not isinstance(raw.get("frame"), list)
                or type(raw.get("ambiguous", False)) is not bool
                or any(type(raw.get(k)) is not bool for k in ("secure", "focused", "enabled"))):
            return False
        if raw["role"] == ROW:
            continue  # Content beside the editor. The Mac compares the field itself.
        refreshed[ref] = AXElement(ref, raw["role"], raw["label"], tuple(raw["frame"]),
                                   raw["enabled"], raw["focused"], raw["secure"],
                                   ambiguous=raw.get("ambiguous", False))
    if challenge_visible(refreshed) or sum(el.focused for el in refreshed.values()) > 1:
        return False
    if controls is not None and refreshed != {
        ref: replace(element, value_preview=None) for ref, element in controls.items() if element.role != ROW
    }:
        return False
    return not editor.ambiguous and refreshed.get(editor.ref) == replace(editor, value_preview=None)


def reviewable_editor(session: BrainSession, cmd: Command, target: str) -> AXElement | None:
    """Check the exact edit before requesting a decision and again before prompting."""
    editor = editor_for(session, cmd)
    value = cmd.args.get("value") if cmd.kind == CommandKind.AX_SET else cmd.args.get("text")
    if (not editor or editor.ambiguous or not isinstance(value, str) or not value or len(value) > 2048
            or session.active_app != target or session.review is not None
            or session.privacy.scrub_area(value)[1] or "[REDACTED" in value
            or any(unicodedata.category(ch) in ("Cc", "Cf") for ch in value + editor.label)):
        return None
    return editor


async def review_edit(session: BrainSession, task: TaskRecord, cmd: Command, target: str,
                      require_generation: bool = False) -> tuple[str, str]:
    """Never issue a permit before approval, never accept replacement command arguments."""
    editor = reviewable_editor(session, cmd, target)
    if editor is None:
        return "blocked", "No safe, unambiguous editor available for review"
    mode = session.mode
    binding = session.current_capture_binding()
    review = PendingReview(secrets.token_hex(16), session.observation_id,
                           time.monotonic() + session.review_timeout,
                           asyncio.get_running_loop().create_future())
    cmd_id = "review-" + review.identifier
    request = Envelope("confirm.request", {
        "review_id": review.identifier, "task_id": task.task_id,
        "target_app": target, "mode": mode.value, "editor_ref": editor.ref,
        "editor_label": editor.label, "editor_role": editor.role,
        "command": cmd.to_wire(cmd_id),
    }, session=session.session_id)
    session.hold_capture("capture_held", invalidate_review=False)
    session.review = review
    task.status = "waiting_confirm"
    try:
        async with asyncio.timeout(session.review_timeout):
            await session.desktop.send(request.to_json())
            reply = await review.response
        if time.monotonic() >= review.deadline:
            return "expired", "Review expired"
        if not reply or session.stopped or session.mode != mode or (
            session.observation_id != review.revision or session.active_app != target
        ):
            return "stale", "Target changed during review"
        if reply.get("approved") is not True:
            return "declined", "Edit declined"
        if (reply.get("target_app") != target or not matches_snapshot(
                reply, editor, session.elements if session.voice_v1 else None)
                or editor_for(session, cmd) != editor or challenge_visible(session.elements)
                or session.has_secure_control()):
            return "stale", "Could not revalidate the reviewed editor"
        for key in ("window_id", "display_id", "display_scale"):
            expected = getattr(binding, key)
            if (expected is not None or key in reply) and (
                type(reply.get(key)) not in (int, float) or reply[key] != expected
            ):
                return "stale", "Reviewed desktop target changed"
        if session.voice_v1 and "command" in reply and reply["command"] != request.data["command"]:
            return "stale", "Reviewed payload changed"
        reply_gen = reply.get("capture_generation")
        if require_generation and reply_gen is None:
            return "stale", "Missing fresh review generation"
        if reply_gen is not None:
            if type(reply_gen) is not int or reply_gen <= session.capture_generation:
                return "stale", "Stale capture generation in review reply"
            # The native generation already includes releasing the hold.
            session.release_capture_hold()
            session.capture_generation = reply_gen
        return "approved", cmd_id
    except TimeoutError:
        return "expired", "Review expired"
    finally:
        session.review = None
        if session.capture_held:
            session.release_capture_hold()
        if task.status == "waiting_confirm":
            task.status = "running"
