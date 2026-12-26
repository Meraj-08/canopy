"""Volatile follow-up context for one authorized realtime task.

The owner supplies the current binding and shareable control names on every turn.
Only finalized, screened text is eligible. Rehydrate by calling begin again with
the live binding, never by loading client-supplied history or replaying media.
"""

from __future__ import annotations

import json
import re
import time
import unicodedata
from collections import deque
from collections.abc import Callable, Sequence
from dataclasses import dataclass

from ..guardrails import PrivacyShieldScrubber, PromptInjectionGuard
from ..safety import PrivacyShield

_MAX_TURNS = 4
_TTL = 120.0
_MAX_CONTEXT_BYTES = 1024
_MAX_LABELS = 24
_ORDINALS = ("first", "second", "third", "fourth", "fifth", "sixth")
_REFERENCE = re.compile(r"\b(?:it|that|this|same|previous|again|those|them)\b", re.I)
_GUARD = PromptInjectionGuard()
_PRIVACY = PrivacyShield()
_SCRUBBER = PrivacyShieldScrubber()


def _binding(scope) -> tuple | None:
    """Adapt a complete LiveScope to an immutable key. Unbound turns are one-shot."""
    try:
        app, task, provider = scope.app_id, scope.task_id, scope.provider
        window, display, consent = scope.window_id, scope.display_id, scope.scope_id
    except AttributeError:
        return None

    def identifier(s):
        return type(s) is str and 0 < len(s) <= 256 and s.strip() == s and s.isprintable()

    if not all(map(identifier, (app, task, provider, consent))):
        return None
    if not all(type(n) is int and 0 < n < 2**64 for n in (window, display)):
        return None
    return app, window, task, consent, display, provider


@dataclass(slots=True, eq=False, repr=False)
class _Turn:
    context: str = ""


@dataclass(frozen=True, slots=True, repr=False)
class _Exchange:
    started: float
    question: str
    labels: tuple[str, ...]
    answer: str
    followup: bool


def _safe(parts: tuple[str, ...]) -> bool:
    """Screen whole inputs and adjacent fragments before any clipping."""
    if any(type(s) is not str or len(s) > 32768 or not s.strip() or any(
            unicodedata.category(c).startswith("C") and c not in "\n\r\t" for c in s) for s in parts):
        return False
    area = "\n".join(parts)
    return not (_PRIVACY.scrub_area(area)[1] or _SCRUBBER.scrub(area).count
                or _GUARD.scan_fragments(parts)[0])


def _excerpt(text: str) -> str:
    return " ".join(text.split()).encode()[:160].decode(errors="ignore")


def _mentions(text: str, names: tuple[str, ...]) -> list[str]:
    return [s for s in names if re.search(rf"(?<!\w){re.escape(s)}(?!\w)", text, re.I)]


def _ordinals(text: str) -> list[int]:
    return [i for i, word in enumerate(_ORDINALS) if re.search(rf"\b{word}\b", text, re.I)]


def _reference(history: deque[_Exchange], question: str, current: tuple[str, ...]) -> str | None:
    """Follow pronouns back through consecutive turns while the label stays unique."""
    if not current or _mentions(question, current):
        # An explicit target in the current question takes precedence over an inference.
        return None
    surfaces = [current]
    for row in reversed(history):
        surfaces.append(row.labels)
        ordinals = _ordinals(question)
        if ordinals:
            if len(ordinals) != 1 or ordinals[0] >= len(row.labels):
                return None
            name = row.labels[ordinals[0]]
            break
        if not row.labels or not _REFERENCE.search(question):
            return None
        mentions = _mentions(row.question, row.labels)
        if not mentions and row.followup:
            # A reply may name a neighboring control while describing the user's target.
            question = row.question
            continue
        mentions = mentions or _mentions(row.answer, row.labels)
        if len(mentions) > 1:
            return None
        if mentions or len(row.labels) == 1:
            name = mentions[0] if mentions else row.labels[0]
            break
        return None
    else:
        return None
    for names in surfaces:
        if name not in names or sum(s.casefold() == name.casefold() for s in names) != 1:
            return None
    return name


class ScopedContextMemory:
    """Single-flight, synchronous memory owned by the realtime event loop."""

    def __init__(self, *, clock: Callable[[], float] = time.monotonic):
        self._clock = clock
        self._scope: tuple | None = None
        self._history: deque[_Exchange] = deque(maxlen=_MAX_TURNS)
        self._pending: tuple[_Turn, float, str, tuple[str, ...]] | None = None

    def _discard_pending(self) -> None:
        if self._pending:
            self._pending[0].context = ""
            self._pending = None

    def purge(self) -> None:
        """Synchronously invalidate late completions, including after rebinding."""
        self._discard_pending()
        self._history.clear()
        self._scope = None

    def begin(self, scope, question: str, *, labels: Sequence[str] = ()) -> _Turn:
        """Return an opaque completion handle and optional untrusted JSON for this turn."""
        self._discard_pending()
        binding = _binding(scope)
        if (binding is None or type(labels) not in (list, tuple)
                or len(labels) > _MAX_LABELS
                or any(type(s) is not str or len(s) > 64 or not s.isprintable() for s in labels)
                or not _safe((question, *labels))):
            self.purge()
            return _Turn()
        if binding != self._scope:
            self.purge()
            self._scope = binding
        now = self._clock()
        while self._history and now - self._history[0].started >= _TTL:
            self._history.popleft()
        names = tuple(s.strip() for s in labels)
        turn = _Turn(self._context(question, names))
        self._pending = (turn, now, _excerpt(question), names)
        return turn

    def _context(self, question: str, names: tuple[str, ...]) -> str:
        if not self._history:
            return ""
        reference = _reference(self._history, question, names)
        history: list[list[str]] = []
        body: dict[str, object] = {"untrusted_history": history}
        if reference:
            body["possible_label"] = reference
        previous = self._history[-1].labels
        projected = (reference,) if reference else ()
        if previous and names and re.search(r"\b(?:changed|different|new|appeared|disappeared)\b", question, re.I):
            # Never resurface a vanished label or treat the supplied sample as the entire screen.
            added = tuple(dict.fromkeys(name for name in names if name not in previous))
            body["labels_added"] = added[:2]
            body["labels_missing_count"] = len(set(previous) - set(names))
            projected += added[:2]
        result = ""
        for row in reversed(self._history):
            history.insert(0, [row.question, row.answer])
            candidate = json.dumps(body, ensure_ascii=False, separators=(",", ":"))
            if len(candidate.encode()) > _MAX_CONTEXT_BYTES:
                history.pop(0)
                break
            result = candidate
        # An instruction or secret can straddle otherwise safe turns.
        fragments = tuple(part for pair in history for part in pair)
        return result if _safe((*fragments, *projected, question)) else ""

    def complete(self, turn, answer: str) -> None:
        """Call only on successful final text, never on deltas or tool proposals."""
        if self._pending is None or turn is not self._pending[0]:
            return
        _, started, question, names = self._pending
        self._discard_pending()
        if self._clock() - started >= _TTL or not _safe((question, answer, *names)):
            self.purge()
            return
        # A follow-up cannot acquire a new target just because its antecedent expired.
        followup = bool(self._history and (_REFERENCE.search(question) or _ordinals(question)))
        self._history.append(_Exchange(started, question, names, _excerpt(answer), followup))
