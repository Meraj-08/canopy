"""One local, observation-driven Photoshop lesson per authenticated connection."""
from __future__ import annotations

import asyncio
import re
import time
import uuid
from dataclasses import dataclass, field

from .commands import Command, CommandKind
from .protocol import AXElement, ExecutionMode
from .recovery import challenge_visible
from .review import PendingReview

APP = "com.adobe.Photoshop"
LABELS = ("Properties", "Quick Actions", "Remove Background", "Background Removed")
STEPS = ("properties", "quick_actions", "remove_background", "completed")
GUIDE = (
    "Open Properties in Photoshop. I’ll wait for Quick Actions to appear.",
    "Expand Quick Actions in Properties. I’ll wait for Remove Background.",
    "Choose Remove Background. I’ll check for the result before moving on.",
    "Photoshop shows that the background was removed.",
)
TEACH = re.compile(r"teach me how to remove (?:the )?background in photoshop", re.I)
HANDOFF = re.compile(r"actually,? you do it", re.I)


def request(text: str) -> str | None:
    clean = re.sub(r"^(?:pip|canopy)[,.:! ]+", "", " ".join(text.split()), flags=re.I).rstrip(".!?")
    if TEACH.fullmatch(clean):
        return "teach"
    if HANDOFF.fullmatch(clean):
        return "handoff"
    return None


class Unverified(Exception):
    pass


@dataclass(frozen=True)
class Observation:
    scope: str
    document: str
    window: int
    step: int
    control: AXElement

    @classmethod
    def read(cls, session):
        scope, window = session.scope_id, session.observed_window_id
        if (not session.lesson_document or session.stopped or session.active_app != APP or session.target_app not in (None, APP)
                or session.omission_reason or session.scan_status != "complete" or session.transient_layer or not scope
                or type(window) is not int or window <= 0 or session.capture_generation <= 0
                or session.observation_invalidated.is_set() or session.is_visual_turn_blocked()
                or session.has_secure_control() or challenge_visible(session.elements)):
            raise Unverified
        try:
            if not uuid.UUID(scope).int:
                raise Unverified
        except ValueError:
            raise Unverified from None
        visible = {}
        for el in session.elements.values():
            if el.label not in LABELS:
                continue
            index = LABELS.index(el.label)
            role = "AXStaticText" if index == 3 else "AXButton"
            if (index in visible or el.ambiguous or el.enabled != (index != 3) or el.role != role
                    or el.frame[2] <= 0 or el.frame[3] <= 0):
                raise Unverified
            visible[index] = el
        if not visible or (3 in visible and (2 in visible or not session.lesson_status_verified)):
            raise Unverified
        step = max(visible)
        return cls(scope, session.lesson_document, window, step, visible[step])


@dataclass
class Lesson:
    id: str = field(default_factory=lambda: str(uuid.uuid4()))
    current: Observation | None = None
    generation: int = 0
    attempted: set[int] = field(default_factory=set)

    def observe(self, session) -> Observation:
        fresh = Observation.read(session)
        old = self.current
        if old and (old.scope != fresh.scope or old.window != fresh.window
                    or old.document != fresh.document or fresh.step not in (old.step, old.step + 1)):
            raise Unverified
        if fresh.step == 3 and (not old or old.step != 2):
            raise Unverified
        self.current = fresh
        return fresh

    def state(self, reason=None):
        step = self.current.step if self.current else 0
        task = dict(lesson_id=self.id, step=STEPS[step],
                    status="blocked" if reason else "completed" if step == 3 else "waiting_user",
                    summary=reason or GUIDE[step])
        if self.current and not reason and step != 3:
            task["ref"] = self.current.control.ref
        return {"route": "lesson", "task": task}

    async def turn(self, session, intent, observe, emit):
        try:
            while True:
                if not await observe(False):
                    raise Unverified
                if intent != "handoff":
                    self.observe(session)
                    return self.state()
                fresh = Observation.read(session)
                if not self.current or fresh != self.current or fresh.step == 3:
                    raise Unverified
                if session.mode in (ExecutionMode.GUIDE, ExecutionMode.DRY_RUN):
                    outcome = self.state("Switch to Drive and review this step before I can press it.")
                    outcome["task"]["switch_required"] = True
                    return outcome
                if (session.mode != ExecutionMode.DRIVE or not session.safety.drive_consent
                        or not session.review_enabled or session.review or session.pending_effect
                        or fresh.step in self.attempted):
                    return self.state("I need Drive permission and an unused, reviewable step.")
                if not await self.press(session, fresh, observe, emit):
                    return self.state("I stopped. You can continue the lesson.")
                if self.observe(session).step != fresh.step + 1:
                    raise Unverified
                if self.current.step == 3:
                    return self.state()
        except (Unverified, TimeoutError):
            return self.state("I can’t verify the current Photoshop step. Check the same window before continuing.")

    async def press(self, session, fresh, observe, emit):
        review = PendingReview(uuid.uuid4().hex, session.observation_id,
                               time.monotonic() + session.review_timeout,
                               asyncio.get_running_loop().create_future())
        command_id = "review-" + review.identifier
        cmd = Command(CommandKind.LESSON_PRESS, f"lesson_press #{fresh.control.ref}", {
            "target": fresh.control.label, "expect": LABELS[fresh.step + 1], "value": review.identifier,
        }, fresh.control.ref)
        generation = session.capture_generation
        session.review = review
        try:
            async with asyncio.timeout(session.review_timeout):
                await emit("lesson.approval", dict(
                    review_id=review.identifier, lesson_id=self.id, command=cmd.to_wire(command_id),
                    target_app=APP, window_id=fresh.window, scope_id=fresh.scope,
                    lesson_document_id=fresh.document, label=fresh.control.label))
                reply = await review.response
        finally:
            session.review = None
        if (not reply or reply.get("approved") is not True
                or set(reply) != {"approved", "review_id"}):
            return False
        if (session.observation_id != review.revision or session.observation_invalidated.is_set()
                or not await observe(True) or session.capture_generation <= generation
                or Observation.read(session) != fresh or time.monotonic() >= review.deadline):
            raise Unverified
        # Reserve before awaiting dispatch. Cancellation and lost receipts never retry.
        self.attempted.add(fresh.step)
        revision = session.observation_id
        result = await session.process_command(cmd, lesson_review=review)
        if result.get("status") != "verified" or session.observation_id != revision + 1:
            raise Unverified
        return True
