"""Local SQLite WAL episodic app-workflow memory for Canopy Brain.
Stores verified AX paths, user app aliases, and successful routine trajectories locally
with TTL expiration and one-click forget/purge controls.
"""

from __future__ import annotations

import json
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class MemoryNode:
    node_id: int
    app_id: str
    kind: str  # "ax_locator" | "routine_trace" | "preference"
    key: str
    payload: dict[str, Any]
    confidence: float
    updated_at: float
    expires_at: float | None


class MemoryGraph:
    """100% local SQLite WAL memory store — never syncs to external servers."""

    def __init__(self, db_path: str | Path = ":memory:") -> None:
        self._db_path = str(db_path)
        self._conn = sqlite3.connect(self._db_path, check_same_thread=False)
        self._conn.execute("PRAGMA journal_mode=WAL;")
        self._conn.execute("PRAGMA synchronous=NORMAL;")
        self._init_schema()

    def _init_schema(self) -> None:
        self._conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS memory_nodes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                app_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                key TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                confidence REAL NOT NULL DEFAULT 1.0,
                updated_at REAL NOT NULL,
                expires_at REAL,
                UNIQUE(app_id, kind, key)
            );
            CREATE INDEX IF NOT EXISTS idx_memory_app_kind ON memory_nodes(app_id, kind);
            """
        )
        self._conn.commit()

    def remember(
        self,
        app_id: str,
        kind: str,
        key: str,
        payload: dict[str, Any],
        confidence: float = 1.0,
        ttl_seconds: float | None = None,
    ) -> None:
        now = time.time()
        expires = (now + ttl_seconds) if ttl_seconds is not None else None
        self._conn.execute(
            """
            INSERT INTO memory_nodes (app_id, kind, key, payload_json, confidence, updated_at, expires_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(app_id, kind, key) DO UPDATE SET
                payload_json = excluded.payload_json,
                confidence = excluded.confidence,
                updated_at = excluded.updated_at,
                expires_at = excluded.expires_at
            """,
            (app_id, kind, key, json.dumps(payload, sort_keys=True), float(confidence), now, expires),
        )
        self._conn.commit()

    def recall(self, app_id: str, kind: str | None = None, now: float | None = None) -> list[MemoryNode]:
        ts = time.time() if now is None else now
        if kind is not None:
            cur = self._conn.execute(
                """
                SELECT id, app_id, kind, key, payload_json, confidence, updated_at, expires_at
                FROM memory_nodes
                WHERE app_id = ? AND kind = ? AND (expires_at IS NULL OR expires_at > ?)
                ORDER BY confidence DESC, updated_at DESC
                """,
                (app_id, kind, ts),
            )
        else:
            cur = self._conn.execute(
                """
                SELECT id, app_id, kind, key, payload_json, confidence, updated_at, expires_at
                FROM memory_nodes
                WHERE app_id = ? AND (expires_at IS NULL OR expires_at > ?)
                ORDER BY confidence DESC, updated_at DESC
                """,
                (app_id, ts),
            )
        rows = cur.fetchall()
        return [
            MemoryNode(
                node_id=r[0],
                app_id=r[1],
                kind=r[2],
                key=r[3],
                payload=json.loads(r[4]),
                confidence=r[5],
                updated_at=r[6],
                expires_at=r[7],
            )
            for r in rows
        ]

    def prune_expired(self, now: float | None = None) -> int:
        ts = time.time() if now is None else now
        cur = self._conn.execute(
            "DELETE FROM memory_nodes WHERE expires_at IS NOT NULL AND expires_at <= ?",
            (ts,),
        )
        self._conn.commit()
        return cur.rowcount

    def forget_app(self, app_id: str) -> int:
        cur = self._conn.execute("DELETE FROM memory_nodes WHERE app_id = ?", (app_id,))
        self._conn.commit()
        return cur.rowcount

    def purge_all(self) -> int:
        cur = self._conn.execute("DELETE FROM memory_nodes")
        self._conn.commit()
        return cur.rowcount

    def close(self) -> None:
        self._conn.close()
