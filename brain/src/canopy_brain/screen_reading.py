"""Rows and visible text the Mac read from one window, and what is worth sending.

The Mac may list up to MAX_ELEMENTS controls and rows. A model gets the ones that
fit the request, plus how many were left out, so a missing name is never read as
"not on screen". All of it is untrusted data.
"""
from __future__ import annotations

import re
from dataclasses import dataclass
from typing import TYPE_CHECKING, Any

from .protocol import AXElement

if TYPE_CHECKING:
    from .server import BrainSession

# Must match AXScreenReadingLimits.listed on the Mac. Controls alone stay within 160.
MAX_ELEMENTS = 400
ROW = "AXRow"

PROMPT_ITEMS = 160
PROMPT_ROWS = 60
OTHER_ROWS = 30
TEXT_BYTES = 2000
_STATUS = frozenset({"complete", "partial", "withheld", "off"})
_WORD = re.compile(r"[^\s!-/:-@\[-`{-~।“”‘’…]+")
_COMMON = frozenset("""a an and are at by can for from go i in into is it me my of on open or please press row
select show tell that the then this to type use what which with you your click choose find read""".split())


@dataclass(frozen=True, slots=True)
class ScreenText:
    """`complete` covers what was visible. Rows scrolled out of view are only counted."""
    status: str
    lines: tuple[str, ...] = ()
    more_rows: int = 0

    @classmethod
    def from_wire(cls, raw: Any) -> ScreenText | None:
        if not isinstance(raw, dict) or raw.get("status") not in _STATUS:
            return None
        lines, more = raw.get("lines", []), raw.get("more_rows", 0)
        if (not isinstance(lines, list) or len(lines) > 1000 or type(more) is not int or not 0 <= more < 10**9
                or any(not isinstance(line, str) or len(line) > 1000 for line in lines)):
            return cls("partial")
        shown = raw["status"] in ("complete", "partial")
        return cls(raw["status"], tuple(line for line in lines if line.strip()) if shown else (), more)


def receive(session: BrainSession, raw: Any) -> None:
    """Keep rows and text only when they pass the same check as every other name.

    A code in a list or a page hides the rows and text, not the whole window. The
    window itself is still refused when its own controls fail that check. Nothing is
    kept while the window is held or revoked, or while it holds a protected field.
    """
    from .recovery import private_window, observed_directives

    reading = ScreenText.from_wire(raw)
    session.screen_text = reading
    if isinstance(raw, dict) and raw.get("lines") and not (reading and reading.lines):
        # Refused unread, so nothing is known about what it says. A picture may still show it.
        session.window_text_withheld = True
    if not (reading and reading.lines) and not any(e.role == ROW for e in session.elements.values()):
        return
    if session.capture_held or session.scope_revoked or session.has_secure_control() or private_window(session):
        if observed_directives(session)[0]:
            # The words are dropped, but a picture of the same window may still show them.
            session.window_text_withheld = True
        session.elements = {ref: e for ref, e in session.elements.items() if e.role != ROW}
        session.screen_text = ScreenText("withheld", (), reading.more_rows if reading else 0)


def _words(text: str) -> list[str]:
    return _WORD.findall(text.casefold())


class Relevance:
    """How well a name fits the request. Only orders what is sent, never permits anything."""

    def __init__(self, goal: str):
        words = _words(goal)
        self.phrase = f" {' '.join(words)} "
        self.words = {w for w in words if w not in _COMMON and (len(w) > 1 or w.isdigit())}
        self.stems = tuple(w for w in self.words if len(w) >= 4)

    def score(self, *texts: str | None) -> int:
        total = 0
        for text in texts:
            words = _words(text or "")
            if not words:
                continue
            found = set(words)
            hits = found & self.words
            total += 3 * len(hits)
            if hits and f" {' '.join(words)} " in self.phrase:
                total += 10
            total += sum(1 for w in found - hits if len(w) >= 4
                         and any(w.startswith(s) or s.startswith(w) for s in self.stems))
        return total


@dataclass(frozen=True, slots=True)
class Selection:
    controls: list[AXElement]
    rows: list[AXElement]
    controls_left_out: int
    rows_left_out: int

    @property
    def all(self) -> list[AXElement]:
        return self.controls + self.rows


def select(session: BrainSession, goal: str) -> Selection:
    """The controls and rows for this request, in screen order."""
    controls, rows = [], []
    for e in session.elements.values():
        if not e.secure:
            (rows if e.role == ROW else controls).append(e)
    if len(controls) <= PROMPT_ITEMS - PROMPT_ROWS and len(rows) <= OTHER_ROWS:
        return Selection(controls, rows, 0, 0)
    fit = Relevance(goal)

    def best(
        items: list[AXElement],
        limit: int,
        unmatched: int,
        *,
        tiers: list[int] | None = None,
    ) -> list[AXElement]:
        scored = [(fit.score(e.label, e.detail) + (1000 if e.focused or e.selected else 0), i)
                  for i, e in enumerate(items)]
        ranked = sorted(scored, key=lambda pair: (-pair[0], pair[1]))
        # "Invoice 187" also shares a word with every other invoice. Those only fill up.
        top = max((score for score, _ in ranked if score < 1000), default=0)
        matched = [i for score, i in ranked if score and score * 2 >= top][:limit]
        others_scored = [(score, i) for score, i in ranked if not (score and score * 2 >= top)]
        if tiers is not None:
            # Among equal relevance scores, prefer dialogs/permission cues and distinct
            # structural landmarks while demoting disabled and ambiguous filler.
            others_scored.sort(key=lambda pair: (-pair[0], tiers[pair[1]], pair[1]))
        others = [i for _, i in others_scored]
        others = others[:max(0, min(unmatched, limit - len(matched)))]
        return [items[i] for i in sorted(matched + others)]

    kept_rows = best(rows, PROMPT_ROWS, OTHER_ROWS)
    limit = PROMPT_ITEMS - len(kept_rows)
    if len(controls) > limit:
        from .app_exploration import rank_controls_for_context

        kept = best(controls, limit, limit, tiers=rank_controls_for_context(controls))
    else:
        kept = controls
    return Selection(kept, kept_rows, len(controls) - len(kept), len(rows) - len(kept_rows))


def visible_text(reading: ScreenText, goal: str, clean) -> dict[str, Any]:
    """Lines that fit the request first, then from the top, sent in reading order."""
    if reading.status not in ("complete", "partial"):
        return {"status": reading.status}
    fit = Relevance(goal)
    ranked = sorted(range(len(reading.lines)), key=lambda i: (-fit.score(reading.lines[i]), i))
    kept, room = {}, TEXT_BYTES
    for i in ranked:
        line = clean(reading.lines[i])
        size = len(line.encode()) + 3
        if line and size <= room:
            kept[i] = line
            room -= size
        if room < 40:
            break
    result: dict[str, Any] = {"status": reading.status, "lines": [kept[i] for i in sorted(kept)]}
    if left := len(reading.lines) - len(kept):
        result["lines_left_out"] = left
    return result
