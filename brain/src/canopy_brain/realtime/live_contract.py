"""The small contract between the hosted live session and its neighbours.

`LiveBridge` (live.py) is the only implementation. Everything here is display or advice:
no value that crosses this boundary can execute, approve or widen a desktop action.
"""
from __future__ import annotations

from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Protocol

LIVE_CAPABILITY = "realtime.live.v1"
LIVE_PROVIDER = "openai-realtime:gpt-realtime-2.1"


@dataclass(frozen=True, slots=True)
class LiveScope:
    """What one hosted conversation may know about. Any difference starts an empty one."""

    app_id: str
    window_id: int | None
    task_id: str
    scope_id: str | None
    display_id: int | None
    provider: str

    @property
    def complete(self) -> bool:
        """Two scopes that miss the same field are not proof of the same window. Never reuse those."""
        return bool(self.app_id and self.task_id and self.scope_id and self.window_id and self.display_id)


@dataclass(frozen=True, slots=True)
class LivePicture:
    """An already admitted window picture. `seq` is the media sequence from the Mac."""

    seq: int
    ts: float
    jpeg: bytes


class LiveJudge(Protocol):
    """`session.live_bridge`, or None when the user has not opted in."""

    async def judge(self, *, system: str, prompt: str, pictures: Sequence[LivePicture],
                    still_current: Callable[[], bool]) -> str | None:
        """One short written verdict over the warm session, newest picture last.

        None means unavailable, late or superseded. The caller then uses its own route.
        `still_current` is checked before sending and again before the verdict is returned.
        """


class MemoryTurn(Protocol):
    context: str  # Compact untrusted JSON, or "" when there is nothing to add.


class ConversationMemory(Protocol):
    """Implemented by context_memory. One instance per live task."""

    def begin(self, scope: LiveScope, question: str, *, labels: Sequence[str] = ()) -> MemoryTurn: ...

    def complete(self, turn: MemoryTurn, answer: str) -> None: ...

    def purge(self) -> None: ...
