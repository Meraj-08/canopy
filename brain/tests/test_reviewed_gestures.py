"""Native-review proposals through the authenticated in-memory production connection."""
import asyncio
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock, patch
from functools import partial

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.dispatch import _gesture_evidence
from canopy_brain.goal_check import receipt, _evidence_covers_goal, without_screen_text
from canopy_brain.recovery import run_live_plan
from canopy_brain.protocol import AXElement, ExecutionMode, MediaKind, encode_media_frame
from canopy_brain.safety import DispatchPermit, SafetyDecision, SafetyGate

if __package__:
    from .test_edit_review import APP, ReviewFixture
else:
    from test_edit_review import APP, ReviewFixture

CLICK = 'reviewed_click 31 52 "Show Toolbar" "Hide Toolbar"'
DRAG = 'reviewed_drag 21 80 87 80 selection "blue sky"'
SLIDER = 'reviewed_drag 31 80 80 80 "Icon Size" 75'
DIGIT = 'reviewed_click 34 91 3 123'
CALC = "com.apple.calculator"
SCOPE = "230f10b8-f113-4d62-9654-4b66244d221c"
SELECTION = "Selected the reviewed text without changing the document"
EDITOR = AXElement(1, "AXTextArea", "Draft", (0, 0, 800, 500), focused=True)
CONTROL = AXElement(1, "AXSlider", "Icon Size", (0, 60, 200, 30))


class GesturePolicyTests(unittest.TestCase):
    def test_parser_rejects_unbound_or_extra_fields(self):
        for line in [DRAG + " extra", CLICK + " #4", CLICK.replace("31", "-1"),
                     CLICK.replace("52", "4096"), CLICK.replace("31", "2.5"),
                     DRAG.replace("87", "21"), DRAG.replace("blue sky", ""),
                     DRAG.replace("blue sky", "a"*97), "reviewed_drag 1 2 selection text"]:
            with self.subTest(line=line), self.assertRaises(CommandParseError):
                parse_command(line)

    def assess(self, line, app=APP, elements=(), mode=ExecutionMode.DRIVE, **options):
        gate = SafetyGate(**{"drive_consent": True, **options})
        return gate.evaluate(parse_command(line), active_app=app, mode=mode,
                             elements={e.ref: e for e in elements}).decision

    def test_verified_receipt_withholds_selected_text(self):
        row = receipt(parse_command(DRAG), APP, APP, SELECTION, 'Choose "green" then select "blue sky"')
        self.assertEqual(row["matching_literal_ids"], [1])
        self.assertNotIn("blue sky", str(row))
        self.assertEqual(receipt(parse_command(SLIDER), APP, APP, "verified", "")["percent"], 75)
        self.assertEqual(receipt(parse_command(DIGIT), CALC, CALC, "verified", "")["effect"], "123")

    def test_calculator_entry_matches_only_scoped_display_and_digit(self):
        goal = "Enter 7 in Calculator"
        evidence = "Calculator display matched the reviewed number"
        def digit(key, value, app=CALC):
            return receipt(parse_command(f"reviewed_click 34 91 {key} {value}"), app, app, evidence, goal)

        seven = digit(7, 7)
        self.assertTrue(_evidence_covers_goal(goal, [seven], CALC))
        self.assertTrue(_evidence_covers_goal("Enter 17 in Calculator", [digit(1, 1), digit(7, 17)], CALC))
        self.assertFalse(_evidence_covers_goal(goal, [digit(7, 17)], CALC))
        self.assertFalse(_evidence_covers_goal(goal, [seven, digit(8, 78)], CALC))
        self.assertFalse(_evidence_covers_goal(goal, [{**seven, "target": "8"}], CALC))
        self.assertFalse(_evidence_covers_goal(goal, [digit(7, 7, APP)], APP))
        self.assertFalse(_evidence_covers_goal("Enter 7 in TextEdit", [seven], CALC))
        self.assertFalse(_evidence_covers_goal("Enter 7 in TextEdit", [digit(7, 7, APP)], APP))

    def test_slider_goal_requires_exact_percentage_and_not_selection(self):
        goal = "Set the zoom to 75%"
        row = receipt(parse_command(SLIDER.replace("Icon Size", "Zoom")), APP, APP,
                      "Reviewed slider reached 75%", goal)
        selection = receipt(parse_command(DRAG), APP, APP, SELECTION, goal)
        self.assertTrue(_evidence_covers_goal(goal, [row], APP))
        self.assertFalse(_evidence_covers_goal("Set the zoom to 50%", [row], APP))
        self.assertFalse(_evidence_covers_goal(goal, [selection], APP))
        self.assertTrue(_evidence_covers_goal(goal, [selection, row], APP))

    def test_file_drag_is_a_reviewed_finder_move(self):
        line = 'reviewed_drag 31 80 200 80 "report.pdf" "Archive"'
        finder = "com.apple.finder"
        self.assertEqual(self.assess(line, finder), SafetyDecision.CONFIRM)
        for changed, app, options in [(line, APP, {}), (line, "com.apple.Safari", {}),
                                      (line, finder, dict(confirmations_enabled=False)),
                                      (line, finder, dict(mode=ExecutionMode.BACKGROUND)),
                                      (line, finder, dict(drive_consent=False)),
                                      (line.replace("Archive", "../Archive"), finder, {}),
                                      (line.replace("Archive", ".Trash"), finder, {}),
                                      (line.replace("Archive", "report.pdf"), finder, {})]:
            with self.subTest(line=changed, app=app, options=options):
                self.assertEqual(self.assess(changed, app, **options), SafetyDecision.DENY)
        evidence = _gesture_evidence(dict(kind="reviewed_drag", args=parse_command(line).args), finder)
        self.assertEqual(evidence, "Moved the reviewed item into the reviewed folder")

    def test_file_move_goal_needs_both_names_in_order(self):
        finder = "com.apple.finder"
        def moved(goal, item="report.pdf", folder="Archive"):
            row = receipt(parse_command(f'reviewed_drag 31 80 200 80 "{item}" "{folder}"'), finder, finder,
                          "Moved the reviewed item into the reviewed folder", goal)
            return _evidence_covers_goal(goal, [row], finder), without_screen_text(goal, [row])[0]

        for goal in ["Move report.pdf into Archive", 'Drag "report.pdf" to "Archive"', "Put report.pdf in the Archive folder"]:
            with self.subTest(goal=goal):
                covered, shared = moved(goal)
                self.assertTrue(covered)
                self.assertEqual(shared["target"], "report.pdf")
        self.assertFalse(moved("Move notes.pdf into Archive")[0])
        self.assertFalse(moved("Move Archive into report.pdf")[0])
        self.assertFalse(moved("Move TextEdit to the left half")[0])
        # A file name that only the screen showed stays on this Mac.
        self.assertNotIn("salary.pdf", str(moved("Move the first file into Archive", item="salary.pdf")[1]))

    def test_every_operation_requires_explicit_review(self):
        for line, app, els in [(CLICK, APP, []), (DIGIT, CALC, []), (DRAG, APP, [EDITOR]),
                                (SLIDER, "com.apple.finder", [CONTROL])]:
            with self.subTest(line=line):
                self.assertEqual(self.assess(line, app, els), SafetyDecision.CONFIRM)
                for settings in [dict(confirmations_enabled=False), dict(drive_consent=False),
                                 dict(mode=ExecutionMode.BACKGROUND), dict(target_app="other")]:
                    self.assertEqual(self.assess(line, app, els, **settings), SafetyDecision.DENY)
                secure = replace(EDITOR, ref=4, secure=True)
                self.assertEqual(self.assess(line, app, els + [secure]), SafetyDecision.DENY)

    def test_unsafe_ambiguous_and_incoherent_targets(self):
        for line, app, els in [(CLICK, "com.example.browser", []), (DIGIT, APP, []),
                               (CLICK.replace("Hide", "Show"), APP, []),
                               (CLICK.replace("Show Toolbar", "Send"), APP, []),
                               (DIGIT.replace("123", "99"), CALC, []), (DRAG, APP, []),
                               (DRAG, APP, [replace(EDITOR, focused=False)]),
                               (SLIDER, APP, [CONTROL, replace(CONTROL, ref=2)]),
                               (SLIDER, APP, [replace(CONTROL, ambiguous=True)]),
                               (SLIDER.replace("75", "101"), APP, [CONTROL])]:
            with self.subTest(line=line):
                self.assertEqual(self.assess(line, app, els), SafetyDecision.DENY)


class GestureConnectionTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, screen_authorized=True,
                   capabilities=["task.started", "capture.invalidation", "visual.review.v1"])

    def observe(self, cmd_id=None, **changes):
        snapshot = dict(active_app=APP, elements=[self.field], capture_generation=12 if cmd_id else 11,
                        window_id=33, display_id=7, display_scale=2.0, window_bounds=[100, 50, 500, 300],
                        scope_id=SCOPE, scan_status="complete", media_requirement="image_required",
                        cmd_id=cmd_id)
        snapshot.update(changes)
        self.post("ax.elements", **snapshot)
        if snapshot["media_requirement"] == "image_required":
            self.incoming.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, b"fixture", 6 if cmd_id else 5))

    async def start(self, line=DRAG, **changes):
        self.observe(**changes)
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", [line], 1), ("local:fixture", ['done "Verified"'], 1),
            ("local:fixture", ["complete"], 1)])
        self.post("input.text.append", text='Highlight the words "blue sky" in this document')
        await self.read("task.started")

    async def resolve(self, action, **updates):
        cid = action["cmd_id"]
        self.observe(cid)
        reply = dict(cmd_id=cid, ok=True, verified=True, evidence=SELECTION, dispatch_certainty="observed_effect")
        self.post("action.result", **{**reply, **updates})

    async def test_late_review_cannot_outlive_task(self):
        with patch("canopy_brain.server.run_live_plan", partial(run_live_plan, deadline=10)), \
                patch.object(self.session.desktop, "execute", new_callable=AsyncMock) as execute:
            await self.start()
            await self.status("blocked")
            execute.assert_not_awaited()
            self.assertIsNone(self.session.desktop.pending)

    async def test_signed_selection_requires_native_readback(self):
        await self.start()
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "reviewed_drag")
        self.assertEqual(action["args"], dict(x=21, y=80, dx=87, dy=80, target="selection", expect="blue sky"))
        p = DispatchPermit(**action["permit"])
        self.assertEqual((p.frame_seq, p.capture_generation, p.window_id, p.display_id, p.display_scale),
                         (5, 11, 33, 7, 2))
        self.assertEqual(p.target_app, APP)
        self.assertAlmostEqual(p.expires_at - p.issued_at, 35, places=2)
        proof = self.session.permits.action_proof
        self.assertEqual(proof(action, p), action["action_proof"])
        for key, value in dict(x=11, y=77, dx=12, dy=79, target="Zoom", expect="elsewhere").items():
            changed = {**action, "args": {**action["args"], key: value}}
            self.assertNotEqual(proof(changed, p), action["action_proof"])
        self.assertNotEqual(proof({**action, "kind": "drag"}, p), action["action_proof"])
        consume = self.session.permits.consume
        self.assertEqual(consume(p, now=p.expires_at + 1), (False, "permit_expired"))
        self.assertEqual(consume(replace(p, window_id=45)), (False, "permit_invalid"))
        self.assertEqual(consume(p), (True, None))
        self.assertEqual(consume(p), (False, "permit_replayed"))
        await self.resolve(action)
        await self.status("completed")

    async def test_decline_never_retries_even_if_client_suggests_retry(self):
        await self.start(CLICK)
        action = (await self.read("action.execute")).data
        await self.resolve(action, ok=False, verified=False, retryable=True, evidence="", dispatch_certainty="not_sent")
        await self.status("failed")
        self.assertEqual(self.session.router.stream_plan.await_count, 1)

    async def test_other_effect_cannot_confirm_selection(self):
        await self.start()
        await self.resolve((await self.read("action.execute")).data, evidence="Pixels changed")
        await self.status("unverified")

    async def test_cannot_borrow_prior_display_binding(self):
        self.observe()
        await self.start(display_id=None)
        await self.status("blocked")

    async def test_no_image_no_review(self):
        await self.start(media_requirement="ax_sufficient")
        await self.status("blocked")

    async def test_streaming_stop_cancels_review_and_outstanding_plan(self):
        async def lines(**params):
            self.assertIn("reviewed_click", params["system"])
            self.assertEqual(params["frame_jpeg"], b"fixture")
            yield "local:fixture", CLICK, 1
            await asyncio.Future()

        self.session.router.stream_plan_lines = lines
        await self.start(CLICK)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "reviewed_click")
        self.post("task.dismiss")
        await self.status("stopped")
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(all(t.done() for t in self.session.planner_producers))
        self.assertFalse(self.session.permits.consume(DispatchPermit(**action["permit"]))[0])

    async def test_legacy_approval_is_not_visual_authority(self):
        self.session.visual_review = False
        await self.start()
        await self.status("blocked")
        self.assertNotIn("reviewed_drag", self.session.router.stream_plan.await_args.kwargs["system"])

    async def test_no_implicit_legacy_certainty(self):
        await self.start(CLICK)
        action = (await self.read("action.execute")).data
        await self.resolve(action, evidence="Visible button changed to Hide Toolbar", dispatch_certainty=None)
        await self.status("unverified")

    async def test_missing_post_action_observation(self):
        await self.start()
        action = (await self.read("action.execute")).data
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence=SELECTION,
                  dispatch_certainty="observed_effect")
        await self.status("unverified")

    async def test_changed_window_overrides_claimed_success(self):
        await self.start()
        cid = (await self.read("action.execute")).data["cmd_id"]
        self.observe(cid, window_id=999)
        self.post("action.result", cmd_id=cid, ok=True, verified=True, evidence=SELECTION,
                  dispatch_certainty="observed_effect")
        await self.status("stale")

    async def test_sensitive_selection_not_sent_for_review(self):
        await self.start(DRAG.replace("blue sky", "test@example.org"))
        await self.status("denied")

    async def test_credentials_are_not_sent_for_review(self):
        await self.start(DRAG.replace("blue sky", "otp 123456"))
        await self.status("blocked")

    async def test_frame_replaced_during_planning(self):
        async def lines(**params):
            self.session.latest_frame_jpeg = b"different"
            yield "local:fixture", DRAG, 1

        self.session.router.stream_plan_lines = lines
        await self.start()
        await self.status("blocked")

    async def test_truncated_scan(self):
        await self.start(scan_status="truncated")
        await self.status("blocked")

    async def test_demo_cannot_propose_visual_input(self):
        async def lines(**params):
            yield "fake:demo", CLICK, 1

        self.session.router.stream_plan_lines = lines
        await self.start(CLICK)
        await self.status("blocked")
