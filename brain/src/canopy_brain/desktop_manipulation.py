"""General desktop manipulation validators, multi-monitor coordinate engine, and safe openers.

Mirrors the Swift CanopyBrainClient implementation 1:1 for deterministic offline validation:
1. Cross-window & cross-application drag-and-drop identity & safety checks
2. General visual/coordinate control for inaccessible elements (frame, bounds, AX-first, occlusion)
3. Complex keyboard/mouse modifiers + safe URL and folder opening validation
4. Canvas manipulation primitives (drag-draw, pan, zoom, resize, marquee) with safe bounds
5. Multi-monitor mixed-DPI coordinate conversion and strict display/Space resolution
"""

from __future__ import annotations

import hashlib
import ipaddress
import math
import os
import posixpath
import re
from dataclasses import dataclass
from typing import Any
from urllib.parse import urlparse

from .risk_words import RiskLabelMatcher

_RISK_MATCHER = RiskLabelMatcher()

_MODIFIER_ALIASES: dict[str, str] = {
    "cmd": "cmd",
    "command": "cmd",
    "meta": "cmd",
    "super": "cmd",
    "shift": "shift",
    "alt": "alt",
    "opt": "alt",
    "option": "alt",
    "ctrl": "ctrl",
    "control": "ctrl",
}
_MODIFIER_ORDER = ("ctrl", "alt", "shift", "cmd")
ALLOWED_MOUSE_BUTTONS = frozenset({"left", "right", "middle"})
ALLOWED_URL_SCHEMES = frozenset({"http", "https", "mailto"})
ALLOWED_ZOOM_MODIFIERS = frozenset({"cmd", "ctrl", "alt"})
ALLOWED_CANVAS_PAN_MODES = frozenset({"space", "middle", "scroll"})
PROTECTED_HOME_TOP_DIRS = frozenset({"Library", "Public", "Applications"})
_PROTECTED_HOME_TOP_DIRS_LOWER = frozenset(d.lower() for d in PROTECTED_HOME_TOP_DIRS)
PACKAGE_EXTENSIONS = frozenset({
    ".app", ".bundle", ".pkg", ".framework", ".kext",
    ".xcodeproj", ".xcworkspace", ".photoslibrary",
})
PROTECTED_BUNDLES = frozenset({
    "com.apple.securityagent",
    "com.apple.loginwindow",
    "com.apple.usernotificationcenter",
    "com.apple.universalaccessauthwarn",
    "com.apple.localauthentication.uiagent",
    "com.apple.coreservices.uiagent",
    "com.apple.screensaver.engine",
    "1password",
    "com.1password.1password",
    "bitwarden",
    "keepassxc",
    "keychain access",
    "keychainaccess",
    "passwords",
    "com.apple.passwords",
    "lastpass",
    "dashlane",
})
_BLOCKED_HOSTS = frozenset({
    "localhost",
    "localhost.localdomain",
    "0.0.0.0",
    "127.0.0.1",
    "::1",
    "169.254.169.254",
    "metadata.google.internal",
})
_HUMAN_CHECK_RE = re.compile(
    r"\b(captcha|recaptcha|hcaptcha|turnstile|i am not a robot|verify you are human|human verification)\b",
    re.IGNORECASE,
)


def is_protected_app(name: str | None) -> bool:
    if not name:
        return True
    low = name.strip().lower()
    if not low or low == "*":
        return True
    return any(p in low or low == p for p in PROTECTED_BUNDLES)


def parse_modifiers(raw: str | list[str] | tuple[str, ...] | None) -> tuple[str, ...]:
    """Canonicalize modifier names into ordered tuple ('ctrl','alt','shift','cmd').

    Raises ValueError on unknown or duplicate modifiers.
    """
    if raw is None:
        return ()
    if isinstance(raw, str):
        stripped = raw.strip()
        if not stripped:
            return ()
        parts = [p.strip() for p in stripped.split("+")]
    else:
        parts = [str(p).strip() for p in raw]
    seen: set[str] = set()
    for part in parts:
        if not part:
            raise ValueError("Empty modifier segment")
        canonical = _MODIFIER_ALIASES.get(part.lower())
        if canonical is None:
            raise ValueError(f"Unknown modifier: {part!r}")
        if canonical in seen:
            raise ValueError(f"Duplicate modifier: {canonical!r}")
        seen.add(canonical)
    return tuple(m for m in _MODIFIER_ORDER if m in seen)


def format_modifiers(mods: tuple[str, ...] | list[str]) -> str:
    return "+".join(parse_modifiers(mods))


# MARK: - 5. Multi-Monitor Coordinate Engine & Strict Display Resolution


@dataclass(slots=True, frozen=True)
class Rect:
    x: float
    y: float
    w: float
    h: float

    @property
    def min_x(self) -> float:
        return self.x

    @property
    def min_y(self) -> float:
        return self.y

    @property
    def max_x(self) -> float:
        return self.x + self.w

    @property
    def max_y(self) -> float:
        return self.y + self.h

    @property
    def mid_x(self) -> float:
        return self.x + self.w / 2.0

    @property
    def mid_y(self) -> float:
        return self.y + self.h / 2.0

    @property
    def is_valid(self) -> bool:
        return (
            all(math.isfinite(v) for v in (self.x, self.y, self.w, self.h))
            and self.w > 0
            and self.h > 0
        )

    def contains_point(self, px: float, py: float) -> bool:
        return (
            math.isfinite(px)
            and math.isfinite(py)
            and self.min_x <= px <= self.max_x
            and self.min_y <= py <= self.max_y
        )

    def contains_rect(self, other: Rect) -> bool:
        return (
            self.is_valid
            and other.is_valid
            and other.min_x >= self.min_x
            and other.min_y >= self.min_y
            and other.max_x <= self.max_x
            and other.max_y <= self.max_y
        )

    def intersects(self, other: Rect) -> bool:
        return (
            self.is_valid
            and other.is_valid
            and self.min_x < other.max_x
            and other.min_x < self.max_x
            and self.min_y < other.max_y
            and other.min_y < self.max_y
        )

    def intersection_area(self, other: Rect) -> float:
        if not self.intersects(other):
            return 0.0
        w = min(self.max_x, other.max_x) - max(self.min_x, other.min_x)
        h = min(self.max_y, other.max_y) - max(self.min_y, other.min_y)
        return max(0.0, w) * max(0.0, h)

    def inset(self, dx: float, dy: float) -> Rect:
        return Rect(self.x + dx, self.y + dy, self.w - 2 * dx, self.h - 2 * dy)


def cocoa_rect_to_ax(rect: Rect, primary_top: float) -> Rect:
    return Rect(rect.x, primary_top - rect.max_y, rect.w, rect.h)


def ax_rect_to_cocoa(rect: Rect, primary_top: float) -> Rect:
    return Rect(rect.x, primary_top - rect.max_y, rect.w, rect.h)


def cocoa_point_to_ax(x: float, y: float, primary_top: float) -> tuple[float, float]:
    return (x, primary_top - y)


def ax_point_to_cocoa(x: float, y: float, primary_top: float) -> tuple[float, float]:
    return (x, primary_top - y)


def normalize_rotation(degrees: int) -> int:
    mod = ((degrees % 360) + 360) % 360
    return mod if mod in (0, 90, 180, 270) else 0


@dataclass(slots=True, frozen=True)
class DisplaySpec:
    id: int
    cocoa_bounds: Rect
    cocoa_visible: Rect
    primary_top: float
    scale: float = 1.0
    rotation_degrees: int = 0
    is_primary: bool = False
    notch_top_inset: float = 0.0
    aux_top_left_cocoa: Rect | None = None
    aux_top_right_cocoa: Rect | None = None
    active_space_id: int | None = None
    is_fullscreen_space: bool = False

    @property
    def bounds(self) -> Rect:
        return cocoa_rect_to_ax(self.cocoa_bounds, self.primary_top)

    @property
    def work_area(self) -> Rect:
        work = cocoa_rect_to_ax(self.cocoa_visible, self.primary_top)
        notch = max(0.0, self.notch_top_inset)
        if notch > 0:
            safe_min_y = self.bounds.min_y + notch
            if work.min_y < safe_min_y:
                delta = safe_min_y - work.min_y
                work = Rect(work.x, safe_min_y, work.w, max(0.0, work.h - delta))
        return work

    @property
    def has_notch(self) -> bool:
        return (
            self.notch_top_inset > 0
            or self.aux_top_left_cocoa is not None
            or self.aux_top_right_cocoa is not None
        )

    @property
    def aux_top_left_ax(self) -> Rect | None:
        return cocoa_rect_to_ax(self.aux_top_left_cocoa, self.primary_top) if self.aux_top_left_cocoa else None

    @property
    def aux_top_right_ax(self) -> Rect | None:
        return cocoa_rect_to_ax(self.aux_top_right_cocoa, self.primary_top) if self.aux_top_right_cocoa else None

    def contains_point_safely(self, x: float, y: float) -> bool:
        b = self.bounds
        if not b.contains_point(x, y):
            return False
        if self.has_notch and self.notch_top_inset > 0:
            top_band = b.min_y + self.notch_top_inset
            if y < top_band:
                left = self.aux_top_left_ax
                right = self.aux_top_right_ax
                if left is not None or right is not None:
                    return (left is not None and left.contains_point(x, y)) or (
                        right is not None and right.contains_point(x, y)
                    )
                return False
        return True

    def ax_point_to_backing_pixel(
        self, x: float, y: float, crop_origin_px: tuple[float, float] = (0.0, 0.0)
    ) -> tuple[float, float]:
        b = self.bounds
        lx = x - b.min_x
        ly = y - b.min_y
        s = self.scale if self.scale > 0 else 1.0
        rot = normalize_rotation(self.rotation_degrees)
        if rot == 90:
            px, py = (b.h - ly) * s, lx * s
        elif rot == 180:
            px, py = (b.w - lx) * s, (b.h - ly) * s
        elif rot == 270:
            px, py = ly * s, (b.w - lx) * s
        else:
            px, py = lx * s, ly * s
        return (px - crop_origin_px[0], py - crop_origin_px[1])

    def backing_pixel_to_ax_point(
        self, px: float, py: float, crop_origin_px: tuple[float, float] = (0.0, 0.0)
    ) -> tuple[float, float]:
        b = self.bounds
        ax_px = px + crop_origin_px[0]
        ax_py = py + crop_origin_px[1]
        s = self.scale if self.scale > 0 else 1.0
        rot = normalize_rotation(self.rotation_degrees)
        if rot == 90:
            lx, ly = ax_py / s, b.h - ax_px / s
        elif rot == 180:
            lx, ly = b.w - ax_px / s, b.h - ax_py / s
        elif rot == 270:
            lx, ly = b.w - ax_py / s, ax_px / s
        else:
            lx, ly = ax_px / s, ax_py / s
        return (b.min_x + lx, b.min_y + ly)

    def normalized_to_ax_point(
        self, nx: float, ny: float, *, within_work_area: bool = True
    ) -> tuple[float, float] | None:
        if not (math.isfinite(nx) and math.isfinite(ny) and 0.0 <= nx <= 1.0 and 0.0 <= ny <= 1.0):
            return None
        area = self.work_area if within_work_area else self.bounds
        if not area.is_valid:
            return None
        return (area.min_x + nx * area.w, area.min_y + ny * area.h)

    def image_pixel_to_ax_point(
        self,
        px: float,
        py: float,
        image_size_px: tuple[float, float],
        window_bounds: Rect,
        *,
        window_crop: Rect | None = None,
        image_content: Rect | None = None,
    ) -> tuple[float, float] | None:
        iw, ih = image_size_px
        img_rect = Rect(0.0, 0.0, iw, ih)
        win_local = Rect(0.0, 0.0, window_bounds.w, window_bounds.h)
        crop = window_crop if window_crop is not None else win_local
        content = image_content if image_content is not None else img_rect
        if not (window_bounds.is_valid and img_rect.is_valid and crop.is_valid and content.is_valid):
            return None
        if not (win_local.contains_rect(crop) and img_rect.contains_rect(content)):
            return None
        if not (math.isfinite(px) and math.isfinite(py)):
            return None
        if not (content.min_x <= px < content.max_x and content.min_y <= py < content.max_y):
            return None
        ax_x = window_bounds.min_x + crop.min_x + (px - content.min_x) / content.w * crop.w
        ax_y = window_bounds.min_y + crop.min_y + (py - content.min_y) / content.h * crop.h
        if not self.bounds.contains_point(ax_x, ax_y):
            return None
        return (ax_x, ax_y)


@dataclass(slots=True, frozen=True)
class DisplayResolution:
    status: str  # "resolved" | "ambiguous" | "unavailable"
    display: DisplaySpec | None = None
    index: int | None = None
    reason: str = ""

    @property
    def ok(self) -> bool:
        return self.status == "resolved" and self.display is not None


class MultiDisplayLayout:
    """Strict multi-monitor topology and selector resolver with zero fallback to primary."""

    def __init__(self, displays: list[DisplaySpec] | tuple[DisplaySpec, ...]) -> None:
        self.displays = tuple(displays)

    def topology_revision(self) -> str:
        lines = ["canopy.topology.v1"]
        for d in self.displays:
            b, w = d.bounds, d.work_area
            lines.append(
                f"{d.id}|{b.x:.2f},{b.y:.2f},{b.w:.2f},{b.h:.2f}|"
                f"{w.x:.2f},{w.y:.2f},{w.w:.2f},{w.h:.2f}|"
                f"{d.scale:.2f}|{normalize_rotation(d.rotation_degrees)}|{d.is_primary}|"
                f"{d.active_space_id or 0}|{d.is_fullscreen_space}"
            )
        return hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest()[:16]

    def resolve_by_id(self, display_id: int) -> DisplayResolution:
        if display_id <= 0:
            return DisplayResolution("unavailable", reason="Display ID must be positive")
        matches = [(i, d) for i, d in enumerate(self.displays) if d.id == display_id]
        if len(matches) == 1:
            return DisplayResolution("resolved", matches[0][1], matches[0][0])
        if len(matches) > 1:
            return DisplayResolution("ambiguous", reason=f"Multiple displays share ID {display_id}")
        return DisplayResolution("unavailable", reason=f"Display {display_id} not connected")

    def resolve_at_point(self, x: float, y: float) -> DisplayResolution:
        if not self.displays:
            return DisplayResolution("unavailable", reason="No displays available")
        if not (math.isfinite(x) and math.isfinite(y)):
            return DisplayResolution("unavailable", reason="Coordinates must be finite")
        matches = [(i, d) for i, d in enumerate(self.displays) if d.bounds.contains_point(x, y)]
        if len(matches) == 1:
            return DisplayResolution("resolved", matches[0][1], matches[0][0])
        if len(matches) > 1:
            return DisplayResolution("ambiguous", reason="Point falls inside multiple displays")
        return DisplayResolution("unavailable", reason="Point lies outside all connected displays")

    def resolve_containing_window(self, window_bounds: Rect) -> DisplayResolution:
        if not self.displays:
            return DisplayResolution("unavailable", reason="No displays available")
        if not window_bounds.is_valid:
            return DisplayResolution("unavailable", reason="Window bounds invalid")
        center_matches = [
            (i, d) for i, d in enumerate(self.displays)
            if d.bounds.contains_point(window_bounds.mid_x, window_bounds.mid_y)
        ]
        if len(center_matches) == 1:
            return DisplayResolution("resolved", center_matches[0][1], center_matches[0][0])
        if len(center_matches) > 1:
            return DisplayResolution("ambiguous", reason="Window center lies in multiple displays")
        overlaps = [
            (d.bounds.intersection_area(window_bounds), i, d)
            for i, d in enumerate(self.displays)
            if d.bounds.intersection_area(window_bounds) > 0
        ]
        if not overlaps:
            return DisplayResolution("unavailable", reason="Window does not intersect any display")
        overlaps.sort(key=lambda item: item[0], reverse=True)
        if len(overlaps) >= 2 and abs(overlaps[0][0] - overlaps[1][0]) <= max(16.0, overlaps[0][0] * 0.05):
            return DisplayResolution("ambiguous", reason="Window spans multiple displays equally")
        return DisplayResolution("resolved", overlaps[0][2], overlaps[0][1])

    def resolve_selector(
        self,
        selector: str,
        *,
        window_bounds: Rect | None = None,
        required_space_id: int | None = None,
    ) -> DisplayResolution:
        if not self.displays:
            return DisplayResolution("unavailable", reason="No displays available")
        norm = " ".join(selector.strip().lower().split())
        if not norm:
            if window_bounds is None:
                return DisplayResolution("unavailable", reason="Display selector is required")
            res = self.resolve_containing_window(window_bounds)
        elif re.fullmatch(r"(?:display|monitor) [1-9][0-9]*", norm):
            idx = int(norm.split()[1])
            if 1 <= idx <= len(self.displays):
                res = DisplayResolution("resolved", self.displays[idx - 1], idx - 1)
            else:
                return DisplayResolution("unavailable", reason=f"Display index {idx} out of range")
        elif norm in {"primary", "primary display", "primary monitor", "main", "main display", "main monitor"}:
            primaries = [(i, d) for i, d in enumerate(self.displays) if d.is_primary]
            if len(primaries) == 1:
                res = DisplayResolution("resolved", primaries[0][1], primaries[0][0])
            elif not primaries:
                return DisplayResolution("unavailable", reason="No primary display identified")
            else:
                return DisplayResolution("ambiguous", reason="Multiple primary displays")
        elif norm in {"secondary", "secondary display", "secondary monitor"}:
            secondaries = [(i, d) for i, d in enumerate(self.displays) if not d.is_primary]
            if len(secondaries) == 1:
                res = DisplayResolution("resolved", secondaries[0][1], secondaries[0][0])
            elif not secondaries:
                return DisplayResolution("unavailable", reason="No secondary display connected")
            else:
                return DisplayResolution("ambiguous", reason="Multiple secondary displays exist")
        elif norm in {"left", "left display", "left monitor", "leftmost", "leftmost display", "leftmost monitor"}:
            res = self._resolve_edge(leftmost=True)
        elif norm in {"right", "right display", "right monitor", "rightmost", "rightmost display", "rightmost monitor"}:
            res = self._resolve_edge(leftmost=False)
        elif norm in {"middle", "middle display", "middle monitor", "center display", "center monitor"}:
            res = self._resolve_middle()
        else:
            return DisplayResolution("unavailable", reason=f"Unrecognized display selector: {selector!r}")

        if not res.ok or res.display is None:
            return res
        target = res.display
        if not target.work_area.is_valid:
            return DisplayResolution("unavailable", reason="Target display work area is empty")
        if target.is_fullscreen_space:
            return DisplayResolution("unavailable", reason="Target display is hosting a full-screen Space")
        if required_space_id is not None and target.active_space_id != required_space_id:
            return DisplayResolution("unavailable", reason="Target display Space mismatch")
        return res

    def _resolve_edge(self, *, leftmost: bool) -> DisplayResolution:
        if len(self.displays) < 2:
            return DisplayResolution("unavailable", reason="At least two displays required")
        ordered = sorted(
            enumerate(self.displays),
            key=lambda item: item[1].bounds.mid_x,
            reverse=not leftmost,
        )
        if abs(ordered[0][1].bounds.mid_x - ordered[1][1].bounds.mid_x) <= 10.0:
            return DisplayResolution("ambiguous", reason="Multiple displays share edge position")
        return DisplayResolution("resolved", ordered[0][1], ordered[0][0])

    def _resolve_middle(self) -> DisplayResolution:
        if len(self.displays) < 3:
            return DisplayResolution("unavailable", reason="At least three displays required for middle monitor")
        if len(self.displays) % 2 == 0:
            return DisplayResolution("ambiguous", reason="Even display count has no unique middle monitor")
        by_x = sorted(enumerate(self.displays), key=lambda item: item[1].bounds.mid_x)
        by_y = sorted(enumerate(self.displays), key=lambda item: item[1].bounds.mid_y)
        horiz = self._strictly_ordered([d.bounds for _, d in by_x], horizontal=True)
        vert = self._strictly_ordered([d.bounds for _, d in by_y], horizontal=False)
        mid_idx = len(self.displays) // 2
        if horiz and not vert:
            return DisplayResolution("resolved", by_x[mid_idx][1], by_x[mid_idx][0])
        if vert and not horiz:
            return DisplayResolution("resolved", by_y[mid_idx][1], by_y[mid_idx][0])
        if horiz and vert and by_x[mid_idx][0] == by_y[mid_idx][0]:
            return DisplayResolution("resolved", by_x[mid_idx][1], by_x[mid_idx][0])
        return DisplayResolution("ambiguous", reason="Display arrangement is ambiguous for middle monitor")

    @staticmethod
    def _strictly_ordered(rects: list[Rect], *, horizontal: bool) -> bool:
        for i in range(len(rects) - 1):
            a, b = rects[i], rects[i + 1]
            center_delta = (b.mid_x - a.mid_x) if horizontal else (b.mid_y - a.mid_y)
            if center_delta <= 10.0:
                return False
            cross_overlap = (
                min(a.max_y, b.max_y) - max(a.min_y, b.min_y)
                if horizontal
                else min(a.max_x, b.max_x) - max(a.min_x, b.min_x)
            )
            axis_overlap = (
                min(a.max_x, b.max_x) - max(a.min_x, b.min_x)
                if horizontal
                else min(a.max_y, b.max_y) - max(a.min_y, b.min_y)
            )
            min_span = min(a.w, b.w) if horizontal else min(a.h, b.h)
            if axis_overlap > min_span * 0.25 and cross_overlap <= 0:
                return False
        return True


# MARK: - 3. Safe URL and Folder Opening Validators


def _parse_noncanonical_ipv4(host: str) -> ipaddress.IPv4Address | None:
    """Parse WHATWG / BSD inet_aton 1-4 part decimal, octal (0...), or hex (0x...) IPv4 literals."""
    parts = host.split(".")
    if not (1 <= len(parts) <= 4) or any(not p for p in parts):
        return None
    numbers: list[int] = []
    for part in parts:
        if part.startswith(("0x", "0X")):
            digits = part[2:]
            if digits and not all(ch in "0123456789abcdefABCDEF" for ch in digits):
                return None
            val = int(digits, 16) if digits else 0
        elif len(part) > 1 and part.startswith("0"):
            if not all(ch in "01234567" for ch in part):
                return None
            val = int(part, 8)
        else:
            if not part.isascii() or not part.isdigit():
                return None
            val = int(part, 10)
        numbers.append(val)
    if any(n > 255 for n in numbers[:-1]):
        return None
    max_last = 1 << (8 * (5 - len(numbers)))
    if numbers[-1] >= max_last:
        return None
    addr_int = numbers[-1]
    for idx, n in enumerate(numbers[:-1]):
        addr_int += n << (8 * (3 - idx))
    return ipaddress.IPv4Address(addr_int)


def is_private_or_loopback_host(host: str) -> bool:
    clean = host.strip().strip("[]").lower().split("%", 1)[0].rstrip(".")
    if (
        not clean
        or clean in _BLOCKED_HOSTS
        or clean.endswith(".local")
        or clean.endswith(".internal")
        or clean.endswith(".localhost")
    ):
        return True
    try:
        ip = ipaddress.ip_address(clean)
        return ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_unspecified or ip.is_reserved
    except ValueError:
        ipv4 = _parse_noncanonical_ipv4(clean)
        if ipv4 is not None:
            return ipv4.is_private or ipv4.is_loopback or ipv4.is_link_local or ipv4.is_unspecified or ipv4.is_reserved
        return False


def validate_open_url(raw: str, *, allow_loopback: bool = False) -> tuple[bool, str]:
    """Validate an http/https/mailto URL. Returns (ok, normalized_url_or_reason)."""
    trimmed = raw.strip()
    if not trimmed:
        return False, "empty_url"
    if len(trimmed.encode("utf-8")) > 2048:
        return False, "url_too_long"
    if any(ord(ch) < 32 or ord(ch) == 127 or ch.isspace() for ch in trimmed):
        return False, "unsafe_url_characters"
    parsed = urlparse(trimmed)
    scheme = (parsed.scheme or "").lower()
    if scheme not in ALLOWED_URL_SCHEMES:
        return False, f"unsupported_scheme:{scheme or 'none'}"
    if parsed.username is not None or parsed.password is not None:
        return False, "url_credentials_forbidden"
    if scheme == "mailto":
        recipient = parsed.path.strip()
        parts = recipient.split("@")
        if len(parts) != 2 or not parts[0] or "." not in parts[1] or parts[1].startswith(".") or parts[1].endswith("."):
            return False, "invalid_mailto"
        return True, trimmed
    host = (parsed.hostname or "").lower()
    if not host or ".." in host or not host.isascii():
        return False, "invalid_url_host"
    if not allow_loopback and is_private_or_loopback_host(host):
        return False, f"private_or_loopback_host:{host}"
    return True, trimmed


def validate_open_folder(
    raw: str,
    *,
    home_dir: str,
    existing_dirs: set[str] | None = None,
    symlinks: dict[str, str] | None = None,
    packages: set[str] | None = None,
) -> tuple[bool, str]:
    """Validate a local folder confined strictly inside home_dir without symlinks or traversal.

    When existing_dirs is provided, operates deterministically offline against the supplied sets.
    """
    trimmed = raw.strip()
    if not trimmed:
        return False, "empty_folder_path"
    if len(trimmed.encode("utf-8")) > 1024:
        return False, "folder_path_too_long"
    if any(ord(ch) < 32 or ord(ch) == 127 or ch == "\x00" for ch in trimmed):
        return False, "unsafe_folder_characters"
    norm_home = home_dir.rstrip("/") or "/"
    if trimmed == "~":
        expanded = norm_home
    elif trimmed.startswith("~/"):
        expanded = norm_home + "/" + trimmed[2:]
    else:
        expanded = trimmed
    if not expanded.startswith("/"):
        return False, "folder_outside_home"
    raw_segments = [seg for seg in expanded.split("/") if seg]
    if ".." in raw_segments or "." in raw_segments:
        return False, "folder_traversal_forbidden"
    canonical = "/" + "/".join(raw_segments) if raw_segments else "/"
    if canonical != norm_home and not canonical.startswith(norm_home + "/"):
        return False, "folder_outside_home"
    if canonical != norm_home:
        rel_parts = canonical[len(norm_home) + 1 :].split("/")
        if rel_parts[0].lower() in _PROTECTED_HOME_TOP_DIRS_LOWER:
            return False, f"protected_folder:{rel_parts[0]}"
        if any(part.startswith(".") for part in rel_parts):
            return False, "hidden_folder_protected"

    # Package / bundle check on target and ancestors inside home
    pkg_set = packages or set()
    sym_map = symlinks or {}
    check_path = canonical
    while len(check_path) > len(norm_home):
        if check_path in sym_map:
            return False, "folder_symlink_forbidden"
        if check_path in pkg_set or any(check_path.lower().endswith(ext) for ext in PACKAGE_EXTENSIONS):
            return False, "folder_package_forbidden"
        parent = posixpath.dirname(check_path)
        if parent == check_path:
            break
        check_path = parent

    if existing_dirs is not None:
        if canonical in sym_map:
            return False, "folder_symlink_forbidden"
        if canonical not in existing_dirs:
            return False, "folder_not_found"
        return True, canonical

    # Live filesystem fallback when no virtual set was supplied
    if os.path.islink(canonical):
        return False, "folder_symlink_forbidden"
    real = os.path.realpath(canonical)
    if real != canonical:
        return False, "folder_symlink_forbidden"
    if not os.path.isdir(canonical):
        return False, "folder_not_found"
    return True, canonical


# MARK: - 1. Cross-Window & Cross-Application Drag Validation


@dataclass(slots=True, frozen=True)
class WindowIdentitySpec:
    bundle_id: str
    pid: int
    window_id: int
    bounds: Rect
    document_path: str | None = None
    display_id: int | None = None
    capture_generation: int = 0

    @property
    def is_strict(self) -> bool:
        return (
            not is_protected_app(self.bundle_id)
            and self.pid > 0
            and self.window_id > 0
            and self.bounds.is_valid
        )


@dataclass(slots=True, frozen=True)
class CrossDragValidation:
    ok: bool
    reason: str
    is_cross_window: bool = False
    is_cross_app: bool = False
    requires_confirmation: bool = False


def validate_cross_drag(
    source: WindowIdentitySpec,
    destination: WindowIdentitySpec,
    start: tuple[float, float],
    end: tuple[float, float],
    *,
    modifiers: tuple[str, ...] | list[str] = (),
    allow_cross_app: bool = False,
) -> CrossDragValidation:
    if is_protected_app(source.bundle_id) or is_protected_app(destination.bundle_id):
        return CrossDragValidation(False, "protected_app_drag_forbidden")
    if not source.is_strict or not destination.is_strict:
        return CrossDragValidation(False, "strict_window_identity_required")
    try:
        canon_mods = parse_modifiers(modifiers)
    except ValueError as exc:
        return CrossDragValidation(False, f"invalid_modifiers:{exc}")
    is_cross_app = (
        source.bundle_id.casefold() != destination.bundle_id.casefold() or source.pid != destination.pid
    )
    is_cross_window = is_cross_app or source.window_id != destination.window_id
    if is_cross_app and not allow_cross_app:
        return CrossDragValidation(False, "cross_app_drag_requires_authorization", is_cross_window, is_cross_app)
    if not source.bounds.contains_point(*start):
        return CrossDragValidation(False, "drag_start_outside_source_window", is_cross_window, is_cross_app)
    if not destination.bounds.contains_point(*end):
        return CrossDragValidation(False, "drag_end_outside_destination_window", is_cross_window, is_cross_app)
    dist = math.hypot(end[0] - start[0], end[1] - start[1])
    if dist < 2.0 or dist > 6000.0:
        return CrossDragValidation(False, "drag_distance_out_of_bounds", is_cross_window, is_cross_app)
    needs_confirm = is_cross_app or (
        is_cross_window and (source.document_path != destination.document_path or bool(canon_mods))
    )
    return CrossDragValidation(True, "ok", is_cross_window, is_cross_app, needs_confirm)


# MARK: - 2. Visual Coordinate Validation


@dataclass(slots=True, frozen=True)
class VisualCoordinateSpec:
    bundle_id: str
    window_id: int
    window_bounds: Rect
    display_id: int
    image_size_px: tuple[float, float]
    frame_seq: int
    capture_generation: int
    layout_revision: int
    frame_ts: float
    pixel_point: tuple[float, float]
    operation: str  # "click" | "double" | "triple" | "right" | "middle" | "move" | "drag" | "scroll"
    description: str
    end_pixel_point: tuple[float, float] | None = None
    dx: int = 0
    dy: int = 0
    steps: int = 8
    modifiers: tuple[str, ...] = ()


@dataclass(slots=True, frozen=True)
class VisualVerificationSnapshot:
    bundle_id: str
    window_id: int
    window_bounds: Rect
    display_id: int
    display_scale: float
    capture_generation: int
    layout_revision: int
    now_ts: float
    is_unobscured: bool = True
    has_secure_control: bool = False
    hit_is_named_interactive_ax: bool = False
    hit_is_secure: bool = False
    frame_pixels_unchanged: bool = True
    target_is_frontmost: bool = True


def validate_visual_coordinate(
    spec: VisualCoordinateSpec,
    snapshot: VisualVerificationSnapshot,
    layout: MultiDisplayLayout,
    *,
    max_frame_age_s: float = 1.5,
) -> tuple[bool, str, tuple[float, float] | None, tuple[float, float] | None]:
    if is_protected_app(spec.bundle_id):
        return False, "protected_app", None, None
    if spec.window_id <= 0 or spec.frame_seq <= 0 or spec.capture_generation <= 0:
        return False, "missing_bound_frame", None, None
    desc = spec.description.strip()
    if not desc or len(desc) > 96 or any(ord(c) < 32 or ord(c) == 127 for c in desc):
        return False, "invalid_description", None, None
    if _HUMAN_CHECK_RE.search(desc):
        return False, "human_verification_blocked", None, None
    if not snapshot.target_is_frontmost:
        return False, "window_not_frontmost", None, None
    if snapshot.has_secure_control or snapshot.hit_is_secure:
        return False, "secure_control_blocked", None, None
    if not snapshot.is_unobscured:
        return False, "target_obscured", None, None
    if snapshot.capture_generation != spec.capture_generation or snapshot.layout_revision != spec.layout_revision:
        return False, "stale_generation_or_layout", None, None
    if not snapshot.frame_pixels_unchanged:
        return False, "frame_pixels_changed", None, None
    if snapshot.now_ts < spec.frame_ts or (snapshot.now_ts - spec.frame_ts) > max_frame_age_s:
        return False, "frame_expired", None, None
    if (
        snapshot.bundle_id != spec.bundle_id
        or snapshot.window_id != spec.window_id
        or snapshot.display_id != spec.display_id
        or snapshot.window_bounds != spec.window_bounds
    ):
        return False, "scope_changed", None, None
    if snapshot.hit_is_named_interactive_ax:
        return False, "ax_control_available_use_semantic", None, None

    disp_res = layout.resolve_by_id(spec.display_id)
    if not disp_res.ok or disp_res.display is None:
        return False, "display_unavailable", None, None
    display = disp_res.display
    if abs(display.scale - snapshot.display_scale) > 1e-3:
        return False, "display_scale_changed", None, None
    if not display.bounds.contains_rect(spec.window_bounds):
        return False, "window_outside_display", None, None

    start_ax = display.image_pixel_to_ax_point(
        spec.pixel_point[0], spec.pixel_point[1], spec.image_size_px, spec.window_bounds
    )
    if start_ax is None or not display.contains_point_safely(*start_ax):
        return False, "start_coordinate_out_of_bounds", None, None

    try:
        parse_modifiers(spec.modifiers)
    except ValueError:
        return False, "invalid_modifiers", None, None

    end_ax: tuple[float, float] | None = None
    if spec.operation == "drag":
        if spec.end_pixel_point is None:
            return False, "missing_drag_end", None, None
        end_ax = display.image_pixel_to_ax_point(
            spec.end_pixel_point[0], spec.end_pixel_point[1], spec.image_size_px, spec.window_bounds
        )
        if end_ax is None or not display.contains_point_safely(*end_ax):
            return False, "end_coordinate_out_of_bounds", None, None
        dist = math.hypot(end_ax[0] - start_ax[0], end_ax[1] - start_ax[1])
        if dist < 2.0 or dist > 6000.0:
            return False, "drag_distance_out_of_bounds", None, None
    elif spec.operation == "scroll":
        if (spec.dx == 0 and spec.dy == 0) or abs(spec.dx) > 4000 or abs(spec.dy) > 4000 or not (1 <= spec.steps <= 120):
            return False, "scroll_out_of_bounds", None, None

    return True, "ok", start_ax, end_ax


# MARK: - 4. Canvas Manipulation Validator


@dataclass(slots=True, frozen=True)
class CanvasSurfaceSpec:
    bundle_id: str
    window_id: int
    window_bounds: Rect
    canvas_bounds: Rect
    safe_inset: float = 2.0

    @property
    def safe_rect(self) -> Rect:
        return self.canvas_bounds.inset(max(0.0, self.safe_inset), max(0.0, self.safe_inset))


def validate_canvas_operation(
    surface: CanvasSurfaceSpec,
    op: str,
    *,
    points: list[tuple[float, float]] | None = None,
    start: tuple[float, float] | None = None,
    end: tuple[float, float] | None = None,
    anchor: tuple[float, float] | None = None,
    delta: float = 0.0,
    steps: int = 6,
    modifiers: tuple[str, ...] | list[str] = (),
    pan_mode: str = "space",
    layout: MultiDisplayLayout | None = None,
) -> tuple[bool, str, bool]:
    """Validate a canvas primitive against strict safe bounds.

    Returns (ok, reason, requires_confirmation).
    """
    if is_protected_app(surface.bundle_id):
        return False, "protected_app", False
    if surface.window_id <= 0 or not surface.window_bounds.is_valid:
        return False, "strict_window_identity_required", False
    if not surface.canvas_bounds.is_valid or surface.canvas_bounds.w < 16 or surface.canvas_bounds.h < 16:
        return False, "invalid_canvas_bounds", False
    if not surface.window_bounds.contains_rect(surface.canvas_bounds):
        return False, "canvas_outside_window", False
    safe = surface.safe_rect
    if not safe.is_valid:
        return False, "canvas_safe_rect_empty", False
    if layout is not None:
        res = layout.resolve_containing_window(surface.canvas_bounds)
        if not res.ok or res.display is None or not res.display.bounds.contains_rect(surface.canvas_bounds):
            return False, "canvas_outside_display", False
    try:
        canon_mods = parse_modifiers(modifiers)
    except ValueError:
        return False, "invalid_modifiers", False

    if op == "draw":
        if not points or not (2 <= len(points) <= 256):
            return False, "draw_points_out_of_range", False
        if not all(safe.contains_point(x, y) for x, y in points):
            return False, "draw_point_outside_canvas", False
        length = sum(math.hypot(points[i][0] - points[i - 1][0], points[i][1] - points[i - 1][1]) for i in range(1, len(points)))
        if length < 2.0 or length > 6000.0:
            return False, "draw_length_out_of_bounds", False
        return True, "ok", True

    if op == "pan":
        if start is None or end is None or not (safe.contains_point(*start) and safe.contains_point(*end)):
            return False, "pan_outside_canvas", False
        if pan_mode not in ALLOWED_CANVAS_PAN_MODES:
            return False, "invalid_pan_mode", False
        dist = math.hypot(end[0] - start[0], end[1] - start[1])
        if dist < 2.0 or dist > 6000.0:
            return False, "pan_distance_out_of_bounds", False
        return True, "ok", False

    if op == "zoom":
        if anchor is None or not safe.contains_point(*anchor):
            return False, "zoom_anchor_outside_canvas", False
        if not math.isfinite(delta) or delta == 0.0 or abs(delta) > 2000.0:
            return False, "zoom_delta_out_of_bounds", False
        if not (1 <= steps <= 60):
            return False, "zoom_steps_out_of_bounds", False
        if len(canon_mods) != 1 or canon_mods[0] not in ALLOWED_ZOOM_MODIFIERS:
            return False, "zoom_requires_cmd_ctrl_or_alt", False
        return True, "ok", False

    if op == "resize":
        if start is None or end is None or not (safe.contains_point(*start) and safe.contains_point(*end)):
            return False, "resize_outside_canvas", False
        dist = math.hypot(end[0] - start[0], end[1] - start[1])
        if dist < 2.0 or dist > 6000.0:
            return False, "resize_distance_out_of_bounds", False
        return True, "ok", True

    if op == "marquee":
        if start is None or end is None or not (safe.contains_point(*start) and safe.contains_point(*end)):
            return False, "marquee_outside_canvas", False
        if max(abs(end[0] - start[0]), abs(end[1] - start[1])) < 2.0:
            return False, "marquee_too_small", False
        return True, "ok", False

    return False, f"unknown_canvas_op:{op}", False
