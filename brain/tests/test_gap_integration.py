"""Cross-contract regression tests using only an in-memory desktop."""
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.server import BrainSession, TaskRecord


class GapIntegrationTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        self.session.active_app = "com.apple.TextEdit"
        self.field = AXElement(1, "AXTextArea", "Draft", (10, 20, 400, 200), focused=True)
        self.session.update_elements([self.field], capture_generation=7, window_id=404)
        self.session.desktop = AsyncMock()

    async def test_reviewed_ax_permit_matches_native_generation(self):
        async def approve(message):
            request = Envelope.from_json(message)
            self.assertTrue(self.session.capture_held)
            self.assertEqual(self.session.capture_generation, 8)
            # Native observation and release each advance the counter once.
            self.session.review.resolve(Envelope("confirm.reply", {
                "review_id": request.data["review_id"], "approved": True,
                "target_app": self.session.active_app, "capture_generation": 10,
                "window_id": 404,
                "elements": [self.field.safe_summary()],
            }))

        self.session.desktop.send.side_effect = approve
        self.session.desktop.execute.return_value = {
            "ok": True, "status": "verified", "dispatch_certainty": "observed_effect",
            "evidence": "AX field value matched",
        }
        result = await self.session.process_command(parse_command("ax_set #1 hello"),
                                                    task=TaskRecord("review", "Edit the draft"))
        self.assertTrue(result["ok"], result)
        permit = self.session.desktop.execute.await_args.args[1]
        self.assertEqual(permit["capture_generation"], 10)
        self.assertEqual(permit["window_id"], 404)
        self.assertFalse(self.session.capture_held)

    async def test_no_effect_timing_for_refused_or_uncertain_dispatch(self):
        for certainty in ("not_sent", "possibly_sent"):
            with self.subTest(certainty=certainty):
                self.session.desktop.execute.return_value = {
                    "ok": False, "status": "failed", "dispatch_certainty": certainty,
                }
                result = await self.session.process_command(parse_command("focus #1"))
                self.assertEqual(result["dispatch_certainty"], certainty)
                sample = self.session.telemetry.samples[-1]
                self.assertNotIn("observed_effect", sample.boundaries_ns)
                if certainty == "not_sent":
                    self.assertNotIn("native_commit", sample.boundaries_ns)
