"""One local, observation-driven lesson per authenticated connection."""
from __future__ import annotations

import asyncio
import re
import time
import uuid
from dataclasses import dataclass, field

from . import adaptive, manual_lessons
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
ACTIVE_HANDOFF = re.compile(
    r"(?:(?:actually|okay|ok)[, ]+|please )?"
    r"(?:(?:you )?do (?:it|this(?: step)?)(?: for me)?|(?:you )?take over|go ahead and do (?:it|this))",
    re.I,
)


def is_handoff(text: str, *, active: bool = False) -> bool:
    raw = text.strip()
    if not raw or raw.endswith("?"):
        return False
    clean = adaptive.clean(raw)
    if active:
        return bool(ACTIVE_HANDOFF.fullmatch(clean))
    return bool(HANDOFF.fullmatch(clean))


def request(text: str, *, active: bool = False) -> str | None:
    clean = adaptive.clean(text)
    if adaptive.PREFIX.match(clean):
        return "teach"
    if clean.lower() in ("pause lesson", "pause the lesson", "resume lesson", "resume the lesson"):
        return clean.split()[0].lower()
    if is_handoff(text, active=active):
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
    generation: int = 0

    @classmethod
    def read(cls, session, goal=None):
        app = goal.app if goal else APP
        scope, window = session.scope_id, session.observed_window_id
        if (not session.lesson_document or session.stopped or session.active_app != app or session.target_app not in (None, app)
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
        if isinstance(goal, manual_lessons.Pack):
            try:
                step, control = goal.read(session.elements.values())
            except ValueError:
                raise Unverified from None
            return cls(scope, session.lesson_document, window, step, control, session.capture_generation)
        if goal:
            pending = []
            for target, inverse in goal.pairs:
                matches = [el for el in session.elements.values() if el.label in (target, inverse)]
                if len(matches) != 1:
                    raise Unverified
                control = matches[0]
                if (control.role != "AXButton" or control.ambiguous or not control.enabled or control.secure
                        or control.frame[2] <= 0 or control.frame[3] <= 0):
                    raise Unverified
                if control.label == target:
                    pending.append(control)
            # Recompute the entire goal. A user may have skipped ahead or
            # reversed an earlier change without clicking the highlighted cue.
            return cls(scope, session.lesson_document, window, 0 if pending else 3,
                       pending[0] if pending else control)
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
    goal: adaptive.Goal | manual_lessons.Pack | None = None
    id: str = field(default_factory=lambda: str(uuid.uuid4()))
    current: Observation | None = None
    generation: int = 0
    paused: bool = False
    attempted: set[int] = field(default_factory=set)

    @property
    def app(self):
        return self.goal.app if self.goal else APP

    @property
    def workflow(self):
        return self.goal.workflow if self.goal else "photoshop"

    def observe(self, session, *, resuming=False, after_press=False) -> Observation:
        fresh = Observation.read(session, self.goal)
        old = self.current
        if old and (old.scope != fresh.scope or old.window != fresh.window or old.document != fresh.document):
            raise Unverified
        if isinstance(self.goal, manual_lessons.Pack):
            if (after_press or (old and fresh.generation <= old.generation)
                    or (fresh.step == 3 and (resuming or not old or not self.goal.advances(old.step, fresh.step)))):
                raise Unverified
            if old and not resuming and fresh.step != old.step and not self.goal.advances(old.step, fresh.step):
                raise Unverified
            if old and self.goal.workflow == "form_field" and (
                old.control.ref != fresh.control.ref or old.control.label != fresh.control.label
                or old.control.frame != fresh.control.frame
            ):
                raise Unverified
            self.current = fresh
            return fresh
        if after_press and (not old or fresh.step != (3 if self.goal else old.step + 1)):
            raise Unverified
        if fresh.step == 3 and (resuming or not old or old.step != (0 if self.goal else 2)):
            raise Unverified
        self.current = fresh
        return fresh

    def state(self, reason=None, code="unverified"):
        step = self.current.step if self.current else 0
        complete = step == 3
        if isinstance(self.goal, manual_lessons.Pack):
            key = "completed" if complete else "adaptive"
            cue = self.goal.cue(step)
        elif self.goal:
            key = "completed" if complete else "adaptive"
            if complete:
                cue = "I see " + " and ".join(pair[1] for pair in self.goal.pairs) + " now."
            elif self.current:
                cue = f"Click {self.current.control.label}. I’ll check the controls again."
            else:
                cue = "I need a fresh view of the controls."
        else:
            cue, key = GUIDE[step], STEPS[step]
        task = dict(lesson_id=self.id, step=key, workflow=self.workflow,
                    status="blocked" if reason else "completed" if complete else "waiting_user",
                    summary=reason or cue)
        if reason:
            task["reason"] = code
        elif self.current and not complete:
            task["ref"] = self.current.control.ref
        return {"route": "lesson", "task": task}

    def control(self, intent, session):
        """Local controls never start a turn or request another capture."""
        if intent == "resume" and not self.paused:
            return self.state("The lesson is not paused.", "unavailable")
        if self.paused and intent != "resume":
            return self.state("Resume the lesson first.", "unavailable")
        if intent == "pause":
            self.paused = True
            outcome = self.state()
            outcome["task"].pop("ref", None)
            outcome["task"].update(status="paused", summary="Lesson paused.")
            return outcome
        if isinstance(self.goal, manual_lessons.Pack) and intent == "handoff":
            return self.state("Continue this lesson manually.", "unavailable")
        if self.goal and intent == "handoff":
            if len(self.goal.pairs) != 1:
                return self.state("This lesson supports manual guidance only.", "unavailable")
            if (session.mode != ExecutionMode.DRIVE or session.target_app != self.app
                    or not session.safety.drive_consent or not session.review_enabled):
                return self.state("Start a lesson in this app in Act before handing over.", "unavailable")
        return None

    async def turn(self, session, intent, observe, emit):
        if isinstance(self.goal, manual_lessons.Pack) and intent == "handoff":
            return self.state("Continue this lesson manually.", "unavailable")
        try:
            while True:
                if not await observe(False):
                    raise Unverified
                if intent != "handoff":
                    self.observe(session, resuming=self.paused)
                    self.paused = False
                    return self.state()
                fresh = Observation.read(session, self.goal)
                if not self.current or fresh != self.current or fresh.step == 3:
                    raise Unverified
                if self.goal and (session.mode != ExecutionMode.DRIVE or session.target_app != self.app):
                    return self.state("Start a lesson in this app in Act before handing over.", "unavailable")
                if session.mode in (ExecutionMode.GUIDE, ExecutionMode.DRY_RUN):
                    outcome = self.state("Switch to Act and review this step before I can press it.")
                    outcome["task"]["switch_required"] = True
                    return outcome
                if (session.mode != ExecutionMode.DRIVE or not session.safety.drive_consent
                        or not session.review_enabled or session.review or session.pending_effect
                        or fresh.step in self.attempted):
                    return self.state("I need your OK to use your pointer and keyboard, and a step you can review.")
                if not await self.press(session, fresh, observe, emit):
                    return self.state("I stopped. You can continue the lesson.")
                if self.observe(session, after_press=True).step == 3:
                    return self.state()
        except (Unverified, TimeoutError):
            return self.state("I can’t verify the current step. Check the same window before continuing.")

    async def press(self, session, fresh, observe, emit):
        def authorized():
            return (session.mode == ExecutionMode.DRIVE and session.safety.drive_consent
                    and session.review_enabled and not session.stopped)

        if not authorized():
            raise Unverified
        if self.goal:
            if len(self.goal.pairs) != 1 or fresh.control.label != self.goal.pairs[0][0]:
                raise Unverified
            expected = self.goal.pairs[0][1]
        else:
            expected = LABELS[fresh.step + 1]
        review = PendingReview(uuid.uuid4().hex, session.observation_id,
                               time.monotonic() + session.review_timeout,
                               asyncio.get_running_loop().create_future())
        command_id = "review-" + review.identifier
        cmd = Command(CommandKind.LESSON_PRESS, f"lesson_press #{fresh.control.ref}", {
            "target": fresh.control.label, "expect": expected, "value": review.identifier,
        }, fresh.control.ref)
        generation = session.capture_generation
        session.review = review
        try:
            async with asyncio.timeout(session.review_timeout):
                await emit("lesson.approval", dict(
                    review_id=review.identifier, lesson_id=self.id, command=cmd.to_wire(command_id),
                    target_app=self.app, window_id=fresh.window, scope_id=fresh.scope,
                    lesson_document_id=fresh.document, label=fresh.control.label))
                reply = await review.response
        finally:
            session.review = None
        if (not reply or reply.get("approved") is not True
                or set(reply) != {"approved", "review_id"}):
            return False
        if (session.observation_id != review.revision or session.observation_invalidated.is_set()
                or not await observe(True) or session.capture_generation <= generation
                or not authorized() or Observation.read(session, self.goal) != fresh or time.monotonic() >= review.deadline):
            raise Unverified
        # Reserve before awaiting dispatch. Cancellation and lost receipts never retry.
        self.attempted.add(fresh.step)
        revision = session.observation_id
        result = await session.process_command(cmd, lesson_review=review)
        if (result.get("status") != "verified" or session.observation_id != revision + 1
                or result.get("dispatch_certainty") != "observed_effect" or result.get("partial_change")):
            raise Unverified
        return True
