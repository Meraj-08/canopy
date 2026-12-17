"""Crash-safe SQLite WAL Action Journal mirroring CanopyCore's safety invariants.

Records action UUIDs, permit IDs, timestamps, and final outcomes without storing any raw
transcripts, note contents, or screenshots. On startup, `unresolved_count()` surfaces any
in-flight writes that were interrupted by a crash so they are reviewed rather than blindly replayed.
"""

from __future__ import annotations

import os
import sqlite3
import time
import uuid
from dataclasses import dataclass
from enum import Enum
from pathlib import Path


class JournalStatus(str, Enum):
    INTENT = "intent"
    DISPATCHED = "dispatched"
    VERIFIED = "verified"
    INCOMPLETE = "incomplete"
    UNCERTAIN = "uncertain"
    BLOCKED = "blocked"
    STOPPED = "stopped"


@dataclass(slots=True, frozen=True)
class JournalRecord:
    action_id: str
    session_id: str
    permit_id: str
    command_kind: str
    target_app: str
    status: JournalStatus
    created_at: float
    updated_at: float


class ActionJournal:
    """Owner-only (0600) SQLite WAL action journal."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self._conn = sqlite3.connect(str(db_path))
        self._conn.execute("PRAGMA journal_mode=WAL;")
        self._conn.execute("PRAGMA synchronous=FULL;")
        self._conn.execute(
            """
            CREATE TABLE IF NOT EXISTS action_journal (
                action_id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                permit_id TEXT NOT NULL,
                command_kind TEXT NOT NULL,
                target_app TEXT NOT NULL,
                status TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            )
            """
        )
        self._conn.commit()
        try:
            os.chmod(db_path, 0o600)
        except OSError:
            pass

    def close(self) -> None:
        self._conn.close()

    def record_intent(
        self,
        *,
        session_id: str,
        permit_id: str,
        command_kind: str,
        target_app: str,
        action_id: str | None = None,
    ) -> str:
        aid = action_id or uuid.uuid4().hex
        now = time.time()
        self._conn.execute(
            """
            INSERT INTO action_journal
            (action_id, session_id, permit_id, command_kind, target_app, status, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (aid, session_id, permit_id, command_kind, target_app, JournalStatus.INTENT.value, now, now),
        )
        self._conn.commit()
        return aid

    def mark(self, action_id: str, status: JournalStatus) -> None:
        now = time.time()
        self._conn.execute(
            "UPDATE action_journal SET status = ?, updated_at = ? WHERE action_id = ?",
            (status.value, now, action_id),
        )
        self._conn.commit()

    def unresolved_count(self) -> int:
        row = self._conn.execute(
            "SELECT COUNT(*) FROM action_journal WHERE status IN (?, ?)",
            (JournalStatus.INTENT.value, JournalStatus.DISPATCHED.value),
        ).fetchone()
        return int(row[0]) if row else 0

    def recent(self, limit: int = 20) -> list[JournalRecord]:
        rows = self._conn.execute(
            """
            SELECT action_id, session_id, permit_id, command_kind, target_app, status, created_at, updated_at
            FROM action_journal
            ORDER BY created_at DESC
            LIMIT ?
            """,
            (limit,),
        ).fetchall()
        return [
            JournalRecord(
                action_id=r[0],
                session_id=r[1],
                permit_id=r[2],
                command_kind=r[3],
                target_app=r[4],
                status=JournalStatus(r[5]),
                created_at=float(r[6]),
                updated_at=float(r[7]),
            )
            for r in rows
        ]
