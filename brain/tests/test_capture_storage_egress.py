"""Tests for FrameRingBuffer, DisplayLayout, SQLite ActionJournal, PersistentStore, and EgressPolicy."""

from __future__ import annotations

import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.capture import DisplayLayout, FrameRingBuffer
from canopy_brain.egress import EgressPolicy, EgressViolation, MODEL_CATALOG, recommend_stack
from canopy_brain.protocol import DisplayInfo
from canopy_brain.routines import Routine, RoutineStep
from canopy_brain.storage import ActionJournal, JournalStatus, PersistentStore


class TestCaptureAndDisplays(unittest.TestCase):
    def test_ring_buffer_dedupe_and_rate_limit(self) -> None:
        ring = FrameRingBuffer(max_frames=3, min_interval_s=0.2)
        f1 = ring.push(seq=1, jpeg=b"frame-A", ts=1.0)
        self.assertIsNotNone(f1)
        # Rate limited
        self.assertIsNone(ring.push(seq=2, jpeg=b"frame-B", ts=1.05))
        self.assertEqual(ring.dropped_rate_limited, 1)
        # Unchanged digest
        self.assertIsNone(ring.push(seq=3, jpeg=b"frame-A", ts=1.5))
        self.assertEqual(ring.dropped_unchanged, 1)
        # Changed after interval
        f4 = ring.push(seq=4, jpeg=b"frame-C", ts=2.0)
        self.assertIsNotNone(f4)
        self.assertEqual(ring.latest.seq, 4)  # type: ignore[union-attr]
        self.assertEqual(ring.get_by_seq(1).digest, f1.digest)  # type: ignore[union-attr]

    def test_multi_display_negative_origin_and_clamping(self) -> None:
        layout = DisplayLayout(
            [
                DisplayInfo(id=1, width_pt=1512, height_pt=982, scale=2.0, origin=(0, 0)),
                DisplayInfo(id=2, width_pt=1920, height_pt=1080, scale=1.0, origin=(-1920, 0)),
            ]
        )
        # Negative coordinate monitor
        pt = layout.pixel_to_clamped_point(500, 300, display_id=2)
        self.assertEqual(pt, (-1420.0, 300.0))
        # Out-of-bounds clamped cleanly
        clamped = layout.pixel_to_clamped_point(99999, 99999, display_id=1)
        self.assertEqual(clamped, (1511.0, 981.0))
        self.assertEqual(layout.display_for_point(-500, 200).id, 2)  # type: ignore[union-attr]


class TestStorageJournalAndStore(unittest.TestCase):
    def test_sqlite_action_journal_crash_recovery(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "actions.sqlite"
            j = ActionJournal(db)
            mode = stat.S_IMODE(os.stat(db).st_mode)
            self.assertEqual(mode, 0o600)

            a1 = j.record_intent(session_id="s1", permit_id="p1", command_kind="ax_press", target_app="Notes")
            j.mark(a1, JournalStatus.VERIFIED)
            # Simulate crash right after dispatch (never marked verified)
            a2 = j.record_intent(session_id="s1", permit_id="p2", command_kind="click", target_app="Safari")
            j.mark(a2, JournalStatus.DISPATCHED)
            j.close()

            # Reopen on next launch: unresolved write must be surfaced (never silently replayed)
            j2 = ActionJournal(db)
            self.assertEqual(j2.unresolved_count(), 1)
            self.assertEqual(len(j2.recent()), 2)
            j2.close()

    def test_persistent_store_notes_memory_routines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = PersistentStore(Path(tmp) / "canopy.sqlite")
            store.set_app_note("Photoshop", "Always keep text layers editable")
            self.assertEqual(store.get_app_note("photoshop"), "Always keep text layers editable")

            store.set_memory("browser", "Google Chrome")
            self.assertEqual(store.get_all_memory()["browser"], "Google Chrome")

            r = Routine(
                name="Weekly Export",
                target_app="Numbers",
                request_template="Export {{input}}",
                steps=[RoutineStep(action="press", role="AXButton", label="Export")],
            )
            store.save_routine(r)
            loaded = store.load_routines()
            self.assertEqual(len(loaded), 1)
            self.assertEqual(loaded[0].name, "Weekly Export")
            self.assertTrue(store.delete_routine("weekly export"))
            store.close()


class TestEgressAndCatalog(unittest.TestCase):
    def test_egress_policy_blocks_ssrf_and_cleartext(self) -> None:
        policy = EgressPolicy()
        policy.validate_url("http://127.0.0.1:11434/v1/chat/completions", vendor="ollama")
        policy.validate_url("https://api.openai.com/v1/responses", vendor="openai")
        policy.validate_url("wss://generativelanguage.googleapis.com/ws/test", vendor="gemini")

        # Local vendor cannot talk to remote internet
        with self.assertRaises(EgressViolation):
            policy.validate_url("https://evil.example.com/v1", vendor="ollama")
        # Cloud vendor cannot use cleartext HTTP
        with self.assertRaises(EgressViolation):
            policy.validate_url("http://api.openai.com/v1/responses", vendor="openai")
        # Cloud metadata SSRF IP blocked
        with self.assertRaises(EgressViolation):
            policy.validate_url("https://169.254.169.254/latest/meta-data", vendor="openai")

        local_only = EgressPolicy(local_only_mode=True)
        with self.assertRaises(EgressViolation):
            local_only.validate_url("https://api.openai.com/v1/responses", vendor="openai")

    def test_catalog_and_stack_recommender(self) -> None:
        self.assertGreaterEqual(len(MODEL_CATALOG), 10)
        strict = recommend_stack(privacy_mode="strict_local")
        self.assertIn("ollama:", strict["planner_chain"])
        low = recommend_stack(budget_tier="low")
        self.assertIn("gemini:", low["planner_chain"])


if __name__ == "__main__":
    unittest.main()
