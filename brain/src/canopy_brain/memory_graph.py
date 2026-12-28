"""Local graph of capability observations and structural app/window metadata."""

from __future__ import annotations

import json
import math
import time
from dataclasses import asdict, dataclass
from enum import Enum
from pathlib import Path
from threading import RLock
from typing import Any

from .storage.store import _Comparisons, _drop_legacy_tables, _open_database


class Capability(str, Enum):
    INSPECT = "inspect"
    MOVE_WINDOW = "move_window"
    MINIMIZE = "minimize"
    EDIT_CONTENT = "edit_content"
    EXTERNAL_EFFECT = "external_effect"


_KINDS = {"ax_locator", "routine_trace", "preference", "capability"}
_ROLES = {"AXWindow", "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXToolbar"}
_LOCATORS = {"address_bar"}


@dataclass(frozen=True)
class MemoryNode:
    node_id: int
    app_id: str
    kind: str
    key: str
    payload: dict[str, Any]
    confidence: float
    updated_at: float
    expires_at: float | None
    window_id: str | None


class MemoryGraph:
    """Persist keyed app/window edges and a fixed vocabulary of observed capabilities."""

    def __init__(self, db_path: str | Path = ":memory:", *, comparison_key: bytes | None = None) -> None:
        self._lock = RLock()
        self._conn = _open_database(db_path)
        try:
            self._refs = _Comparisons(db_path, comparison_key)
            _drop_legacy_tables(self._conn, ("memory_nodes",))
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS capability_memory (
                    id INTEGER PRIMARY KEY, app_id TEXT NOT NULL, window_id TEXT NOT NULL,
                    kind TEXT NOT NULL, key TEXT NOT NULL, payload_json TEXT NOT NULL,
                    confidence REAL NOT NULL, updated_at REAL NOT NULL, expires_at REAL,
                    UNIQUE(app_id, window_id, kind, key)
                )
                """
            )
        except BaseException:
            self._conn.close()
            raise

    def record_capability(
        self, app_id: str, capability: Capability, *, verified: bool,
        window_id: str | None = None, ttl_seconds: float | None = None,
    ) -> None:
        if not isinstance(capability, Capability) or type(verified) is not bool:
            raise ValueError("A capability and its verification status are required")
        self._remember(app_id, window_id, "capability", capability.value,
                       {"verified": verified}, float(verified), ttl_seconds)

    def remember(
        self, app_id: str, kind: str, key: str, payload: dict[str, Any],
        confidence: float = 1.0, ttl_seconds: float | None = None,
    ) -> None:
        """Compatibility input for structural hints. Payload text is discarded."""
        role = payload.get("role")
        safe_payload = {"role": role} if kind == "ax_locator" and isinstance(role, str) and role in _ROLES else {}
        safe_key = key if kind == "ax_locator" and key in _LOCATORS else self._refs.ref("node", key)
        if kind not in _KINDS or kind == "capability":
            kind = "unknown"
        self._remember(app_id, None, kind, safe_key, safe_payload, confidence, ttl_seconds)

    def _remember(
        self, app_id: str, window_id: str | None, kind: str, key: str, payload: dict,
        confidence: float, ttl_seconds: float | None,
    ) -> None:
        now = time.time()
        expires = now + ttl_seconds if ttl_seconds is not None else None
        if not 0 <= confidence <= 1 or (expires is not None and not math.isfinite(expires)):
            raise ValueError("Invalid confidence or expiry")
        with self._lock, self._conn:
            self._conn.execute(
                """
                INSERT INTO capability_memory
                    (app_id, window_id, kind, key, payload_json, confidence, updated_at, expires_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(app_id, window_id, kind, key) DO UPDATE SET
                    payload_json=excluded.payload_json, confidence=excluded.confidence,
                    updated_at=excluded.updated_at, expires_at=excluded.expires_at
                """,
                (self._refs.ref("app", app_id), self._refs.ref("window", window_id) if window_id is not None else "",
                 kind, key, json.dumps(payload), confidence, now, expires),
            )

    def recall(self, app_id: str, kind: str | None = None, now: float | None = None) -> list[MemoryNode]:
        return self._nodes(self._refs.ref("app", app_id), kind, now)

    def inspect(self) -> list[dict]:
        return [asdict(node) for node in self._nodes()]

    def _nodes(
        self, app_ref: str | None = None, kind: str | None = None, now: float | None = None,
    ) -> list[MemoryNode]:
        with self._lock:
            # A clock rollback must not make a zero-lifetime update visible.
            at = time.time() if now is None else now
            rows = self._conn.execute(
                """
                SELECT id, app_id, kind, key, payload_json, confidence, updated_at, expires_at, window_id
                FROM capability_memory
                WHERE (? IS NULL OR app_id=?) AND (? IS NULL OR kind=?)
                    AND (expires_at IS NULL OR (updated_at<=? AND expires_at>?))
                ORDER BY confidence DESC, updated_at DESC, id
                """,
                (app_ref, app_ref, kind, kind, at, at),
            ).fetchall()
        return [MemoryNode(*row[:4], json.loads(row[4]), *row[5:8], row[8] or None) for row in rows]

    def prune_expired(self, now: float | None = None) -> int:
        with self._lock, self._conn:
            return self._conn.execute(
                "DELETE FROM capability_memory WHERE expires_at<=?", (time.time() if now is None else now,),
            ).rowcount

    def forget_app(self, app_id: str) -> int:
        with self._lock, self._conn:
            return self._conn.execute(
                "DELETE FROM capability_memory WHERE app_id=?", (self._refs.ref("app", app_id),),
            ).rowcount

    def purge_all(self) -> int:
        with self._lock, self._conn:
            return self._conn.execute("DELETE FROM capability_memory").rowcount

    def close(self) -> None:
        with self._lock:
            self._conn.close()
