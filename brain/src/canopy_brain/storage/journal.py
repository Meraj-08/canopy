"""Crash-safe, redacted receipts and reconciliation warnings."""

from __future__ import annotations

import json
import time
import uuid
from dataclasses import asdict, dataclass
from enum import Enum
from pathlib import Path
from threading import RLock

from ..commands import CommandKind
from .store import _Comparisons, _open_database


class JournalStatus(str, Enum):
    INTENT = "intent"
    DISPATCHED = "dispatched"
    VERIFIED = "verified"
    INCOMPLETE = "incomplete"
    UNCERTAIN = "uncertain"
    BLOCKED = "blocked"
    STOPPED = "stopped"
    NOT_SENT = "not_sent"


# After the dispatch boundary, only explicit reconciliation can resolve doubt.
_UNRESOLVED = ("intent", "dispatched", "incomplete", "uncertain", "stopped")
_WARNING = "The effect may have occurred. Check the destination before repeating it."
_ACTIONS = {kind.value for kind in CommandKind} | {
    "app.switch", "app.open", "ax.invoke", "draw.box", "screen.capture",
    "fs.list", "fs.move", "system.dnd", "window.restore",
    "mail.read_quotes", "spreadsheet.preview", "spreadsheet.save", "schedule.read_dates",
    "calendar.check_availability", "calendar.preview_event", "calendar.save", "mail.preview_reply", "mail.send",
}
_REASONS = {
    "recorded", "navigation_reply", "accepted", "verified", "not_sent", "timeout", "cancelled", "unsupported",
    "partial_effect", "unknown_effect", "state_changed", "reconciled", "permission_revoked",
}
_ROUTES = {
    "local", "fake", "ollama", "lmstudio", "vllm", "openai", "anthropic",
    "gemini", "openrouter",
}
_COLUMNS = (
    "action_id, session_id, permit_id, command_kind, target_app, status, "
    "created_at, updated_at, reason, route, elapsed_ms, cost_usd, effect_ref, window_ref"
)
_WARNING_FILTER = "status IN (?, ?, ?, ?, ?)"


def _metric(value: float | None) -> float | None:
    if type(value) in (float, int) and 0 <= value <= 1e100:
        return float(value)
    return None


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
    reason: str
    route: str
    elapsed_ms: float | None
    cost_usd: float | None
    effect_ref: str | None
    window_ref: str | None


class UnresolvedWrite(ValueError):
    """A live desktop write may overlap an earlier attempt."""

    def __init__(self, journal: ActionJournal, action: str, kind: str):
        self.journal, self.action, self.kind = journal, action, kind


class ActionJournal:
    """Owner-only SQLite journal. Callers supply raw comparison inputs transiently."""

    def __init__(self, db_path: Path, *, comparison_key: bytes | None = None) -> None:
        self.db_path = db_path
        self._lock = RLock()
        self._conn = _open_database(db_path)
        try:
            self._conn.execute("PRAGMA busy_timeout = 50")
            # _Comparisons normally creates a missing key. A new key cannot
            # match already-redacted targets. Legacy plaintext rows can still
            # be migrated because their identities have not yet been keyed.
            if (comparison_key is None and str(db_path) != ":memory:"
                    and not Path(f"{db_path}.key").exists()
                    and any(row[1] == "visible" for row in self._conn.execute("PRAGMA table_info(action_journal)"))
                    and self.unresolved_count()):
                raise PermissionError("Missing comparison key for pending actions")
            self._refs = _Comparisons(db_path, comparison_key)
            self._init_schema()
        except BaseException:
            self._conn.close()
            raise

    def _init_schema(self) -> None:
        with self._conn:
            self._conn.execute("BEGIN IMMEDIATE")
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS action_journal (
                    action_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, permit_id TEXT NOT NULL,
                    command_kind TEXT NOT NULL, target_app TEXT NOT NULL, status TEXT NOT NULL,
                    created_at REAL NOT NULL, updated_at REAL NOT NULL,
                    reason TEXT NOT NULL DEFAULT 'unknown', route TEXT NOT NULL DEFAULT 'unknown',
                    elapsed_ms REAL, cost_usd REAL, effect_ref TEXT, window_ref TEXT,
                    visible INTEGER NOT NULL DEFAULT 1
                )
                """
            )
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS history_control (
                    id INTEGER PRIMARY KEY CHECK(id = 1),
                    generation INTEGER NOT NULL, automatic INTEGER NOT NULL
                )
                """
            )
            self._conn.execute("INSERT OR IGNORE INTO history_control VALUES (1, 0, 1)")
            columns = {row[1] for row in self._conn.execute("PRAGMA table_info(action_journal)")}
            legacy = "visible" not in columns
            if legacy:
                self._migrate_receipts()
            for name in ("task_ref", "surface_ref", "input_ref"):
                if name not in columns:
                    self._conn.execute(f"ALTER TABLE action_journal ADD COLUMN {name} TEXT")
            self._conn.execute("CREATE INDEX IF NOT EXISTS journal_target ON action_journal(target_app, status)")
            # Settings can request this transaction even when Brain is offline.
            # Never retain task text references, session IDs, timings or telemetry.
            self._conn.execute("""
                CREATE TRIGGER IF NOT EXISTS clear_brain_history AFTER UPDATE OF generation ON history_control
                BEGIN
                  DELETE FROM action_journal WHERE status NOT IN
                    ('intent','dispatched','incomplete','uncertain','stopped');
                  UPDATE action_journal SET visible=0, created_at=0, updated_at=0,
                    session_id='', permit_id='', route='', reason='unknown', elapsed_ms=NULL,
                    cost_usd=NULL, task_ref=NULL, input_ref=NULL, status='uncertain';
                END
            """)
            self._conn.execute("""
                CREATE TRIGGER IF NOT EXISTS forget_hidden_receipt AFTER UPDATE OF status ON action_journal
                WHEN NEW.visible=0 AND NEW.status IN ('verified','not_sent')
                BEGIN DELETE FROM action_journal WHERE action_id=NEW.action_id; END
            """)
        if legacy:
            self._conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")

    def _migrate_receipts(self) -> None:
        for definition in ("reason TEXT NOT NULL DEFAULT 'unknown'",
                           "route TEXT NOT NULL DEFAULT 'unknown'", "elapsed_ms REAL", "cost_usd REAL",
                           "effect_ref TEXT", "window_ref TEXT", "visible INTEGER NOT NULL DEFAULT 1"):
            self._conn.execute(f"ALTER TABLE action_journal ADD COLUMN {definition}")
        rows = self._conn.execute(
            "SELECT action_id, session_id, permit_id, command_kind, target_app FROM action_journal"
        ).fetchall()
        self._conn.executemany(
            """
            UPDATE action_journal SET action_id=?, session_id=?, permit_id=?, command_kind=?,
                                      target_app=? WHERE action_id=?
            """,
            [(*self._identity(a, s, p, k, t), a) for a, s, p, k, t in rows],
        )

    def _identity(self, action: str, session: str, permit: str, kind: str, app: str) -> tuple[str, ...]:
        return (
            self._refs.ref("action", action), self._refs.ref("session", session),
            self._refs.ref("permit", permit), kind if kind in _ACTIONS else "unknown",
            self._refs.ref("app", app),
        )

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def _window_ref(self, window: tuple[str, str]) -> str:
        return self._refs.ref("window-instance", json.dumps(window))

    def check_overlap(self, session: str, app: str, kind: str, surface: int | None,
                      task: str, live_input: str | None) -> None:
        # Mail, Finder and Notes can show the same item in multiple windows.
        ref = self._refs.ref("surface", str(surface)) if surface is not None else None
        sid = self._refs.ref("session", session)
        with self._lock:
            row = self._conn.execute(
                f"""SELECT action_id, command_kind FROM action_journal WHERE target_app=? AND {_WARNING_FILTER}
                    AND (reason!='navigation_reply' OR session_id!=?)
                    AND (reason!='accepted' OR (session_id!=? AND (task_ref=? OR input_ref=?)))
                    AND (surface_ref IS NULL OR ? IS NULL OR surface_ref=?
                         OR command_kind IN ('mail','everyday') OR ? IN ('mail','everyday'))
                    LIMIT 1""",
                (self._refs.ref("app", app), *_UNRESOLVED, sid, sid, self._refs.ref("task", task),
                 self._refs.ref("input", live_input or ""), ref, ref, kind),
            ).fetchone()
            if row:
                raise UnresolvedWrite(self, *row)

    def release_checked(self, action: str) -> bool:
        """User checked this one destination. Do not assert a verified outcome."""
        with self._lock, self._conn:
            return self._conn.execute(
                f"DELETE FROM action_journal WHERE action_id=? AND {_WARNING_FILTER}",
                (action, *_UNRESOLVED),
            ).rowcount == 1

    def record_intent(
        self,
        *,
        session_id: str,
        permit_id: str,
        command_kind: str,
        target_app: str,
        action_id: str | None = None,
        effect: str | None = None,
        window: tuple[str, str] | None = None,
        route: str = "local",
        generation: int | None = None,
        automatic: bool = False,
        live_task: str | None = None,
        surface: int | None = None,
        live_input: str | None = None,
    ) -> str:
        identity = self._identity(action_id or uuid.uuid4().hex, session_id, permit_id, command_kind, target_app)
        effect_ref = self._refs.ref("effect", effect) if effect is not None else None
        task_ref = self._refs.ref("task", live_task) if live_task is not None else None
        surface_ref = self._refs.ref("surface", str(surface)) if surface is not None else None
        input_ref = self._refs.ref("input", live_input) if live_input is not None else None
        now = time.time()
        with self._lock, self._conn:
            self._conn.execute("BEGIN IMMEDIATE")
            if generation is not None or automatic:
                current, permitted = self._control()
                if generation != current or (automatic and not permitted):
                    raise PermissionError("History grants have been revoked")
            if live_task is not None:
                self.check_overlap(session_id, target_app, command_kind, surface, live_task, live_input)
            if effect_ref is not None and self._conn.execute(
                f"SELECT 1 FROM action_journal WHERE effect_ref=? AND ({_WARNING_FILTER} OR status='verified')",
                (effect_ref, *_UNRESOLVED),
            ).fetchone():
                raise ValueError("This effect already has a receipt or needs reconciliation")
            self._conn.execute(
                f"INSERT INTO action_journal ({_COLUMNS}, task_ref, surface_ref, input_ref) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (*identity, JournalStatus.INTENT.value, now, now, "recorded",
                 route if route in _ROUTES else "unknown", None, None, effect_ref,
                 self._window_ref(window) if window is not None else None, task_ref, surface_ref, input_ref),
            )
        return identity[0]

    def mark(
        self, action_id: str, status: JournalStatus, *, reason: str = "unknown",
        elapsed_ms: float | None = None, cost_usd: float | None = None,
        generation: int | None = None,
    ) -> bool:
        """Record an outcome for an active attempt using its opaque action ID."""
        if not isinstance(status, JournalStatus) or status is JournalStatus.INTENT:
            raise ValueError("Invalid action outcome")
        with self._lock, self._conn:
            self._conn.execute("BEGIN IMMEDIATE")
            if generation is not None and generation != self._control()[0]:
                return False
            # Keep already uncertain or cleared effects available for reconciliation.
            statuses = ("intent", "dispatched")
            if status in (JournalStatus.DISPATCHED, JournalStatus.BLOCKED):
                statuses = ("intent", "intent")
            changed = self._conn.execute(
                """
                UPDATE action_journal SET status=?, reason=?, updated_at=?, elapsed_ms=?, cost_usd=?
                WHERE action_id=? AND visible=1 AND status IN (?, ?)
                """,
                (status.value, reason if reason in _REASONS else "unknown", time.time(),
                 _metric(elapsed_ms), _metric(cost_usd), action_id, *statuses),
            )
            return changed.rowcount == 1

    def reconcile(self, action_id: str, outcome: JournalStatus) -> bool:
        """Resolve after trusted readback or a native attestation of zero dispatch."""
        if outcome not in (JournalStatus.VERIFIED, JournalStatus.NOT_SENT):
            raise ValueError("Reconciliation requires a definitive outcome")
        with self._lock, self._conn:
            changed = self._conn.execute(
                f"""
                UPDATE action_journal SET status=?, reason='reconciled', updated_at=?
                WHERE action_id=? AND {_WARNING_FILTER}
                """,
                (outcome.value, time.time(), action_id, *_UNRESOLVED),
            )
            return changed.rowcount == 1

    def reconcile_edit(self, command: str, app: str, window: tuple[str, str]) -> bool:
        """Consume a native exact-replacement readback for the original editor only."""
        with self._lock, self._conn:
            changed = self._conn.execute(
                f"""UPDATE action_journal SET status='verified', reason='reconciled', updated_at=?
                    WHERE action_id=? AND target_app=? AND window_ref=?
                    AND command_kind IN ('type', 'ax_set') AND {_WARNING_FILTER}""",
                (time.time(), self._refs.ref("action", command), self._refs.ref("app", app),
                 self._window_ref(window), *_UNRESOLVED),
            )
            return changed.rowcount == 1

    def _control(self) -> tuple[int, bool]:
        generation, automatic = self._conn.execute(
            "SELECT generation, automatic FROM history_control WHERE id=1"
        ).fetchone()
        return generation, bool(automatic)

    @property
    def generation(self) -> int:
        with self._lock:
            return self._control()[0]

    @property
    def automatic_continuation(self) -> bool:
        with self._lock:
            return self._control()[1]

    def clear_history(self) -> int:
        """Invalidate current grants and hide receipts while retaining uncertain effects."""
        with self._lock, self._conn:
            self._conn.execute("BEGIN IMMEDIATE")
            removed = self._conn.execute("SELECT COUNT(*) FROM action_journal WHERE visible=1").fetchone()[0]
            self._conn.execute("UPDATE history_control SET generation=generation+1, automatic=0 WHERE id=1")
            return removed

    def unresolved_count(self) -> int:
        with self._lock:
            return self._conn.execute(
                f"SELECT COUNT(*) FROM action_journal WHERE {_WARNING_FILTER}", _UNRESOLVED,
            ).fetchone()[0]

    def recent(self, limit: int = 20) -> list[JournalRecord]:
        with self._lock:
            return self._records("visible=1", (), max(0, limit))

    def _records(self, where: str, args: tuple[str, ...], limit: int = -1) -> list[JournalRecord]:
        rows = self._conn.execute(
            f"SELECT {_COLUMNS} FROM action_journal WHERE {where} ORDER BY created_at DESC, action_id LIMIT ?",
            (*args, limit),
        )
        return [JournalRecord(*row[:5], JournalStatus(row[5]), *row[6:]) for row in rows]

    def unresolved(self) -> list[JournalRecord]:
        with self._lock:
            return self._records(_WARNING_FILTER, _UNRESOLVED)

    def placement_generation(self, action_id: str, target_app: str, window: tuple[str, str]) -> int | None:
        """Authorize retaining evidence only for a visible, observed placement receipt."""
        with self._lock, self._conn:
            self._conn.execute("BEGIN")
            row = self._conn.execute(
                """
                SELECT 1 FROM action_journal WHERE action_id=? AND target_app=? AND window_ref=? AND visible=1
                    AND command_kind IN ('move_window', 'maximize')
                    AND (status='verified' OR (status='incomplete' AND reason='partial_effect'))
                """,
                (action_id, self._refs.ref("app", target_app), self._window_ref(window)),
            ).fetchone()
            return self._control()[0] if row else None

    def inspect(self, limit: int = 20) -> dict:
        return self._snapshot(max(0, limit))

    def export_redacted(self) -> dict:
        return {"schema_version": 1, "redacted": True, **self._snapshot(-1)}

    def _snapshot(self, limit: int) -> dict:
        with self._lock, self._conn:
            self._conn.execute("BEGIN")
            receipts = self._records("visible=1", (), limit)
            warnings = self._records(_WARNING_FILTER, _UNRESOLVED)
            return {
                "receipts": [asdict(record) for record in receipts],
                "unresolved": [asdict(record) | {"warning": _WARNING} for record in warnings],
                "automatic_continuation": self._control()[1],
            }
