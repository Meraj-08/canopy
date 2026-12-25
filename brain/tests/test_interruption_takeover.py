"""Deterministic tests for interruption, takeover, lost replies, and Stop timing."""

from __future__ import annotations

import asyncio
import json
import tempfile
import time
import unittest
from pathlib import Path

from websockets.exceptions import ConnectionClosedError
from websockets.frames import Close

from canopy_brain.dispatch import DesktopDispatch, DispatchCertainty
from canopy_brain.protocol import Envelope
from canopy_brain.storage.journal import ActionJournal, JournalStatus


def _command(cmd_id: str = "cmd-1", kind: str = "type", text: str = "hello") -> dict:
    return {"cmd_id": cmd_id, "kind": kind, "args": {"text": text}}


def _permit(cmd_id: str = "cmd-1", session_id: str = "sess-1") -> dict:
    return {
        "permit_id": f"permit-{cmd_id}",
        "cmd_id": cmd_id,
        "session_id": session_id,
        "target_app": "com.apple.TextEdit",
    }


class InterruptionTakeoverTests(unittest.IsolatedAsyncioTestCase):
    async def test_interrupt_before_approval_reports_not_sent_and_does_not_linger(self):
        sent: list[dict] = []
        journal_dir = Path(tempfile.mkdtemp(prefix="canopy-int-pre-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(journal_dir, ignore_errors=True))
        journal = ActionJournal(journal_dir / "journal.db")
        self.addCleanup(journal.close)

        action_id = journal.record_intent(
            session_id="sess-1",
            permit_id="permit-cmd-1",
            command_kind="type",
            target_app="com.apple.TextEdit",
            action_id="cmd-1",
            effect="type:hello",
        )

        async def send(raw: str) -> None:
            sent.append(json.loads(raw))
            dispatch.receive(
                Envelope(
                    "action.result",
                    {
                        "cmd_id": "cmd-1",
                        "ok": False,
                        "verified": False,
                        "message": "Stopped before approval",
                        "retryable": False,
                        "dispatch_certainty": DispatchCertainty.NOT_SENT,
                    },
                    session="sess-1",
                )
            )

        dispatch = DesktopDispatch("sess-1", send, timeout=0.5)
        result = await dispatch.execute(_command(), _permit())
        self.assertFalse(result["ok"])
        self.assertEqual(result["dispatch_certainty"], DispatchCertainty.NOT_SENT)
        self.assertFalse(result.get("_delivery_unknown", False))
        self.assertIsNone(dispatch.pending)
        self.assertEqual(len(sent), 1)

        self.assertTrue(journal.mark(action_id, JournalStatus.NOT_SENT, reason="cancelled"))
        self.assertEqual(journal.unresolved_count(), 0)

    async def test_interrupt_during_delivery_marks_possibly_sent_and_blocks_repeat(self):
        journal_dir = Path(tempfile.mkdtemp(prefix="canopy-int-deliv-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(journal_dir, ignore_errors=True))
        journal = ActionJournal(journal_dir / "journal.db")
        self.addCleanup(journal.close)

        action_id = journal.record_intent(
            session_id="sess-1",
            permit_id="permit-cmd-2",
            command_kind="type",
            target_app="com.apple.TextEdit",
            action_id="cmd-2",
            effect="type:important",
        )
        self.assertTrue(journal.mark(action_id, JournalStatus.DISPATCHED, reason="recorded"))

        async def send_and_drop(_raw: str) -> None:
            raise ConnectionClosedError(Close(1006, "interrupted during delivery"), None)

        dispatch = DesktopDispatch("sess-1", send_and_drop, timeout=0.5)
        result = await dispatch.execute(_command("cmd-2", text="important"), _permit("cmd-2"))
        self.assertFalse(result["ok"])
        self.assertEqual(result["dispatch_certainty"], DispatchCertainty.POSSIBLY_SENT)
        self.assertTrue(result["_delivery_unknown"])
        self.assertIsNone(dispatch.pending)

        self.assertTrue(journal.mark(action_id, JournalStatus.UNCERTAIN, reason="unknown_effect"))
        self.assertEqual(journal.unresolved_count(), 1)
        # Same effect cannot be automatically re-recorded while unresolved.
        with self.assertRaises(ValueError):
            journal.record_intent(
                session_id="sess-1",
                permit_id="permit-cmd-2-retry",
                command_kind="type",
                target_app="com.apple.TextEdit",
                action_id="cmd-2-retry",
                effect="type:important",
            )

    async def test_lost_reply_times_out_as_uncertain_and_rejects_late_reply(self):
        journal_dir = Path(tempfile.mkdtemp(prefix="canopy-int-lost-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(journal_dir, ignore_errors=True))
        journal = ActionJournal(journal_dir / "journal.db")
        self.addCleanup(journal.close)

        action_id = journal.record_intent(
            session_id="sess-1",
            permit_id="permit-cmd-3",
            command_kind="type",
            target_app="com.apple.TextEdit",
            action_id="cmd-3",
            effect="type:lost-reply",
        )
        self.assertTrue(journal.mark(action_id, JournalStatus.DISPATCHED, reason="recorded"))

        sent = 0

        async def send_without_reply(_raw: str) -> None:
            nonlocal sent
            sent += 1

        dispatch = DesktopDispatch("sess-1", send_without_reply, timeout=0.05)
        result = await dispatch.execute(_command("cmd-3", text="lost-reply"), _permit("cmd-3"))
        self.assertEqual(sent, 1)
        self.assertFalse(result["ok"])
        self.assertEqual(result["status"], "timeout")
        self.assertEqual(result["dispatch_certainty"], DispatchCertainty.POSSIBLY_SENT)
        self.assertTrue(result["_delivery_unknown"])
        self.assertIsNone(dispatch.pending)

        # Late reply arriving after timeout must be ignored.
        accepted = dispatch.receive(
            Envelope(
                "action.result",
                {
                    "cmd_id": "cmd-3",
                    "ok": True,
                    "verified": True,
                    "evidence": "Late echo",
                    "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT,
                },
                session="sess-1",
            )
        )
        self.assertFalse(accepted)

        self.assertTrue(journal.mark(action_id, JournalStatus.UNCERTAIN, reason="timeout"))
        self.assertEqual(journal.unresolved_count(), 1)
        with self.assertRaises(ValueError):
            journal.record_intent(
                session_id="sess-1",
                permit_id="permit-cmd-3-retry",
                command_kind="type",
                target_app="com.apple.TextEdit",
                action_id="cmd-3-retry",
                effect="type:lost-reply",
            )

    async def test_stop_acknowledgement_latency_under_100ms_and_zero_late_inputs(self):
        dispatched_after_stop = 0
        latencies_ms: list[float] = []

        for idx in range(25):
            stopped = asyncio.Event()
            ack_ns: int | None = None

            async def send(_raw: str) -> None:
                nonlocal dispatched_after_stop
                if stopped.is_set():
                    dispatched_after_stop += 1

            dispatch = DesktopDispatch("sess-1", send, timeout=2.0)
            task = asyncio.create_task(
                dispatch.execute(_command(f"stop-{idx}"), _permit(f"stop-{idx}"))
            )
            await asyncio.sleep(0)

            stop_ns = time.perf_counter_ns()
            stopped.set()
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                ack_ns = time.perf_counter_ns()

            self.assertIsNotNone(ack_ns)
            self.assertIsNone(dispatch.pending)
            latencies_ms.append((ack_ns - stop_ns) / 1_000_000.0)

        latencies_ms.sort()
        p95_ms = latencies_ms[int((len(latencies_ms) - 1) * 0.95)]
        self.assertLess(p95_ms, 100.0)
        self.assertEqual(dispatched_after_stop, 0)
