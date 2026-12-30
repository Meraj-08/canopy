"""One-use Drive pauses. Only the original owner and client-held resume ID can open a row."""
from __future__ import annotations

import hmac
import json
import os
import time
from contextlib import closing, contextmanager
from pathlib import Path
from typing import Callable

from .store import _open_database

PAUSE_SECONDS = 30 * 60
REVIEW_AFTER_SECONDS = 5 * 60
_VERSION = b"canopy-drive-pause-v1"


class CheckpointStore:
    def __init__(self, path: Path, owner: str):
        try:
            from cryptography.hazmat.primitives.ciphers.aead import AESGCM
        except ImportError as exc:
            raise ValueError("Install canopy-brain[checkpoints] for durable pauses") from exc
        self.path = path
        self._owner = owner.encode()
        self._cipher = AESGCM
        with self._transaction() as db:
            db.execute("CREATE TABLE IF NOT EXISTS drive_pauses ("
                       "ref BLOB PRIMARY KEY, created REAL NOT NULL, sealed BLOB NOT NULL)")
            db.execute("DELETE FROM drive_pauses WHERE created <= ?", (time.time() - PAUSE_SECONDS,))

    @contextmanager
    def _transaction(self):
        with closing(_open_database(self.path)) as db, db:
            # Never sit on the session event loop for SQLite's default five-second wait.
            db.execute("PRAGMA busy_timeout = 50")
            yield db

    def _derive(self, domain: bytes, token: str) -> bytes:
        return hmac.digest(self._owner, _VERSION + domain + token.encode(), "sha256")

    def save(self, token: str, data: dict) -> None:
        created = time.time()
        ref = self._derive(b"ref", token)
        cipher = self._cipher(self._derive(b"key", token))
        nonce = os.urandom(12)
        raw = json.dumps([created, data], allow_nan=False).encode()
        sealed = nonce + cipher.encrypt(nonce, raw, _VERSION + ref)
        with self._transaction() as db:
            db.execute("DELETE FROM drive_pauses WHERE created <= ?", (created - PAUSE_SECONDS,))
            db.execute("INSERT INTO drive_pauses VALUES (?, ?, ?)", (ref, created, sealed))
            db.execute("DELETE FROM drive_pauses WHERE ref IN (SELECT ref FROM drive_pauses "
                       "ORDER BY created DESC, rowid DESC LIMIT -1 OFFSET 16)")

    def discard(self, token: str) -> None:
        with self._transaction() as db:
            db.execute("DELETE FROM drive_pauses WHERE ref = ?", (self._derive(b"ref", token),))

    def take(self, token: str, confirmed: bool, *,
             requires_confirmation: Callable[[dict], bool] | None = None) -> dict | None:
        from cryptography.exceptions import InvalidTag

        ref = self._derive(b"ref", token)
        # Serialize across server instances. Commit deletion before returning anything executable.
        with self._transaction() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT sealed FROM drive_pauses WHERE ref = ?", (ref,)).fetchone()
            if not row:
                return None
            sealed = row[0]
            data = None
            try:
                cipher = self._cipher(self._derive(b"key", token))
                raw = cipher.decrypt(sealed[:12], sealed[12:], _VERSION + ref)
                created, payload = json.loads(raw)
                age = time.time() - created
                if 0 <= age < PAUSE_SECONDS:
                    if not confirmed and (age >= REVIEW_AFTER_SECONDS or
                                          (requires_confirmation and requires_confirmation(payload))):
                        return None
                    data = payload
            except (InvalidTag, ValueError, TypeError):
                pass  # Consume unreadable rows, never reconstruct a task from partial data.
            db.execute("DELETE FROM drive_pauses WHERE ref = ?", (ref,))
            return data
