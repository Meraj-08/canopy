"""Bounded visual memory for continuous vision.

The Mac may replace the picture of an unchanged Accessibility observation. The
newest picture is the only one a decision may act on. A few earlier ones stay in
memory, never on disk, so a model that accepts several images can reason about
what changed and what it already decided.
"""

from __future__ import annotations

import asyncio
import hashlib
import math
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass, field, replace

VISION_CAPABILITY = "vision.continuous.v1"

MAX_FRAMES = 3
MAX_FRAME_BYTES = 1024 * 1024
MAX_HISTORY_BYTES = 2 * 1024 * 1024
MIN_INTERVAL_S = 0.5
BASE_INTERVAL_S = 1.0
MAX_INTERVAL_S = 4.0
ACTION_BOOST_WINDOW_S = 2.0
BACKPRESSURE_FACTOR = 1.5
IDLE_GROWTH_FACTOR = 1.5
# The Mac refuses pictures older than 1.5 s. Allow for the send itself.
MAX_AGE_S = 2.5
MAX_CLOCK_LEAD_S = 0.25
# Decisions in a row that a newer picture may retire before the task stops.
MAX_REPLANS = 4


@dataclass(slots=True, frozen=True)
class VisualFrame:
    seq: int
    ts: float
    jpeg: bytes = field(repr=False)
    decision: str = ""
    # The observation it was taken with carried text posing as instructions.
    directives: bool = False


class FrameSequence(bytes):
    """The current JPEG, with earlier ones attached.

    Like ScreenPrompt, code that does not know about history can only send the
    plain value, which is always the current picture.
    """

    ts: float
    earlier: tuple[VisualFrame, ...]

    def __new__(cls, current: VisualFrame, earlier: tuple[VisualFrame, ...]) -> FrameSequence:
        value = super().__new__(cls, current.jpeg)
        value.ts = current.ts
        value.earlier = earlier
        return value


def earlier_frames(frame: bytes | None) -> tuple[VisualFrame, ...]:
    return frame.earlier if isinstance(frame, FrameSequence) else ()


def captioned_images(frame: bytes) -> list[tuple[str, bytes]]:
    """Oldest first. A lone picture has no caption, so its request stays as it was."""
    earlier = earlier_frames(frame)
    if not earlier:
        return [("", bytes(frame))]
    result = []
    for index, old in enumerate(earlier, 1):
        decided = f" Your decision then: {old.decision}." if old.decision else ""
        result.append((f"Earlier window image {index} of {len(earlier)}, {max(0.0, frame.ts - old.ts):.1f} s "
                       f"before the current one. Context only, never a target.{decided}", old.jpeg))
    result.append(("Current window image. Decide and take pixel positions only from this one.", bytes(frame)))
    return result


class VisualMemory:
    """Pictures of one shared window during one task. Anything unsafe clears it."""

    def __init__(self) -> None:
        self.enabled = False
        # Advances only when a later picture replaces the one a decision may be using.
        self.revision = 0
        self.dropped: dict[str, int] = {}
        self.changed = asyncio.Event()
        # Told whenever pictures are dropped, so no other holder outlives them.
        self.on_clear: Callable[[], None] | None = None
        self._frames: deque[VisualFrame] = deque()
        self._scope: tuple | None = None
        self._action_watermark: tuple[int, float, bytes] | None = None
        self._accepted_at = -math.inf
        self.current_interval_s = MIN_INTERVAL_S
        self._unchanged_streak = 0
        self._backpressure_streak = 0
        self._action_boost_until = -math.inf
        self.accepted_count = 0
        self.unchanged_suppressed = 0
        self.action_boosts = 0
        self.backpressure_events = 0

    def __len__(self) -> int:
        return len(self._frames)

    @property
    def saw_directives(self) -> bool:
        """An earlier picture can still show a directive after its observation is replaced."""
        return any(f.directives for f in self._frames)

    @property
    def retained_bytes(self) -> int:
        return sum(len(f.jpeg) for f in self._frames)

    def _reset_cadence(self) -> None:
        self.current_interval_s = MIN_INTERVAL_S
        self._unchanged_streak = 0
        self._backpressure_streak = 0
        self._action_boost_until = -math.inf

    def clear(self) -> None:
        self._frames.clear()
        self._scope = None
        self._action_watermark = None
        self._accepted_at = -math.inf
        self._reset_cadence()
        if self.on_clear:
            self.on_clear()

    def effective_min_interval(self, now: float) -> float:
        """Bounded minimum spacing between accepted later frames."""
        if MIN_INTERVAL_S <= 0:
            return 0.0
        if now < self._action_boost_until:
            return MIN_INTERVAL_S
        return max(MIN_INTERVAL_S, min(MAX_INTERVAL_S, self.current_interval_s))

    def note_action(self, now: float) -> None:
        """Shorten cadence briefly after a desktop action so its visual response arrives promptly."""
        if not self.enabled:
            return
        self._action_boost_until = now + ACTION_BOOST_WINDOW_S
        self._unchanged_streak = 0
        self._backpressure_streak = 0
        self.current_interval_s = MIN_INTERVAL_S
        self.action_boosts += 1

    def metrics(self) -> dict[str, object]:
        return {
            "accepted": self.accepted_count,
            "unchanged_suppressed": self.unchanged_suppressed,
            "dropped": dict(self.dropped),
            "current_interval_s": round(self.current_interval_s, 4),
            "action_boosts": self.action_boosts,
            "backpressure_events": self.backpressure_events,
            "unchanged_streak": self._unchanged_streak,
            "backpressure_streak": self._backpressure_streak,
        }

    def forget_earlier(self) -> None:
        """A task starts with one picture and leaves at most one behind."""
        while len(self._frames) > 1:
            self._frames.popleft()
        if self._frames:
            self._frames[0] = replace(self._frames[0], decision="")

    def restrict_to(self, scope: tuple | None) -> None:
        if self._scope != scope:
            self.clear()

    def note_action_frame(self, seq: int, ts: float, jpeg: bytes) -> None:
        # Fence delayed pictures across the receipt without making temporary
        # action feedback a target or retaining its pixels in the planner.
        self._action_watermark = seq, ts, hashlib.sha256(jpeg).digest()

    def ordered_snapshot(self, *, seq: int, ts: float, jpeg: bytes) -> bool:
        """A refresh may reuse the same cached still, but cannot rewind the window."""
        if not math.isfinite(ts) or seq <= 0 or len(jpeg) > MAX_FRAME_BYTES:
            return False
        if self._action_watermark:
            last_seq, last_ts, digest = self._action_watermark
            return ((seq > last_seq and ts > last_ts)
                    or (seq == last_seq and ts == last_ts and hashlib.sha256(jpeg).digest() == digest))
        if not self._frames:
            return True
        old = self._frames[-1]
        return (seq > old.seq and ts > old.ts) or (seq == old.seq and ts == old.ts and jpeg == old.jpeg)

    def refusal(self, *, seq: int, ts: float, jpeg: bytes, latest_seq: int,
                wall: float, now: float, during_action: bool = False) -> str | None:
        """Why a later picture cannot replace the current one."""
        if not jpeg.startswith(b"\xff\xd8") or len(jpeg) > MAX_FRAME_BYTES:
            return "bad_frame"
        newest = self._frames[-1].ts if self._frames else -math.inf
        if (seq <= latest_seq or not math.isfinite(ts) or ts <= newest
                or not -MAX_CLOCK_LEAD_S <= wall - ts <= MAX_AGE_S):
            return "stale_frame"
        # ActionVision compares against the most recent in-flight change and
        # paces its own mailbox. Returning to the signed picture is a change.
        if during_action:
            return None
        if self._frames and self._frames[-1].jpeg == jpeg:
            return "unchanged_frame"
        if now - self._accepted_at < self.effective_min_interval(now):
            return "rate_limited"
        return None

    def drop(self, reason: str) -> str:
        self.dropped[reason] = self.dropped.get(reason, 0) + 1
        if reason == "unchanged_frame":
            self.unchanged_suppressed += 1
            self._unchanged_streak += 1
            if MIN_INTERVAL_S > 0:
                base = max(MIN_INTERVAL_S, self.current_interval_s)
                self.current_interval_s = min(MAX_INTERVAL_S, base * IDLE_GROWTH_FACTOR)
        elif reason in ("rate_limited", "action_pending"):
            self.backpressure_events += 1
            self._backpressure_streak += 1
            if MIN_INTERVAL_S > 0 and (reason == "action_pending" or self._backpressure_streak >= 2):
                base = max(MIN_INTERVAL_S, self.current_interval_s)
                self.current_interval_s = min(MAX_INTERVAL_S, base * BACKPRESSURE_FACTOR)
        return reason

    def remember(self, *, seq: int, ts: float, jpeg: bytes, scope: tuple, now: float, later: bool,
                 directives: bool = False) -> None:
        if not self.enabled:
            return
        if scope != self._scope:
            self.clear()
            self._scope = scope
        if self._frames and self._frames[-1].jpeg == jpeg:
            # A new observation of an unchanged window is not another moment.
            self._frames[-1] = replace(self._frames[-1], seq=seq, ts=ts,
                                       directives=self._frames[-1].directives or directives)
        else:
            self._frames.append(VisualFrame(seq, ts, jpeg, directives=directives))
            self._unchanged_streak = 0
            self._backpressure_streak = 0
            if later:
                self.current_interval_s = (
                    MIN_INTERVAL_S if now < self._action_boost_until
                    else max(MIN_INTERVAL_S, min(BASE_INTERVAL_S, self.current_interval_s / IDLE_GROWTH_FACTOR))
                )
        while len(self._frames) > 1 and (len(self._frames) > MAX_FRAMES or self.retained_bytes > MAX_HISTORY_BYTES):
            self._frames.popleft()
        self._action_watermark = None
        self._accepted_at = now
        self.accepted_count += 1
        if later:
            self.revision += 1
            self.changed.set()

    def decided(self, seq: int, decision: str) -> None:
        """Keep the kind of step and its control number. Never words from the screen."""
        for index, frame in enumerate(self._frames):
            if frame.seq == seq:
                self._frames[index] = replace(frame, decision=decision)

    def comparison(self, frame, previous: VisualFrame | None = None) -> FrameSequence:
        """A temporary before/after pair. Neither the permit nor the observation advances."""
        return FrameSequence(VisualFrame(frame.seq, frame.ts, frame.payload), (previous or self._frames[-1],))

    def sequence(self, current: bytes | None) -> bytes | None:
        """The current picture with its history, if this memory belongs to it."""
        if not self.enabled or not current or len(self._frames) < 2 or self._frames[-1].jpeg != current:
            return current
        *earlier, newest = self._frames
        return FrameSequence(newest, tuple(earlier))

    async def wait_newer(self, revision: int, delay_s: float, interrupted: asyncio.Event) -> bool:
        """Sleep up to delay_s. A later picture or an invalidation ends the wait early."""
        self.changed.clear()
        if self.revision == revision and not interrupted.is_set():
            waits = [asyncio.ensure_future(e.wait()) for e in (self.changed, interrupted)]
            try:
                await asyncio.wait(waits, timeout=delay_s, return_when=asyncio.FIRST_COMPLETED)
            finally:
                for wait in waits:
                    wait.cancel()
                await asyncio.gather(*waits, return_exceptions=True)
        return self.revision != revision
