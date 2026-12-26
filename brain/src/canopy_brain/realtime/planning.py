"""One scoped source of untrusted planner lines. Only recovery may consume them."""
from __future__ import annotations

import asyncio
from collections.abc import AsyncGenerator, Callable
from dataclasses import dataclass
from typing import Protocol

from .live_contract import LiveScope

LOCAL_PLANNER_CAPABILITY = "realtime.local.planner.v1"
PlanLines = AsyncGenerator[tuple[str, str, float], None]


class ScopedPlanner(Protocol):
    async def prepare_plan_lines(
        self, *, system: str, prompt: str, frame_jpeg: bytes | None, scope: LiveScope,
        still_current: Callable[[], bool], on_submit: Callable[[str], None],
    ) -> PlanLines | None:
        """Return (configured provider, command line, elapsed ms) records.

        Check still_current before sending and yielding. None declines the whole
        turn before any proposal. Never switch sources after returning a stream.
        Use the route's existing spend and audit hooks. No conversation history.
        """


class LocalPlannerSession(ScopedPlanner, Protocol):
    def close(self) -> list[asyncio.Task]:
        """Invalidate synchronously and return any connection cleanup tasks."""


@dataclass(frozen=True, slots=True)
class PlanningTurn:
    planner: ScopedPlanner
    scope: LiveScope
    providers: frozenset[str]
    still_current: Callable[[], bool]
    # Recovery may inspect the same target again, never reuse its old proposal.
    can_refresh: Callable[[], bool]


class StaleProposal(RuntimeError):
    """The evidence or authorization changed. Never reuse the prompt for fallback."""
