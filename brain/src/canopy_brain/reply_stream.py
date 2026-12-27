"""A display-only view of the first quoted planner answer. Never feeds the command parser."""
from __future__ import annotations

import asyncio
import re
from collections.abc import Awaitable, Callable
from contextlib import contextmanager
from contextvars import ContextVar
from typing import TYPE_CHECKING

from .guardrails import PromptInjectionGuard

if TYPE_CHECKING:
    from .safety import PrivacyShield

CAPABILITY = "assistant.partial.v1"
MAX_TEXT = 4000
MAX_UPDATES = 128
_GUARD = PromptInjectionGuard()
_current: ContextVar[ReplyStream | None] = ContextVar("written_reply", default=None)


def safe_reply(privacy: PrivacyShield, text: str) -> bool:
    return (bool(text.strip()) and text.isprintable() and len(text) <= MAX_TEXT
            and not privacy.scrub_area(text)[1] and not privacy.scrub_request(text)[1]
            and not _GUARD.quarantine(text)[1])


@contextmanager
def previewing(stream: ReplyStream | None):
    """Only the planner call (including its producer) inherits the observer."""
    token = _current.set(stream)
    try:
        yield
    finally:
        _current.reset(token)


def planner_preview() -> ReplyStream | None:
    return _current.get()


class ReplyStream:
    def __init__(self, identifier: str, emit: Callable[[str, dict], Awaitable[None]],
                 privacy: PrivacyShield, current: Callable[[], bool]):
        self.id = identifier
        self.emit = emit
        self.privacy = privacy
        self.current = current
        self.seq = 0
        self.shown = ""
        self.raw = ""
        self.closed = False

    def close(self) -> None:
        self.closed = True
        self.raw = self.shown = ""

    async def withdraw(self) -> None:
        visible = bool(self.shown)
        self.close()
        if visible:
            await self._send("")

    async def _send(self, text: str):
        self.seq += 1
        self.shown = text
        await self.emit("assistant.partial", {"id": self.id, "seq": self.seq, "text": text})

    async def fragment(self, delta: str):
        if self.closed or asyncio.current_task().cancelling():
            return
        if not self.current() or len(self.raw) + len(delta) > MAX_TEXT + 16:
            return await self.withdraw()
        first = not self.raw
        self.raw += delta
        # Accept only an unambiguous first line. Never unescape a prefix, show
        # a command, or treat a newline as proof that inference succeeded.
        line = self.raw.lstrip(" ")
        if any(head.startswith(line) for head in ('say "', 'answer "')):
            return
        match = re.fullmatch(r'(?:say|answer) "([^"\\\r\n]*)("\s*)?', line)
        if not match:
            return await self.withdraw()
        if first and match[2]:
            # A one-shot answer has no incremental text to display.
            self.close()
            return
        words = match[1]
        # Withhold the unfinished token and digit groups (possibly a split
        # card or code). Scan the entire accumulated area before clipping.
        if (not words.isprintable() or any(c.isnumeric() or c in '<>{}' for c in delta)
                or len(words) > MAX_TEXT):
            return await self.withdraw()
        if words.strip() and not safe_reply(self.privacy, words):
            return await self.withdraw()
        partial = words.rpartition(" ")[0].strip()
        if not partial or partial == self.shown:
            return
        # Coalesce longer replies. Reserve a sequence number for withdrawal.
        if self.seq >= MAX_UPDATES - 1 or (self.seq >= 8 and len(partial) - len(self.shown) < 34):
            return
        if not safe_reply(self.privacy, partial):
            return await self.withdraw()
        await self._send(partial)
