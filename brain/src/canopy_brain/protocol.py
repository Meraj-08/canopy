"""Canopy Protocol v2 wire types, binary media framing, and HMAC owner authentication."""

from __future__ import annotations

import hashlib
import hmac
import json
import struct
import time
import uuid
from dataclasses import dataclass, field
from enum import Enum
from typing import Any, ClassVar

MEDIA_HEADER_STRUCT = struct.Struct(">BdI")
MEDIA_HEADER_BYTES = MEDIA_HEADER_STRUCT.size  # 13 bytes
OWNER_PROOF_PREFIX = b"canopy owner app\n"


class ExecutionMode(str, Enum):
    DRY_RUN = "dry-run"
    GUIDE = "guide"
    BACKGROUND = "background"
    DRIVE = "drive"


class MediaKind(int, Enum):
    SCREEN_FRAME = 1  # JPEG client -> brain
    AUDIO_IN = 2      # PCM16 24kHz mono client -> brain
    VOICE_OUT = 3     # Reserved legacy kind. Reply audio is forbidden.


class MediaRequirement(str, Enum):
    AX_SUFFICIENT = "ax_sufficient"
    IMAGE_REQUIRED = "image_required"
    UNAVAILABLE = "unavailable"


class CaptureInvalidationReason(str, Enum):
    CAPTURE_HELD = "capture_held"
    SCOPE_REVOKED = "scope_revoked"
    WINDOW_MOVED = "window_moved"
    DISPLAY_SCALE_CHANGED = "display_scale_changed"
    SECURE_CONTROL_DETECTED = "secure_control_detected"
    PERMISSION_DENIED = "permission_denied"
    WINDOW_AMBIGUOUS_OR_MISSING = "window_ambiguous_or_missing"
    STALE_GENERATION = "stale_generation"


@dataclass(slots=True, frozen=True)
class BinaryFrame:
    kind: MediaKind
    ts: float
    seq: int
    payload: bytes


def encode_media_frame(kind: MediaKind, payload: bytes, seq: int, ts: float | None = None) -> bytes:
    """Pack a binary media frame with the 13-byte big-endian header (>BdI)."""
    if kind == MediaKind.VOICE_OUT:
        raise ValueError("Replies must be written")
    stamp = time.time() if ts is None else ts
    return MEDIA_HEADER_STRUCT.pack(int(kind), float(stamp), int(seq) & 0xFFFFFFFF) + payload


def decode_media_frame(raw: bytes) -> BinaryFrame:
    """Unpack a binary media frame from raw WebSocket bytes."""
    if len(raw) < MEDIA_HEADER_BYTES:
        raise ValueError(f"Media frame too short: {len(raw)} < {MEDIA_HEADER_BYTES} bytes")
    kind_int, ts, seq = MEDIA_HEADER_STRUCT.unpack_from(raw, 0)
    try:
        kind = MediaKind(kind_int)
    except ValueError as exc:
        raise ValueError(f"Unknown media frame kind: {kind_int}") from exc
    if kind == MediaKind.VOICE_OUT:
        raise ValueError("Replies must be written")
    return BinaryFrame(kind=kind, ts=ts, seq=seq, payload=raw[MEDIA_HEADER_BYTES:])


def make_owner_proof(owner_token: str, nonce: str) -> str:
    """Compute hex HMAC-SHA256 proof binding an owner app session without transmitting the secret."""
    mac = hmac.new(
        owner_token.encode("utf-8"),
        OWNER_PROOF_PREFIX + nonce.encode("utf-8"),
        hashlib.sha256,
    )
    return mac.hexdigest()


def verify_owner_proof(owner_token: str, nonce: str, proof: str) -> bool:
    """Constant-time verification of the owner-app HMAC proof."""
    if not owner_token or not nonce or not proof:
        return False
    expected = make_owner_proof(owner_token, nonce)
    return hmac.compare_digest(expected, proof.lower())


@dataclass(slots=True)
class Envelope:
    type: str
    data: dict[str, Any] = field(default_factory=dict)
    id: str = field(default_factory=lambda: uuid.uuid4().hex[:16])
    session: str | None = None
    ts: float = field(default_factory=time.time)

    def to_json(self) -> str:
        return json.dumps(
            {
                "type": self.type,
                "id": self.id,
                "session": self.session,
                "ts": round(self.ts, 6),
                "data": self.data,
            },
            separators=(",", ":"),
        )

    @classmethod
    def from_json(cls, raw: str) -> Envelope:
        obj = json.loads(raw)
        if not isinstance(obj, dict):
            raise ValueError("Envelope must be a JSON object")
        msg_type = obj.get("type")
        data = obj.get("data")
        if not isinstance(msg_type, str) or not msg_type:
            raise ValueError("Envelope missing string 'type'")
        if not isinstance(data, dict):
            raise ValueError("Envelope missing object 'data'")
        return cls(
            type=msg_type,
            data=data,
            id=str(obj.get("id") or uuid.uuid4().hex[:16]),
            session=obj.get("session"),
            ts=float(obj.get("ts") or time.time()),
        )


@dataclass(slots=True)
class DisplayInfo:
    id: int
    width_pt: float
    height_pt: float
    scale: float
    origin: tuple[float, float] = (0.0, 0.0)

    def pixel_to_point(self, x_px: float, y_px: float) -> tuple[float, float]:
        """Convert screenshot pixel coordinates to macOS/OS logical screen points."""
        scale = self.scale if self.scale > 0 else 1.0
        return (self.origin[0] + x_px / scale, self.origin[1] + y_px / scale)

    def matches_geometry(self, other: DisplayInfo) -> bool:
        return (
            self.id == other.id
            and abs(self.scale - other.scale) <= 1e-3
            and abs(self.origin[0] - other.origin[0]) <= 0.5
            and abs(self.origin[1] - other.origin[1]) <= 0.5
            and abs(self.width_pt - other.width_pt) <= 0.5
            and abs(self.height_pt - other.height_pt) <= 0.5
        )


@dataclass(slots=True, frozen=True)
class CaptureBinding:
    capture_generation: int = 0
    window_id: int | None = None
    display_id: int | None = None
    display_scale: float | None = None
    window_bounds: tuple[float, float, float, float] | None = None
    held: bool = False
    revoked: bool = False
    has_secure_control: bool = False
    media_requirement: MediaRequirement = MediaRequirement.AX_SUFFICIENT
    omission_reason: str | None = None

    @property
    def is_actionable(self) -> bool:
        return (
            not self.held
            and not self.revoked
            and not self.has_secure_control
            and self.media_requirement != MediaRequirement.UNAVAILABLE
            and self.omission_reason is None
        )


@dataclass(frozen=True, slots=True)
class SameLabel:
    """How the Mac tells controls with one label apart. The context is untrusted text."""
    position: int | None
    count: int
    context: str | None
    distinct: bool
    across_frames: bool = False

    @classmethod
    def from_wire(cls, value: Any) -> SameLabel | None:
        if not isinstance(value, dict):
            return None
        position, count, context = value.get("position"), value.get("count"), value.get("context")
        if (type(count) is not int or not 2 <= count <= 1000
                or position is not None and (type(position) is not int or not 1 <= position <= count)
                or context is not None and (not isinstance(context, str) or len(context) > 160)
                or type(value.get("distinct")) is not bool):
            return None
        across = value.get("across_frames") is True
        return cls(position, count, None if across else context, value["distinct"] and not across, across)


@dataclass(frozen=True, slots=True)
class SelectedItem:
    """One selected row, cell or list item. The text is untrusted screen content."""
    kind: str
    position: int | None
    text: tuple[str, ...]
    withheld: bool


@dataclass(frozen=True, slots=True)
class Selection:
    """What is selected in one table, list or outline. Never an input target."""
    container: str
    label: str
    count: int
    items: tuple[SelectedItem, ...]

    CONTAINERS: ClassVar[frozenset[str]] = frozenset({"AXTable", "AXOutline", "AXList", "AXGrid", "AXBrowser"})
    MAX_CONTAINERS: ClassVar[int] = 4
    MAX_ITEMS: ClassVar[int] = 8

    def texts(self) -> list[str]:
        return [t for t in (self.label, *(t for item in self.items for t in item.text)) if t]

    @classmethod
    def from_wire(cls, value: Any) -> Selection | None:
        if not isinstance(value, dict) or not isinstance(value.get("items"), list):
            return None
        container, label, count = value.get("container"), value.get("label"), value.get("count")
        if (not isinstance(container, str) or container not in cls.CONTAINERS
                or not isinstance(label, str) or len(label) > 160
                or type(count) is not int or not 1 <= len(value["items"]) <= min(count, cls.MAX_ITEMS)):
            return None
        items = []
        for raw in value["items"]:
            if not isinstance(raw, dict):
                return None
            position, text, withheld = raw.get("position"), raw.get("text"), raw.get("withheld")
            if (raw.get("kind") not in ("row", "cell", "item") or type(withheld) is not bool
                    or position is not None and (type(position) is not int or position < 1)
                    or not isinstance(text, list) or len(text) > 6 or withheld and text
                    or any(not isinstance(t, str) or len(t) > 160 for t in text)):
                return None
            items.append(SelectedItem(raw["kind"], position, tuple(text), withheld))
        return cls(container, label, count, tuple(items))

    @classmethod
    def list_from_wire(cls, value: Any) -> tuple[Selection, ...]:
        """All of a valid list, or nothing. A partial selection could mislead."""
        if not isinstance(value, list) or len(value) > cls.MAX_CONTAINERS:
            return ()
        parsed = tuple(cls.from_wire(item) for item in value)
        return () if None in parsed else parsed


@dataclass(slots=True)
class AXElement:
    ref: int
    role: str
    label: str
    frame: tuple[float, float, float, float]  # x, y, w, h in points
    enabled: bool = True
    focused: bool = False
    secure: bool = False
    value_preview: str | None = None  # Always None when secure=True
    ambiguous: bool = False
    same_label: SameLabel | None = None
    detail: str | None = None  # Other visible text in a row. Untrusted.
    selected: bool = False

    def safe_summary(self) -> dict[str, Any]:
        """Return a privacy-safe summary that never leaks secure field values."""
        return {
            "ref": self.ref,
            "role": self.role,
            "label": self.label,
            "frame": list(self.frame),
            "enabled": self.enabled,
            "focused": self.focused,
            "secure": self.secure,
            "value": None if self.secure else self.value_preview,
        }
