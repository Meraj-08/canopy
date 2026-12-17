"""Owner-only persistent SQLite store for AppNotes, UserMemory, and SavedRoutines."""

from __future__ import annotations

import json
import os
import sqlite3
import time
from pathlib import Path
from typing import Any

from ..routines import Routine, RoutineStep

MAX_ROUTINES = 40
MAX_ROUTINE_BYTES = 8192
MAX_MEMORY_CHARS = 4000


class PersistentStore:
    """Stores local app notes, user memory, and saved routines with strict size caps."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self._conn = sqlite3.connect(str(db_path))
        self._conn.execute("PRAGMA journal_mode=WAL;")
        self._conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS app_notes (
                app_name TEXT PRIMARY KEY,
                note TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS user_memory (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS saved_routines (
                name TEXT PRIMARY KEY,
                payload TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """
        )
        self._conn.commit()
        try:
            os.chmod(db_path, 0o600)
        except OSError:
            pass

    def close(self) -> None:
        self._conn.close()

    # App notes
    def set_app_note(self, app_name: str, note: str) -> None:
        clean_app = app_name.strip().lower()
        if not clean_app:
            raise ValueError("app_name cannot be empty")
        if len(note) > 2000:
            raise ValueError("app note exceeds 2000 characters")
        self._conn.execute(
            "INSERT OR REPLACE INTO app_notes (app_name, note, updated_at) VALUES (?, ?, ?)",
            (clean_app, note.strip(), time.time()),
        )
        self._conn.commit()

    def get_app_note(self, app_name: str) -> str | None:
        row = self._conn.execute(
            "SELECT note FROM app_notes WHERE app_name = ?",
            (app_name.strip().lower(),),
        ).fetchone()
        return str(row[0]) if row else None

    # User memory
    def set_memory(self, key: str, value: str) -> None:
        if len(value) > MAX_MEMORY_CHARS:
            raise ValueError(f"Memory entry exceeds {MAX_MEMORY_CHARS} characters")
        self._conn.execute(
            "INSERT OR REPLACE INTO user_memory (key, value, updated_at) VALUES (?, ?, ?)",
            (key.strip().lower(), value.strip(), time.time()),
        )
        self._conn.commit()

    def get_all_memory(self) -> dict[str, str]:
        rows = self._conn.execute("SELECT key, value FROM user_memory ORDER BY key").fetchall()
        return {str(k): str(v) for k, v in rows}

    # Saved routines (40 max, 8 KiB each)
    def save_routine(self, routine: Routine) -> None:
        key = routine.name.strip().lower()
        if not key:
            raise ValueError("Routine name cannot be empty")
        serialized = json.dumps(
            {
                "name": routine.name,
                "target_app": routine.target_app,
                "request_template": routine.request_template,
                "steps": [
                    {"action": s.action, "role": s.role, "label": s.label, "text": s.text}
                    for s in routine.steps
                ],
            },
            separators=(",", ":"),
        )
        if len(serialized.encode("utf-8")) > MAX_ROUTINE_BYTES:
            raise ValueError(f"Routine exceeds {MAX_ROUTINE_BYTES} byte limit")
        existing = self._conn.execute("SELECT 1 FROM saved_routines WHERE name = ?", (key,)).fetchone()
        if not existing:
            count = self._conn.execute("SELECT COUNT(*) FROM saved_routines").fetchone()[0]
            if count >= MAX_ROUTINES:
                raise ValueError(f"Routine limit reached ({MAX_ROUTINES})")
        self._conn.execute(
            "INSERT OR REPLACE INTO saved_routines (name, payload, updated_at) VALUES (?, ?, ?)",
            (key, serialized, time.time()),
        )
        self._conn.commit()

    def load_routines(self) -> list[Routine]:
        rows = self._conn.execute("SELECT payload FROM saved_routines ORDER BY name").fetchall()
        out: list[Routine] = []
        for (raw,) in rows:
            obj: dict[str, Any] = json.loads(raw)
            steps = [RoutineStep(**s) for s in obj.get("steps", [])]
            out.append(
                Routine(
                    name=obj["name"],
                    target_app=obj["target_app"],
                    request_template=obj["request_template"],
                    steps=steps,
                )
            )
        return out

    def delete_routine(self, name: str) -> bool:
        cur = self._conn.execute("DELETE FROM saved_routines WHERE name = ?", (name.strip().lower(),))
        self._conn.commit()
        return cur.rowcount > 0
