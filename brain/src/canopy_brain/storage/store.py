"""Local storage primitives and volatile scratch data for notes and routines."""

from __future__ import annotations

import hmac
import json
import os
import secrets
import sqlite3
import tempfile
from copy import deepcopy
from pathlib import Path
from typing import TYPE_CHECKING

from ..routines import Routine

if TYPE_CHECKING:
    from ..memory_graph import MemoryGraph
    from .journal import ActionJournal

MAX_ROUTINES = 40
MAX_ROUTINE_BYTES = 8192
MAX_MEMORY_CHARS = 4000


def _open_database(path: str | Path) -> sqlite3.Connection:
    if str(path) != ":memory:":
        path = Path(path)
        path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
        fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            os.fchmod(fd, 0o600)
        finally:
            os.close(fd)
    conn = sqlite3.connect(str(path), check_same_thread=False)
    try:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=FULL")
        conn.execute("PRAGMA secure_delete=ON")
    except BaseException:
        conn.close()
        raise
    return conn


class _Comparisons:
    """Use a supplied local secret or a separate owner-only per-database key."""

    def __init__(self, path: str | Path, key: bytes | None) -> None:
        if key is None:
            key = secrets.token_bytes(32)
            if str(path) != ":memory:":
                key_path = Path(f"{path}.key")
                # Publish a complete key atomically, including on concurrent startup.
                if not key_path.exists():
                    with tempfile.NamedTemporaryFile(dir=key_path.parent) as candidate:
                        candidate.write(key)
                        candidate.flush()
                        os.fsync(candidate.fileno())
                        try:
                            os.link(candidate.name, key_path)
                        except FileExistsError:
                            pass
                fd = os.open(key_path, os.O_RDONLY | os.O_NOFOLLOW)
                with os.fdopen(fd, "rb") as existing:
                    if os.fstat(existing.fileno()).st_mode & 0o077:
                        raise PermissionError("Comparison key must be owner-only")
                    key = existing.read(33)
        if len(key) != 32:
            raise ValueError("Comparison key must be 32 bytes")
        self._key = key

    def ref(self, domain: str, value: str) -> str:
        return hmac.digest(self._key, f"{domain}\0{value}".encode(), "sha256").hex()


def _drop_legacy_tables(conn: sqlite3.Connection, tables: tuple[str, ...]) -> None:
    existing = {name for (name,) in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    with conn:
        for table in existing.intersection(tables):
            conn.execute(f"DROP TABLE {table}")
    if existing.intersection(tables):
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")


class PersistentStore:
    """Keep legacy free-form inputs in memory for the lifetime of this store."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        conn = _open_database(db_path)
        try:
            _drop_legacy_tables(conn, ("app_notes", "user_memory", "saved_routines"))
        finally:
            conn.close()
        self._notes: dict[str, str] = {}
        self._memory: dict[str, str] = {}
        self._routines: dict[str, Routine] = {}

    def close(self) -> None:
        self._notes.clear()
        self._memory.clear()
        self._routines.clear()

    def clear_history(self, journal: ActionJournal, graph: MemoryGraph) -> int:
        """Revoke continuation first, then clear ordinary history and scratch data."""
        removed = journal.clear_history()
        graph.purge_all()
        self.close()
        return removed

    def set_app_note(self, app_name: str, note: str) -> None:
        clean_app = app_name.strip().lower()
        if not clean_app:
            raise ValueError("app_name cannot be empty")
        if len(note) > 2000:
            raise ValueError("app note exceeds 2000 characters")
        self._notes[clean_app] = note.strip()

    def get_app_note(self, app_name: str) -> str | None:
        return self._notes.get(app_name.strip().lower())

    def set_memory(self, key: str, value: str) -> None:
        if len(value) > MAX_MEMORY_CHARS:
            raise ValueError(f"Memory entry exceeds {MAX_MEMORY_CHARS} characters")
        self._memory[key.strip().lower()] = value.strip()

    def get_all_memory(self) -> dict[str, str]:
        return dict(sorted(self._memory.items()))

    def save_routine(self, routine: Routine) -> None:
        key = routine.name.strip().lower()
        if not key:
            raise ValueError("Routine name cannot be empty")
        serialized = json.dumps(
            [routine.name, routine.target_app, routine.request_template,
             [[step.action, step.role, step.label, step.text] for step in routine.steps]]
        )
        if len(serialized.encode("utf-8")) > MAX_ROUTINE_BYTES:
            raise ValueError(f"Routine exceeds {MAX_ROUTINE_BYTES} byte limit")
        if key not in self._routines and len(self._routines) >= MAX_ROUTINES:
            raise ValueError(f"Routine limit reached ({MAX_ROUTINES})")
        self._routines[key] = deepcopy(routine)

    def load_routines(self) -> list[Routine]:
        return [deepcopy(routine) for _, routine in sorted(self._routines.items())]

    def delete_routine(self, name: str) -> bool:
        return self._routines.pop(name.strip().lower(), None) is not None
