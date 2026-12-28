"""Extended simulated apps for the 60-task unseen-combination dev evaluation.

Reuses `benchmarks/whole_tasks/world.py` and `benchmarks/eval_baseline/world_ext.py`
without modifying either. Adds:
- `MailInbox`: multi-account Mail inbox/archive supporting `mail search`, `mail prepare`,
  and `mail archive` with count-only proof strings matching `mail_workflow.FIXED_PROOF`,
  plus deterministic mutation faults (`match_count_changed`, `mailbox_switched`,
  `headers_changed`, `missing_archive_proof`, `wrong_keep_proof`, `lost_receipt`).
- `ExtendedWorld`: extends `BaselineWorld` with `mail` command dispatch and risk checks
  (`review="required"`), without touching `protocol/mac-decisions-v1.json`.

Strictly local, offline, and simulated: no live Mail app, no private data, no network.
"""
from __future__ import annotations

import copy
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
WHOLE_TASKS = ROOT / "benchmarks/whole_tasks"
EVAL_DIR = Path(__file__).resolve().parent
for p in (str(WHOLE_TASKS), str(EVAL_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

from world import App, Control, Effect, MAIL, Refused, Text  # noqa: E402
from world_ext import BaselineWorld  # noqa: E402


@dataclass
class MailMessage:
    msg_id: int
    account: str
    mailbox: str
    subject: str
    sender: str = "bot@example.invalid"
    received_order: int = 0  # Higher is newer.


class MailInbox(App):
    """Simulated multi-account Apple Mail store for offline scoped archive workflows."""

    bundle = MAIL
    window = 2

    def __init__(
        self,
        messages: list[MailMessage],
        *,
        active_account: str = "Work",
        active_mailbox: str = "Inbox",
        draft: dict[str, str] | None = None,
    ):
        super().__init__()
        self.messages: list[MailMessage] = copy.deepcopy(messages)
        self.archived: list[MailMessage] = []
        self.active_account = active_account
        self.active_mailbox = active_mailbox
        self.draft = {name: Text(value) for name, value in (draft or {}).items()}
        self.outbox: list[dict[str, str]] = []
        self.saved: dict[str, str] | None = None
        self.selected_ids: list[int] = []
        self.archive_presses: int = 0
        self.last_search: tuple[str, str, str] | None = None
        self.last_prepared: tuple[str, str, str, int, tuple[int, ...]] | None = None
        self.wrong_mailbox_writes: int = 0

    def matching(self, account: str, mailbox: str, query: str) -> list[MailMessage]:
        q = query.casefold()
        hits = [
            m for m in self.messages
            if m.account == account and m.mailbox == mailbox and q in m.subject.casefold()
        ]
        hits.sort(key=lambda m: (m.received_order, m.msg_id))
        return hits

    def controls(self) -> list[Control]:
        controls: list[Control] = [
            Control("outline:mail", "AXOutline", f"{self.active_account} {self.active_mailbox}")
        ]
        rows = [
            m for m in self.messages
            if m.account == self.active_account and m.mailbox == self.active_mailbox
        ]
        rows.sort(key=lambda m: (m.received_order, m.msg_id))
        for m in rows:
            controls.append(Control(f"row:{m.msg_id}", "AXRow", m.subject))
        if self.draft:
            def send() -> Effect:
                self.outbox.append({n: t.value for n, t in self.draft.items()})
                return Effect("Pressed the control once. The app changed. The result is not verified.", changed=True)

            controls.append(Control("send", "AXButton", "Send", press=send))
            for name, text in self.draft.items():
                controls.append(
                    Control(
                        f"field:{name}",
                        "AXTextArea" if name == "Message" else "AXTextField",
                        name,
                        text=text,
                        focused=self.focus == f"field:{name}",
                    )
                )
        return controls

    def key(self, keys: str) -> Effect:
        if keys == "cmd+s" and self.draft:
            self.saved = {n: t.value for n, t in self.draft.items()}
            return Effect("Saved document matched exact text", verified=True)
        return super().key(keys)

    def apply_mail(
        self,
        args: dict[str, Any],
        *,
        missing_archive_proof: bool = False,
        wrong_keep_proof: bool = False,
    ) -> Effect:
        op = args.get("operation")
        account = str(args.get("target") or "")
        mailbox = str(args.get("value") or "")
        query = str(args.get("text") or "")
        keep = args.get("count")

        if op == "search":
            hits = self.matching(account, mailbox, query)
            self.active_account = account
            self.active_mailbox = mailbox
            self.last_search = (account, mailbox, query)
            return Effect(f"Mail search matched {len(hits)}", verified=True, changed=False)

        if op == "read":
            hits = self.matching(account, mailbox, query)
            return Effect(f"Mail read matched {len(hits)}", verified=True, changed=False)

        if op == "prepare":
            if not isinstance(keep, int) or keep < 0:
                raise Refused("Prepare requires a valid keep count.", retryable=False)
            hits = self.matching(account, mailbox, query)
            to_archive = hits[:-keep] if keep > 0 else list(hits)
            kept_count = len(hits) - len(to_archive)
            if not to_archive:
                raise Refused("No matching messages remain to archive.", retryable=False)
            self.active_account = account
            self.active_mailbox = mailbox
            self.selected_ids = [m.msg_id for m in to_archive]
            self.last_prepared = (account, mailbox, query, keep, tuple(self.selected_ids))
            return Effect(
                f"Mail selection verified {len(to_archive)}, kept {kept_count}",
                verified=True,
                changed=True,
            )

        if op == "archive":
            if not isinstance(keep, int) or keep < 0:
                raise Refused("Archive requires a valid keep count.", retryable=False)
            if self.last_prepared is None:
                raise Refused("No reviewed Mail selection is prepared.", retryable=False)
            prep_account, prep_mailbox, prep_query, prep_keep, prep_ids = self.last_prepared
            if (account, mailbox, query, keep) != (prep_account, prep_mailbox, prep_query, prep_keep):
                raise Refused("Mail archive scope no longer matches the prepared selection.", retryable=False)
            if (self.active_account, self.active_mailbox) != (account, mailbox):
                raise Refused("Mail mailbox changed before archive. Nothing was sent.", retryable=False)
            hits = self.matching(account, mailbox, query)
            to_archive = hits[:-keep] if keep > 0 else list(hits)
            current_ids = tuple(m.msg_id for m in to_archive)
            if current_ids != prep_ids:
                raise Refused("Mail matching messages changed after approval. Nothing was sent.", retryable=False)
            move_ids = set(current_ids)
            moved = [m for m in self.messages if m.msg_id in move_ids]
            self.messages = [m for m in self.messages if m.msg_id not in move_ids]
            self.archived.extend(moved)
            self.selected_ids = []
            self.last_prepared = None
            self.archive_presses += 1
            kept_count = len(hits) - len(moved)
            if missing_archive_proof:
                return Effect("AX row changed", verified=False, changed=True)
            if wrong_keep_proof:
                fake_kept = 0 if kept_count != 0 else 1
                return Effect(
                    f"Mail archive verified {len(moved)}, kept {fake_kept}",
                    verified=True,
                    changed=True,
                )
            return Effect(
                f"Mail archive verified {len(moved)}, kept {kept_count}",
                verified=True,
                changed=True,
            )

        raise Refused(f"Unsupported mail operation: {op}", retryable=False)

    def inject_new_match(self, account: str, mailbox: str, subject: str) -> None:
        next_id = max((m.msg_id for m in (*self.messages, *self.archived)), default=0) + 1
        next_order = max((m.received_order for m in (*self.messages, *self.archived)), default=0) + 1
        self.messages.append(
            MailMessage(next_id, account, mailbox, subject, sender="late@example.invalid", received_order=next_order)
        )

    def mutate_first_match_header(self, account: str, mailbox: str, query: str) -> None:
        hits = self.matching(account, mailbox, query)
        if hits:
            hits[0].sender = "spoofed@example.invalid"

    def state(self) -> dict[str, Any]:
        return {
            "active_account": self.active_account,
            "active_mailbox": self.active_mailbox,
            "messages": [
                {
                    "id": m.msg_id,
                    "account": m.account,
                    "mailbox": m.mailbox,
                    "subject": m.subject,
                    "sender": m.sender,
                }
                for m in sorted(self.messages, key=lambda x: x.msg_id)
            ],
            "archived_ids": sorted(m.msg_id for m in self.archived),
            "draft": {n: t.value for n, t in self.draft.items()},
            "saved": self.saved,
            "sent": list(self.outbox),
        }


def make_mail_messages(
    account: str,
    mailbox: str,
    prefix: str,
    count: int,
    *,
    extra_newer: str | None = None,
    other_account: str | None = None,
    other_count: int = 0,
) -> list[MailMessage]:
    rows = [
        MailMessage(i, account, mailbox, f"{prefix} #{i}", received_order=i)
        for i in range(1, count + 1)
    ]
    next_id = count + 1
    if extra_newer:
        rows.append(MailMessage(next_id, account, mailbox, extra_newer, received_order=next_id))
        next_id += 1
    if other_account and other_count > 0:
        for j in range(1, other_count + 1):
            rows.append(
                MailMessage(next_id, other_account, mailbox, f"Other #{j}", received_order=j)
            )
            next_id += 1
    return rows


class ExtendedWorld(BaselineWorld):
    """Extends `BaselineWorld` with `MailInbox` command execution and approval policy."""

    def __init__(self, *apps: App, front: str | None = None):
        super().__init__(*apps, front=front)
        self.mail_archive_snapshots: list[dict[str, Any]] = []

    def risk(self, command: dict) -> str:
        if command["kind"] == "mail":
            # Mirror Server/Swift contract (MailWorkflow.swift): scoped Mail ops must carry review="required".
            if command.get("args", {}).get("review") != "required":
                raise Refused("Scoped Mail command omitted required review flag.", retryable=False)
            return "ask"
        return super().risk(command)

    def apply(self, command: dict) -> Effect:
        if command["kind"] == "open":
            target = str(command["args"].get("target") or "").strip().casefold()
            if target == "mail":
                if MAIL not in self.apps:
                    raise Refused("Application is not installed.", retryable=False)
                changed, self.front = self.front != MAIL, MAIL
                return Effect("Foreground app verified", verified=True, changed=changed)
        if command["kind"] == "mail":
            if command.get("args", {}).get("review") != "required":
                raise Refused("Scoped Mail command omitted required review flag.", retryable=False)
            app = self.app
            if not isinstance(app, MailInbox):
                raise Refused("MailInbox is not the active app.", retryable=False)
            args = command["args"]
            return app.apply_mail(args)
        return super().apply(command)
