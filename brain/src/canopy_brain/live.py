"""Live voice previews and a revisioned, single-flight desktop effect loop."""

from __future__ import annotations

import asyncio
import time
import uuid
from collections import deque
from dataclasses import dataclass, field, replace
from enum import Enum
from typing import Any, Protocol

from .audio.utterance import UtteranceTracker
from .capture.ring import CapturedFrame, FrameRingBuffer
from .dispatch import DispatchCertainty
from .decider import DecisionEngine, DecisionKind
from .instant import match_instant_command
from .multilingual import is_urgent_stop, route_multilingual_command
from .preliminary import PreliminaryStatus, PreliminaryTracker, is_partial_stop
from .protocol import ExecutionMode
from .telemetry import now_monotonic_ns


class LiveState(str, Enum):
    IDLE = "idle"
    LISTENING = "listening"
    THINKING = "thinking"
    ACTING = "acting"
    SPEAKING = "speaking"
    STOPPED = "stopped"


@dataclass(slots=True)
class LiveConfig:
    live_provider: str = "disabled"
    max_fps_active: float = 1.5
    max_fps_idle: float = 0.25
    early_start_min_words: int = 3
    preliminary_stabilize_count: int = 1
    language_hint: str = "auto"  # auto | en | hi
    settle_timeout_s: float = 1.5
    goal_timeout_s: float = 1200.0
    max_turns: int = 128


@dataclass(slots=True)
class LiveEvent:
    kind: str  # state | transcript | early_action | barge_in | frame_accepted | frame_dropped
    data: dict[str, Any] = field(default_factory=dict)
    ts: float = field(default_factory=time.time)


class LiveSession:
    """Manages continuous audio + screen frames, speculative early-start, and barge-in."""

    def __init__(self, config: LiveConfig | None = None, decider: DecisionEngine | None = None) -> None:
        self.config = config or LiveConfig()
        self.decider = decider or DecisionEngine("local")
        self.state = LiveState.IDLE
        self.frames = FrameRingBuffer(min_interval_s=0)
        self._upload: CapturedFrame | None = None
        self.utterance = UtteranceTracker()
        self.preliminary = PreliminaryTracker(stabilize_count=self.config.preliminary_stabilize_count)
        self.goal: LiveGoal | None = None
        self._epoch = 0
        self._transcript_revision = 0
        self._last_frame_ts = -float("inf")
        self._last_partial = ""
        self._speaking_interrupted = False
        self.events: deque[LiveEvent] = deque(maxlen=256)

    def _emit(self, kind: str, data: dict[str, Any]) -> LiveEvent:
        ev = LiveEvent(kind=kind, data=data)
        self.events.append(ev)
        return ev

    def start(self) -> LiveEvent:
        self._invalidate()
        self._last_frame_ts = -float("inf")
        self._last_partial = ""
        self.state = LiveState.LISTENING
        self._speaking_interrupted = False
        return self._emit("state", {"state": self.state.value, "provider": self.config.live_provider})

    def _invalidate(self) -> None:
        self._epoch += 1
        self.frames.clear()
        self._upload = None
        self.utterance.reset()
        self.preliminary.reset()
        if self.goal:
            self.goal.cancel()

    def begin_goal(self, steps: list[Subgoal], *, date: str = "") -> LiveGoal:
        if self.state in {LiveState.STOPPED, LiveState.IDLE}:
            raise RuntimeError("Start listening before admitting a goal")
        if self.goal and (self.goal.running or self.goal.pending or (
            not self.goal.cancelled and self.goal.remaining
        )):
            raise RuntimeError("Finish or reconcile the active goal first")
        self.goal = LiveGoal(self, steps, date)
        return self.goal

    def observe_frame(self, seq: int, jpeg: bytes, **metadata: Any) -> bool:
        """Record local changes even while inference is pending. Upload at most once."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return False
        frame = self.frames.push(seq=seq, jpeg=jpeg, **metadata)
        self._upload = frame if frame and frame.jpeg else None
        return self.accept_frame(seq, changed=self._upload is not None, fresh_observation=True)

    def stop(self, reason: str = "user_stop") -> LiveEvent:
        self._invalidate()
        self.state = LiveState.STOPPED
        self._last_partial = ""
        self.events.clear()
        self._speaking_interrupted = True
        return self._emit("state", {"state": self.state.value, "reason": reason})

    def on_user_barge_in(self) -> LiveEvent:
        """Pause the current goal when the user interrupts."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return self._emit("state", {"state": self.state.value})
        self._epoch += 1
        self._upload = None
        if self.goal:
            self.goal.pause()
        self._speaking_interrupted = True
        self.state = LiveState.LISTENING
        return self._emit("barge_in", {"state": self.state.value})

    def accept_frame(self, seq: int, *, changed: bool = True, fresh_observation: bool = False, now: float | None = None) -> bool:
        """Throttle frame intake by active/idle FPS and change gating."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return False
        if not changed:
            self._emit("frame_dropped", {"seq": seq, "reason": "unchanged"})
            return False
        t = time.monotonic() if now is None else now
        fps = self.config.max_fps_active if self.state in {LiveState.LISTENING, LiveState.ACTING} else self.config.max_fps_idle
        min_interval = 1.0 / max(0.1, fps)
        if not fresh_observation and (t - self._last_frame_ts) < min_interval:
            self._emit("frame_dropped", {"seq": seq, "reason": "rate_limited"})
            return False
        self._last_frame_ts = t
        self._emit("frame_accepted", {"seq": seq})
        return True

    async def on_partial_transcript(
        self,
        text: str,
        *,
        is_final: bool = False,
        mode: ExecutionMode = ExecutionMode.DRIVE,
        active_app: str | None = None,
        elements: dict[int, Any] | None = None,
        paused: bool = False,
    ) -> LiveEvent:
        """Check if a partial or final utterance is directed at Canopy and eligible for preliminary/early start."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return self._emit("state", {"state": self.state.value})
        active = self.goal and (self.goal.pending or self.goal.running or (
            not self.goal.cancelled and self.goal.remaining
        ))
        if (self.state == LiveState.SPEAKING or active) and text.strip():
            self.on_user_barge_in()

        self._transcript_revision += 1
        revision = self._transcript_revision
        transcript = self._last_partial = text.strip()
        if transcript and self.preliminary.speech_start_ns is None:
            self.preliminary.mark_speech_start(now_monotonic_ns())
        self._emit("transcript", {"text": transcript, "final": is_final})

        if not is_final:
            self.utterance.on_partial(text)
            if is_partial_stop(text):
                prior = self.preliminary.dispatched
                self.preliminary.cancel("urgent_stop")
                if prior is not None:
                    self._emit("preliminary_cancelled", {
                        "reason": "urgent_stop",
                        "intent": prior.intent,
                        "retract_command": prior.opposite_command,
                    })
                return self.stop("voice_stop")
            if active:
                return self.events[-1]
        else:
            endpoint = self.utterance.on_final(text)
            if route_multilingual_command(text).action == "stop":
                self.preliminary.cancel("urgent_stop")
                return self.stop("voice_stop")
            if endpoint.replacement_date:
                self.preliminary.cancel("date_correction")
                if self.goal is None:
                    return self._emit("clarify", {"reason": "no_active_goal"})
                return self.goal.correct_date(endpoint.replacement_date)
            if active:
                return self._emit("clarify", {"reason": "confirm_remaining_work"})

        words = transcript.split()
        if not is_final and len(words) < self.config.early_start_min_words:
            return self.events[-1]

        epoch = self._epoch
        decision = await self.decider.decide(DecisionKind.IS_FOR_ME, {"transcript": transcript})
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return self._emit("state", {"state": self.state.value})
        if epoch != self._epoch or revision != self._transcript_revision:
            return self._emit("state", {"state": self.state.value})
        if not decision.answer:
            return self._emit("state", {"state": self.state.value, "ignored_reason": decision.reason})

        if not is_final:
            prior = self.preliminary.dispatched
            assessment = self.preliminary.on_partial(
                transcript,
                paused=paused,
                mode=mode,
                active_app=active_app,
                elements=elements,
                require_wake=False,
            )
            if assessment.status == PreliminaryStatus.CORRECTION:
                return self._emit(
                    "preliminary_cancelled",
                    {
                        "reason": assessment.reason,
                        "intent": prior.intent if prior else None,
                        "retract_command": prior.opposite_command if prior else None,
                        "language": assessment.language,
                    },
                )
            if assessment.status == PreliminaryStatus.REFUSED:
                return self._emit(
                    "preliminary_refused",
                    {
                        "reason": assessment.reason,
                        "language": assessment.language,
                        "final": False,
                    },
                )
            if assessment.status == PreliminaryStatus.READY and assessment.action is not None:
                action = assessment.action
                self.preliminary.record_receipt(
                    action,
                    verified=True,
                    target_bundle=active_app,
                    first_action_ns=now_monotonic_ns(),
                )
                return self._emit(
                    "early_action",
                    {
                        "intent": action.intent,
                        "preliminary": True,
                        "preliminary_kind": action.kind.value,
                        "language": action.language,
                        "commands": [action.command.raw],
                        "dedupe_key": list(action.dedupe_key),
                        "written_reply": "",
                        "final": False,
                        "speech_to_first_action_ms": self.preliminary.time_to_first_reversible_action_ms(),
                    },
                )
            return self.events[-1]

        handoff = self.preliminary.reconcile_final(
            transcript,
            mode=mode,
            active_app=active_app,
            elements=elements,
            require_wake=False,
        )
        speech_ms = self.preliminary.time_to_first_reversible_action_ms()
        self.preliminary.reset()
        if handoff.retract_previous and handoff.opposite_command:
            self._emit(
                "preliminary_cancelled",
                {
                    "reason": handoff.reason,
                    "retract_command": handoff.opposite_command,
                },
            )
        if handoff.already_satisfied:
            self.state = LiveState.ACTING
            return self._emit(
                "early_action",
                {
                    "intent": handoff.deduplicated_actions[0].intent,
                    "language": handoff.deduplicated_actions[0].language,
                    "commands": [],
                    "deduplicated": True,
                    "already_satisfied": True,
                    "written_reply": "",
                    "final": True,
                    "speech_to_first_action_ms": speech_ms,
                },
            )

        instant = match_instant_command(transcript)
        if instant is not None and not handoff.deduplicated_actions:
            self.state = LiveState.ACTING
            return self._emit(
                "early_action",
                {
                    "intent": instant.intent,
                    "language": instant.language,
                    "commands": [c.raw for c in instant.commands],
                    "written_reply": instant.spoken_reply,
                    "final": True,
                    "speech_to_first_action_ms": speech_ms,
                },
            )

        self.state = LiveState.THINKING
        payload: dict[str, Any] = {
            "state": self.state.value,
            "handoff_to_planner": transcript,
        }
        if handoff.deduplicated_actions:
            payload["deduplicated_preliminary"] = [a.command.raw for a in handoff.deduplicated_actions]
            payload["remaining_request"] = handoff.remaining_text
        if speech_ms is not None:
            payload["speech_to_first_action_ms"] = speech_ms
        return self._emit("state", payload)


@dataclass(frozen=True, slots=True)
class Subgoal:
    """Planner intent with a stable logical ID and exact readback predicate.

    Use {date} in dependent predicates. A creation conflict requires new review.
    """
    effect_id: str
    operation: str
    scope: str
    expected: str
    creates: bool = False

    # Insert a prior readback as literal data, never as a command or template.
    source: str | None = None

    def resolve(self, date: str, outputs: dict[str, str]) -> Subgoal:
        expected = self.expected.replace("{date}", date)
        if self.source and self.source in outputs:
            expected = expected.replace("{result}", outputs[self.source])
        return replace(self, expected=expected)


@dataclass(frozen=True, slots=True)
class Target:
    """Independent, scoped native readback. Keep duplicate values distinct."""
    identity: str
    values: tuple[str, ...] = ()
    enabled: bool = True
    output: str = field(default="", repr=False)


@dataclass(frozen=True, slots=True)
class Observation:
    seq: int
    targets: tuple[Target, ...]
    attempt_id: str | None = None
    blocked: bool = False
    frame_seq: int | None = None
    capture_generation: int = 0


@dataclass(frozen=True, slots=True)
class Attempt:
    step: Subgoal
    target: str
    observation: int
    revision: int
    id: str = field(default_factory=lambda: uuid.uuid4().hex)


@dataclass(frozen=True, slots=True)
class DispatchResult:
    certainty: DispatchCertainty
    retryable: bool = False


class LiveAdapter(Protocol):
    """Native boundary. Observe/prepare are read-only. Dispatch must independently
    enforce mode, consent, review and the bound observation immediately before input.
    """
    async def observe(self, step: Subgoal, after: Attempt | None) -> Observation: ...
    async def prepare(self, attempt: Attempt, frame: CapturedFrame | None) -> bool: ...
    async def dispatch(self, attempt: Attempt) -> DispatchResult: ...


class LiveGoal:
    """One ordered plan. Keep pending attempts across timeouts and corrections."""

    def __init__(self, live: LiveSession, steps: list[Subgoal], date: str):
        if not 0 < len(steps) <= live.config.max_turns:
            raise ValueError("Invalid plan length")
        if (len({s.effect_id for s in steps}) != len(steps)
                or len({(s.operation, s.scope, s.expected) for s in steps}) != len(steps)
                or any(not all((s.effect_id, s.operation, s.scope, s.expected))
                       or ("{date}" in s.expected and not date) for s in steps)):
            raise ValueError("Incomplete or duplicate effect")
        seen = set()
        for step in steps:
            if (bool(step.source) != ("{result}" in step.expected)
                    or step.source is not None and step.source not in seen):
                raise ValueError("Results must come from an earlier effect")
            seen.add(step.effect_id)
        self._outputs: dict[str, str] = {}
        self.live = live
        self.steps = tuple(steps)
        self.date = date
        self.revision = 1
        self.verified: dict[str, Attempt] = {}
        self.pending: Attempt | None = None
        self._bindings: dict[str, str] = {}
        self._last_seq = -1
        self._paused = self.running = self.cancelled = False
        self._conflict = False
        self._turns = 0
        self._retries = 0
        self._refusal: str | None = None

    @property
    def remaining(self) -> tuple[Subgoal, ...]:
        return tuple(step.resolve(self.date, self._outputs) for step in self.steps if step.effect_id not in self.verified)

    def pause(self) -> None:
        self._paused = True

    def cancel(self) -> None:
        """A cancelled goal may only reconcile an outstanding write after restart."""
        self.cancelled = True
        self._paused = False
        self._outputs.clear()

    def choose(self, scope: str, identity: str) -> None:
        """Explicit user choice. The observer must still return this exact identity."""
        if self.running or self.pending or scope in self._bindings or not identity:
            raise RuntimeError("Cannot replace a bound or pending target")
        self._bindings[scope] = identity

    def correct_date(self, date: str) -> LiveEvent:
        if self.cancelled:
            return self._event("paused")
        dependent = {}
        for step in self.steps:
            if "{date}" in step.expected or step.source in dependent:
                dependent[step.effect_id] = step
        if not dependent:
            self.pause()
            return self.live._emit("clarify", {"reason": "no_date_dependency"})
        if date != self.date:
            self.revision += 1
            self.date = date
            for step in dependent.values():
                prior = self.verified.get(step.effect_id)
                if prior and step.creates:
                    self._conflict = True
                elif prior:
                    del self.verified[step.effect_id]
                    self._outputs.pop(step.effect_id, None)
        return self._event("review_required" if self._conflict else "corrected")

    def _event(self, kind: str) -> LiveEvent:
        return self.live._emit(kind, {"revision": self.revision,
                                      "verified": list(self.verified),
                                      "remaining": [s.effect_id for s in self.remaining]})

    async def _settle(self, adapter: LiveAdapter, step: Subgoal) -> tuple[Observation, Target] | str:
        """Wait for the predicate, at most two refreshes. Never dispatch from a wait."""
        after = self.pending
        binding = self._bindings.get(step.scope)
        async with asyncio.timeout(min(1.5, self.live.config.settle_timeout_s)):
            for _ in range(3):
                obs = await adapter.observe(step, after)
                if self.live.state == LiveState.STOPPED or self._paused:
                    return "paused"
                if obs.blocked:
                    return "blocked"
                if obs.frame_seq is not None and (
                    obs.frame_seq != self.live.frames.latest_seq
                    or obs.capture_generation != self.live.frames.generation
                ):
                    continue
                if obs.seq <= self._last_seq or (after and obs.attempt_id != after.id):
                    continue
                self._last_seq = obs.seq
                targets = [t for t in obs.targets if not binding or t.identity == binding]
                if len(targets) > 1:
                    return "ambiguous_target"
                if not targets or not targets[0].identity:
                    continue
                target = targets[0]
                if target.values.count(step.expected) > 1 or (step.creates and len(target.values) > 1):
                    return "ambiguous_effect"
                if step.expected in target.values:
                    if any(s.source == step.effect_id for s in self.steps) and not target.output:
                        continue
                    return obs, target
                if step.creates and target.values:
                    return "review_required"
                if not after and target.enabled:
                    return obs, target
        return "reconcile" if after else "unavailable"

    async def resume(self, adapter: LiveAdapter) -> LiveEvent:
        """Explicit user resume. Discard media and settle a new observation."""
        if self.running or self.cancelled or self.live.goal is not self:
            return self._event("paused")
        self.live._upload = None
        self._paused = False
        return await self.run(adapter)

    async def run(self, adapter: LiveAdapter) -> LiveEvent:
        if self.running or self.live.goal is not self:
            raise RuntimeError("Goal is already running or superseded")
        if self.live.state in {LiveState.STOPPED, LiveState.IDLE} or self._paused or (
                self.cancelled and not self.pending):
            return self._event("paused")
        self.running = True
        try:
            async with asyncio.timeout(self.live.config.goal_timeout_s):
                return await self._advance(adapter)
        except (TimeoutError, ConnectionError):
            return self._event("reconcile" if self.pending else "unavailable")
        finally:
            self.running = False

    async def _advance(self, adapter: LiveAdapter) -> LiveEvent:
        read_only = self.pending is not None
        while self.pending or self.remaining:
            if self._paused or self.live.state == LiveState.STOPPED or (self.cancelled and not self.pending):
                return self._event("paused")
            if self._conflict and not self.pending:
                return self._event("review_required")
            revision = self.revision
            step = self.pending.step if self.pending else self.remaining[0]
            epoch = self.live._epoch
            settled = await self._settle(adapter, step)
            if isinstance(settled, str):
                return self._event(settled)
            if revision != self.revision or epoch != self.live._epoch:
                continue
            obs, target = settled
            attempt = self.pending or Attempt(step, target.identity, obs.seq, revision)
            self._bindings[step.scope] = target.identity
            if step.expected in target.values:
                self.pending = None
                if self.cancelled:
                    return self._event("reconciled")
                current = next(s for s in self.steps if s.effect_id == step.effect_id)
                if current.resolve(self.date, self._outputs) == step:
                    self.verified[step.effect_id] = attempt
                    if target.output:
                        self._outputs[step.effect_id] = target.output
                    self._event("verified")
                elif step.creates:
                    self.verified[step.effect_id] = attempt
                    self._conflict = True
                if self._conflict:
                    return self._event("review_required")
                self._retries = 0
                self._refusal = None
                if read_only:
                    return self._event("reconciled" if self.remaining else "completed")
                continue

            if self._refusal:
                return self._event(self._refusal)
            if self._turns >= self.live.config.max_turns:
                return self._event("budget_exhausted")
            self._turns += 1
            material = self.live.frames.revision
            frame = self.live._upload
            if frame and frame.seq == obs.frame_seq:
                self.live._upload = None
            else:
                frame = None
            if await adapter.prepare(attempt, frame) is not True:
                return self._event("handoff")
            if self.cancelled or self._paused or self.live.state == LiveState.STOPPED or asyncio.current_task().cancelling():
                return self._event("paused")
            if (epoch, revision, material) != (self.live._epoch, self.revision, self.live.frames.revision):
                self._retries += 1
                if self._retries > 2:
                    self._refusal = "stale"
                    return self._event(self._refusal)
                continue

            # Mark uncertain before crossing the input boundary, including cancellation.
            self.pending = attempt
            try:
                result = await adapter.dispatch(attempt)
            except (TimeoutError, ConnectionError):
                result = DispatchResult(DispatchCertainty.POSSIBLY_SENT)
            if not isinstance(result, DispatchResult):
                read_only = True
            elif result.certainty == DispatchCertainty.NOT_SENT:
                self.pending = None
                self._retries += 1
                if result.retryable is not True or self._retries > 2:
                    self._refusal = "not_sent"
                    return self._event(self._refusal)
            elif result.certainty != DispatchCertainty.OBSERVED_EFFECT:
                read_only = True
        return self._event("review_required" if self._conflict else "completed")
