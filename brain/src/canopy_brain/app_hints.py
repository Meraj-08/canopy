"""One observation's advisory history. Only the native client retains experience."""
from __future__ import annotations

from dataclasses import dataclass
import re
import time
from typing import TYPE_CHECKING

from .protocol import ExecutionMode

if TYPE_CHECKING:
    from .server import BrainSession


_GOALS = {
    "scroll": re.compile(r"\bscroll(?:ing)?\b", re.I),
    "maximize": re.compile(r"\bmaximi[sz]e\b", re.I),
    "move_window": re.compile(r"\b(?:move|place|position|tile|snap)\b.*\b(?:window|left|right|center|centre)\b", re.I),
}


@dataclass(frozen=True)
class AppHints:
    app: str
    scope: str
    observation: int
    expires: float
    operations: tuple[str, ...]

    @classmethod
    def receive(cls, session: BrainSession, raw: object) -> AppHints | None:
        if not (session.local_only and session.tracked_observations and session.active_app and session.scope_id
                and type(raw) is list and 0 < len(raw) <= len(_GOALS)
                and all(type(item) is str and item in _GOALS for item in raw)
                and len(set(raw)) == len(raw)):
            return None
        return cls(session.active_app, session.scope_id, session.observation_id, time.monotonic() + 30, tuple(raw))

    def relevant(self, session: BrainSession, goal: str) -> list[str]:
        if (not session.local_only or session.integration_mode != "canopy_uses_planner"
                or session.mode != ExecutionMode.DRIVE or not session.safety.drive_consent
                or session.active_app != self.app or session.scope_id != self.scope
                or session.target_app not in (None, self.app) or session.observation_id != self.observation
                or session.observation_invalidated.is_set() or session.capture_held or session.scope_revoked
                or session.scan_status != "complete" or session.transient_layer or session.has_secure_control()
                or time.monotonic() >= self.expires):
            return []
        return [kind for kind in self.operations if _GOALS[kind].search(goal)]
