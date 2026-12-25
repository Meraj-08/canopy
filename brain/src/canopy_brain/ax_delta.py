"""Compact AX observation delta/diff encoding with automatic full-snapshot fallback.

Avoids resending unchanged AX controls in full JSON on every consecutive turn.
Any window/app/display/scale/scan change, observation rewind, size regression,
or digest/base mismatch automatically falls back to a full snapshot so the
planner and client can never drift out of sync.
"""

from __future__ import annotations

import hashlib
import json
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from typing import Any


AX_DELTA_VERSION = 1


class AXDeltaDesyncError(ValueError):
    """Raised when an AX delta cannot be applied cleanly to the current baseline."""


@dataclass(slots=True, frozen=True)
class AXSnapshotKey:
    """Window/display identity tuple; any change invalidates the delta baseline."""

    app: str | None = None
    window_id: int | None = None
    display_id: int | None = None
    display_scale: float | None = None
    scan_status: str = "complete"
    transient_layer: str = ""


def _canonical_json(obj: Any) -> str:
    return json.dumps(obj, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def compute_controls_digest(controls: Sequence[Mapping[str, Any]]) -> str:
    """Return a short deterministic SHA-256 digest of a controls list."""
    ordered = sorted(controls, key=lambda c: int(c["ref"]))
    return hashlib.sha256(_canonical_json(ordered).encode("utf-8")).hexdigest()[:16]


def _normalize_controls(controls: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    seen: set[int] = set()
    for raw in controls:
        if not isinstance(raw, Mapping) or "ref" not in raw:
            raise ValueError("Each AX control must be a mapping with an integer 'ref'")
        ref = raw["ref"]
        if type(ref) is not int:
            raise ValueError("AX control 'ref' must be an int")
        if ref in seen:
            raise ValueError(f"Duplicate AX control ref: {ref}")
        seen.add(ref)
        out.append(dict(raw))
    out.sort(key=lambda c: c["ref"])
    return out


class AXDeltaEncoder:
    """Encodes consecutive AX control lists as full snapshots or compact deltas."""

    def __init__(self) -> None:
        self._last_key: AXSnapshotKey | None = None
        self._last_observation_id: int | None = None
        self._last_digest: str | None = None
        self._last_by_ref: dict[int, dict[str, Any]] = {}
        self.full_count: int = 0
        self.delta_count: int = 0

    def reset(self) -> None:
        """Drop the cached baseline so the next encoding emits a full snapshot."""
        self._last_key = None
        self._last_observation_id = None
        self._last_digest = None
        self._last_by_ref = {}

    def encode(
        self,
        *,
        observation_id: int,
        key: AXSnapshotKey,
        controls: Sequence[Mapping[str, Any]],
        force_full: bool = False,
    ) -> dict[str, Any]:
        normalized = _normalize_controls(controls)
        by_ref = {c["ref"]: c for c in normalized}
        digest = compute_controls_digest(normalized)

        can_delta = (
            not force_full
            and self._last_key is not None
            and self._last_key == key
            and self._last_observation_id is not None
            and observation_id > self._last_observation_id
            and self._last_digest is not None
        )

        full_payload: dict[str, Any] = {
            "v": AX_DELTA_VERSION,
            "mode": "full",
            "observation_id": observation_id,
            "digest": digest,
            "controls": normalized,
        }

        if can_delta:
            added: list[dict[str, Any]] = []
            updated: list[dict[str, Any]] = []
            removed: list[int] = []

            prev = self._last_by_ref
            for ref, ctrl in by_ref.items():
                old = prev.get(ref)
                if old is None:
                    added.append(ctrl)
                elif _canonical_json(old) != _canonical_json(ctrl):
                    updated.append(ctrl)
            for ref in sorted(prev):
                if ref not in by_ref:
                    removed.append(ref)

            delta_payload: dict[str, Any] = {
                "v": AX_DELTA_VERSION,
                "mode": "delta",
                "base_observation_id": self._last_observation_id,
                "base_digest": self._last_digest,
                "observation_id": observation_id,
                "digest": digest,
                "added": added,
                "updated": updated,
                "removed": removed,
            }

            # Only emit a delta when it is strictly smaller than the full snapshot.
            if len(_canonical_json(delta_payload)) < len(_canonical_json(full_payload)):
                self._commit(observation_id, key, digest, by_ref)
                self.delta_count += 1
                return delta_payload

        self._commit(observation_id, key, digest, by_ref)
        self.full_count += 1
        return full_payload

    def _commit(
        self,
        observation_id: int,
        key: AXSnapshotKey,
        digest: str,
        by_ref: dict[int, dict[str, Any]],
    ) -> None:
        self._last_key = key
        self._last_observation_id = observation_id
        self._last_digest = digest
        self._last_by_ref = {ref: dict(ctrl) for ref, ctrl in by_ref.items()}


class AXDeltaDecoder:
    """Reconstructs full AX control lists from full snapshots or compact deltas.

    Raises ``AXDeltaDesyncError`` on any missing baseline, observation gap,
    digest mismatch, or malformed entry so the caller falls back to a full snapshot.
    """

    def __init__(self) -> None:
        self._observation_id: int | None = None
        self._digest: str | None = None
        self._by_ref: dict[int, dict[str, Any]] = {}

    def reset(self) -> None:
        self._observation_id = None
        self._digest = None
        self._by_ref = {}

    @property
    def observation_id(self) -> int | None:
        return self._observation_id

    @property
    def digest(self) -> str | None:
        return self._digest

    def decode(self, payload: Mapping[str, Any]) -> list[dict[str, Any]]:
        if not isinstance(payload, Mapping):
            raise AXDeltaDesyncError("AX payload must be a mapping")
        version = payload.get("v", AX_DELTA_VERSION)
        if version != AX_DELTA_VERSION:
            raise AXDeltaDesyncError(f"Unsupported AX delta version: {version!r}")

        mode = payload.get("mode")
        obs_id = payload.get("observation_id")
        expected_digest = payload.get("digest")
        if type(obs_id) is not int or not isinstance(expected_digest, str) or not expected_digest:
            raise AXDeltaDesyncError("AX payload missing observation_id or digest")

        if mode == "full":
            raw_controls = payload.get("controls")
            if not isinstance(raw_controls, list):
                raise AXDeltaDesyncError("Full AX snapshot missing 'controls' list")
            try:
                controls = _normalize_controls(raw_controls)
            except ValueError as exc:
                raise AXDeltaDesyncError(str(exc)) from exc
            actual_digest = compute_controls_digest(controls)
            if actual_digest != expected_digest:
                raise AXDeltaDesyncError(
                    f"Full AX snapshot digest mismatch: {actual_digest} != {expected_digest}"
                )
            self._observation_id = obs_id
            self._digest = actual_digest
            self._by_ref = {c["ref"]: dict(c) for c in controls}
            return [dict(c) for c in controls]

        if mode == "delta":
            if self._observation_id is None or self._digest is None:
                raise AXDeltaDesyncError("Received AX delta without a baseline snapshot")
            base_obs_id = payload.get("base_observation_id")
            base_digest = payload.get("base_digest")
            if base_obs_id != self._observation_id or base_digest != self._digest:
                raise AXDeltaDesyncError(
                    f"AX delta base mismatch: got ({base_obs_id}, {base_digest}), "
                    f"expected ({self._observation_id}, {self._digest})"
                )

            removed = payload.get("removed", [])
            updated = payload.get("updated", [])
            added = payload.get("added", [])
            if not (isinstance(removed, list) and isinstance(updated, list) and isinstance(added, list)):
                raise AXDeltaDesyncError("AX delta lists must be arrays")

            next_by_ref = {ref: dict(ctrl) for ref, ctrl in self._by_ref.items()}

            for ref in removed:
                if type(ref) is not int or ref not in next_by_ref:
                    raise AXDeltaDesyncError(f"AX delta removed unknown ref: {ref!r}")
                del next_by_ref[ref]

            for entry in updated:
                if not isinstance(entry, Mapping) or type(entry.get("ref")) is not int:
                    raise AXDeltaDesyncError("AX delta updated entry missing int 'ref'")
                ref = entry["ref"]
                if ref not in next_by_ref:
                    raise AXDeltaDesyncError(f"AX delta updated unknown ref: {ref}")
                next_by_ref[ref] = dict(entry)

            for entry in added:
                if not isinstance(entry, Mapping) or type(entry.get("ref")) is not int:
                    raise AXDeltaDesyncError("AX delta added entry missing int 'ref'")
                ref = entry["ref"]
                if ref in next_by_ref:
                    raise AXDeltaDesyncError(f"AX delta added already-existing ref: {ref}")
                next_by_ref[ref] = dict(entry)

            controls = sorted(next_by_ref.values(), key=lambda c: c["ref"])
            actual_digest = compute_controls_digest(controls)
            if actual_digest != expected_digest:
                raise AXDeltaDesyncError(
                    f"AX delta post-image digest mismatch: {actual_digest} != {expected_digest}"
                )

            self._observation_id = obs_id
            self._digest = actual_digest
            self._by_ref = next_by_ref
            return [dict(c) for c in controls]

        raise AXDeltaDesyncError(f"Unknown AX payload mode: {mode!r}")


__all__ = [
    "AXDeltaDecoder",
    "AXDeltaDesyncError",
    "AXDeltaEncoder",
    "AXSnapshotKey",
    "AX_DELTA_VERSION",
    "compute_controls_digest",
]
