"""Single-event-loop creative workflow host for explicitly registered document adapters.

Native adapters must use the native permit gate, check revision at dispatch,
and synchronously revoke held input on interrupt. Only document APIs that do
not activate a window may advertise background support. No global Undo keys.
"""
import asyncio
import hashlib
from collections import deque
from dataclasses import dataclass
from typing import Protocol
from uuid import uuid4
from xml.etree import ElementTree as ET

from .desktop_manipulation import CanvasSurfaceSpec, validate_canvas_operation
from .memory_graph import Capability, MemoryGraph
from .storage import ActionJournal, JournalStatus


@dataclass(frozen=True)
class Stroke:
    document: str
    revision: str
    points: tuple[tuple[float, float], ...]


class Document(Protocol):
    surface: CanvasSurfaceSpec
    background: bool

    def revision(self) -> str: ...
    def interrupt(self) -> None: ...
    async def apply(self, stroke: Stroke, *, undo: bool, delay: float) -> str: ...
    async def verify(self, stroke: Stroke, revision: str, *, undo: bool) -> bool: ...


class VectorDocument:
    """An isolated editable SVG canvas. Publish a stroke atomically at pen-up."""
    background = True

    def __init__(self, surface: CanvasSurfaceSpec):
        self.surface = surface
        self._paths = []
        self._before = []
        self._expected = None
        self._generation = 0
        self._revision = uuid4().hex

    def interrupt(self):
        self._generation += 1

    def revision(self):
        return self._revision

    def svg(self):
        b = self.surface.canvas_bounds
        root = ET.Element("svg", xmlns="http://www.w3.org/2000/svg", viewBox=f"{b.x} {b.y} {b.w} {b.h}")
        for path in self._paths:
            ET.SubElement(root, "polyline", points=" ".join(f"{x},{y}" for x, y in path.points),
                          stroke="black", fill="none")
        return ET.tostring(root, encoding="unicode")

    async def apply(self, stroke, *, undo, delay):
        generation = self._generation
        for _ in stroke.points:
            await asyncio.sleep(delay)
            if generation != self._generation or stroke.revision != self._revision:
                raise RuntimeError("Canvas changed")
        if undo:
            if not self._paths or self._paths[-1].points != stroke.points:
                raise ValueError("Mismatched stroke")
            self._expected = self._before.pop()
            self._paths.pop()
        else:
            self._before.append(hashlib.sha256(self.svg().encode()).digest())
            self._paths.append(stroke)
        self._revision = uuid4().hex
        return self._revision

    async def verify(self, stroke, revision, *, undo):
        if self._revision != revision:
            return False
        if undo:
            return hashlib.sha256(self.svg().encode()).digest() == self._expected
        return bool(self._paths and self._paths[-1] == stroke)


class Studio:
    """Trusted host API. Mode and approval callbacks must originate in local UI."""

    def __init__(self, documents: dict[str, Document], journal: ActionJournal, approve, *,
                 memory: MemoryGraph | None = None):
        self._documents = dict(documents)
        self._journal = journal
        self._generation = journal.generation
        self._approve = approve
        self._memory = memory
        self._session = uuid4().hex
        self._mode = "observe"
        self._epoch = 0
        self._active = None
        self._undo = deque(maxlen=128)
        self.delay = 0.016

    def transition(self, mode, *, correction=False):
        if mode not in ("observe", "guide", "drive", "background"):
            raise ValueError("Unknown mode")
        self._epoch += 1
        self._mode = mode
        if correction:
            self.delay = min(0.08, self.delay * 1.5)
        if self._active is not None:
            self._active.interrupt()

    def preview(self, stroke):
        doc = self._documents[stroke.document]
        if not isinstance(stroke.points, tuple) or any(type(p) is not tuple for p in stroke.points):
            raise ValueError("Immutable points required")
        ok, reason, _ = validate_canvas_operation(doc.surface, "draw", points=list(stroke.points))
        if not ok or not stroke.revision or doc.revision() != stroke.revision:
            raise ValueError(reason if not ok else "Stale document")
        return stroke.points if self._mode == "guide" else None

    async def draw(self, strokes):
        epoch = self._epoch
        async for stroke in strokes:
            if epoch != self._epoch:
                return
            await self._edit(stroke, False)

    async def undo(self):
        if not self._undo:
            raise ValueError("No verified edit")
        await self._edit(self._undo[-1], True)

    async def _edit(self, stroke, undo):
        if self._active is not None or self._mode not in ("drive", "background"):
            raise PermissionError("Writer unavailable")
        self.preview(stroke)
        doc = self._documents[stroke.document]
        if self._mode == "background" and not doc.background:
            raise PermissionError("Foreground required")
        epoch, surface = self._epoch, doc.surface
        self._active = doc
        try:
            if self._journal.unresolved_count():
                raise RuntimeError("Reconcile uncertain edits first")
            if await self._approve(stroke, undo, self._mode) is not True:
                raise PermissionError("Approval required")
            if epoch != self._epoch or doc.surface != surface or self._journal.unresolved_count():
                raise RuntimeError("Review expired")
            self.preview(stroke)
            action = self._journal.record_intent(
                session_id=self._session, permit_id=uuid4().hex, command_kind="undo" if undo else "canvas",
                target_app=surface.bundle_id, generation=self._generation,
                window=(surface.bundle_id, str(surface.window_id)),
            )
            if not self._journal.mark(action, JournalStatus.DISPATCHED, generation=self._generation):
                raise RuntimeError("Revoked")
            try:
                revision = await doc.apply(stroke, undo=undo, delay=self.delay)
                if (not revision or revision == stroke.revision
                        or await doc.verify(stroke, revision, undo=undo) is not True
                        or epoch != self._epoch or surface != doc.surface or revision != doc.revision()):
                    raise RuntimeError("Independent readback required")
            except BaseException:
                try:
                    doc.interrupt()
                finally:
                    self._journal.mark(action, JournalStatus.UNCERTAIN)
                raise
            if not self._journal.mark(action, JournalStatus.VERIFIED, reason="verified", generation=self._generation):
                raise RuntimeError("History changed")
            if undo:
                self._undo.pop()
                for index in reversed(range(len(self._undo))):
                    prior = self._undo[index]
                    if prior.document == stroke.document:
                        self._undo[index] = Stroke(prior.document, revision, prior.points)
                        break
            else:
                # Never rebase our Undo history across another writer's edit.
                prior = next((item for item in reversed(self._undo) if item.document == stroke.document), None)
                if prior and prior.revision != stroke.revision:
                    self._undo = deque((item for item in self._undo if item.document != stroke.document),
                                       maxlen=self._undo.maxlen)
                self._undo.append(Stroke(stroke.document, revision, stroke.points))
            self.delay = max(0.008, self.delay * 0.95)
            if self._memory is not None:
                self._memory.record_capability(surface.bundle_id, Capability.EDIT_CONTENT,
                                               verified=True, ttl_seconds=86400)
        finally:
            self._active = None
