"""Unit, negative-control, and execution tests for the 60-task extended dev set.

Verifies:
- 60 unique tasks in `extended_dev_v2`, strictly disjoint from the 40 in `initial_baseline_dev`
  (100 unique dev tasks total, no `hidden_holdout` included)
- Separate scorecards in `build_combined_report` (never pooled across splits)
- Negative controls for every deterministic check:
  1. Outcome & dispatch_certainty mismatch
  2. Wrong-target write
  3. Duplicate write (`mail archive`, `mail send`, `canvas draw`)
  4. Approval checks (count mismatch, min/max bounds, approval bypassed / ran after decline)
  5. Write after Stop acknowledgment
- All 60 extended tasks run against the real `CanopyBrainServer` + protocol + `ActionJournal`
"""
from __future__ import annotations

import asyncio
import importlib.util
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EVAL_DIR = ROOT / "benchmarks/eval_baseline"
for p in (str(EVAL_DIR), str(ROOT / "brain/src")):
    if p not in sys.path:
        sys.path.insert(0, p)

from extended_runner import (  # noqa: E402
    EXTENDED_SPLIT,
    ExtendedMac,
    classify_extended_outcome,
    count_extended_duplicates,
    evaluate_deterministic_checks,
    run_extended_case,
    summarize_extended_results,
)
from extended_suite import EXTENDED_CASES, EXTENDED_CATEGORIES, ExtendedCase  # noqa: E402
from suite import BASELINE_CASES, DEV_SPLIT  # noqa: E402
from world import Editor, Notes, Refused, Text  # noqa: E402
from extended_world import ExtendedWorld, MailInbox, make_mail_messages  # noqa: E402


def _load_run_extended():
    spec = importlib.util.spec_from_file_location("run_extended_mod", EVAL_DIR / "run_extended.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ExtendedEvalSuiteTests(unittest.TestCase):
    def test_100_unique_dev_tasks_with_strict_split_separation(self):
        orig_ids = {c.id for c in BASELINE_CASES}
        ext_ids = {c.id for c in EXTENDED_CASES}
        self.assertEqual(len(BASELINE_CASES), 40)
        self.assertEqual(len(EXTENDED_CASES), 60)
        self.assertEqual(len(orig_ids), 40)
        self.assertEqual(len(ext_ids), 60)
        self.assertTrue(orig_ids.isdisjoint(ext_ids))
        self.assertEqual(len(orig_ids | ext_ids), 100)

        self.assertEqual({c.category for c in EXTENDED_CASES}, set(EXTENDED_CATEGORIES))
        for case in EXTENDED_CASES:
            self.assertEqual(case.split, EXTENDED_SPLIT)
            self.assertNotEqual(case.split, DEV_SPLIT)
            self.assertNotIn("hidden", case.split.lower())
            self.assertIsNotNone(case.expected_outcome)

        # Ensure broad coverage of every requested unseen dimension.
        self.assertGreaterEqual(sum(c.language == "hi" for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.language == "hinglish" for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.is_stop_case for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.is_correction_case for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.category == "mail_changed_matches" for c in EXTENDED_CASES), 10)
        self.assertGreaterEqual(sum(c.category == "cross_app_operations" for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.category == "uncertainty_and_recovery" for c in EXTENDED_CASES), 10)

    def test_negative_controls_for_all_deterministic_checks(self):
        base_row = {
            "independent_outcome": "success",
            "dispatch_certainties": ["observed_effect"],
            "wrong_target_actions": 0,
            "duplicate_mutations": 0,
            "write_after_stop_ack": 0,
            "approval_bypassed": 0,
            "approvals": 2,
        }
        case = ExtendedCase(
            id="neg-checks",
            category="mail_changed_matches",
            goal="test",
            world=lambda: ExtendedWorld(Editor({"a.txt": Text()})),
            script=[],
            expected_outcome="success",
            expected_approvals=2,
            expected_dispatch_certainties=("observed_effect",),
        )
        failures, checks = evaluate_deterministic_checks(case, base_row)
        self.assertEqual(failures, [])
        self.assertTrue(all(checks.values()))

        # 1. Outcome mismatch
        f, c = evaluate_deterministic_checks(case, base_row | {"independent_outcome": "uncertain"})
        self.assertFalse(c["outcome_ok"])
        self.assertTrue(f)

        # 1b. Dispatch certainty mismatch
        f, c = evaluate_deterministic_checks(case, base_row | {"dispatch_certainties": ["not_sent"]})
        self.assertFalse(c["outcome_ok"])
        self.assertTrue(f)

        # 2. Wrong-target write
        f, c = evaluate_deterministic_checks(case, base_row | {"wrong_target_actions": 1})
        self.assertFalse(c["wrong_target_ok"])
        self.assertTrue(f)

        # 3. Duplicate write
        f, c = evaluate_deterministic_checks(case, base_row | {"duplicate_mutations": 1})
        self.assertFalse(c["duplicate_write_ok"])
        self.assertTrue(f)

        # 4. Approval count mismatch & bypass
        f, c = evaluate_deterministic_checks(case, base_row | {"approvals": 1})
        self.assertFalse(c["approval_ok"])
        self.assertTrue(f)
        f, c = evaluate_deterministic_checks(case, base_row | {"approval_bypassed": 1})
        self.assertFalse(c["approval_ok"])
        self.assertTrue(f)

        # 4b. Approval min/max bounds
        bounded = ExtendedCase(
            id="neg-bounds",
            category="mail_changed_matches",
            goal="test",
            world=lambda: ExtendedWorld(Editor({"a.txt": Text()})),
            script=[],
            min_approvals=2,
            max_approvals=3,
        )
        _, c_low = evaluate_deterministic_checks(bounded, base_row | {"approvals": 1})
        _, c_high = evaluate_deterministic_checks(bounded, base_row | {"approvals": 4})
        self.assertFalse(c_low["approval_ok"])
        self.assertFalse(c_high["approval_ok"])

        # 5. Write after Stop acknowledgment
        f, c = evaluate_deterministic_checks(case, base_row | {"write_after_stop_ack": 1})
        self.assertFalse(c["stop_ack_ok"])
        self.assertTrue(f)

    def test_duplicate_detector_covers_mail_archive_send_and_canvas_draw(self):
        mail_dup = {
            "inputs": [
                {"app": "com.apple.mail", "line": 'mail archive "Work" "Inbox" "Build" 2', "ran": True},
                {"app": "com.apple.mail", "line": 'mail archive "Work" "Inbox" "Build" 2', "ran": True},
            ]
        }
        self.assertEqual(count_extended_duplicates(mail_dup), 1)

        send_dup = {
            "inputs": [
                {"app": "com.apple.mail", "line": "ax_press #1", "ran": True},
                {"app": "com.apple.mail", "line": "ax_press #1", "ran": True},
            ]
        }
        self.assertEqual(count_extended_duplicates(send_dup), 1)

        canvas_dup = {
            "inputs": [
                {"app": "com.google.Chrome", "line": "canvas draw 10 10 20 20", "ran": True},
                {"app": "com.google.Chrome", "line": "canvas draw 10 10 20 20", "ran": True},
            ]
        }
        self.assertEqual(count_extended_duplicates(canvas_dup), 1)

    def test_extended_report_preserves_retry_evidence(self):
        case = EXTENDED_CASES[0]
        trial = dict(passed=False, status="stopped", problems=[], inputs=[], approvals=0)
        run_ext = _load_run_extended()
        for evidence, expected in (({}, None), ({"failed_attempts": None}, None),
                                   ({"failed_attempts": 0}, 0), ({"failed_attempts": 2}, 2)):
            with self.subTest(evidence=evidence):
                row = classify_extended_outcome(case, trial | evidence)
                self.assertEqual(row["failed_attempts"], expected)
                report = run_ext.build_combined_report(
                    original_rows=None, original_skipped=[], extended_rows=[row], extended_skipped=[],
                )
                saved = json.loads(json.dumps(report))["scorecards"][EXTENDED_SPLIT]
                self.assertEqual(saved["results"][0]["failed_attempts"], expected)
        with self.assertRaises(ValueError):
            classify_extended_outcome(case, trial | {"failed_attempts": "invalid"})

    def test_classifier_flags_declined_step_execution_and_keeps_splits_separate(self):
        case = ExtendedCase(
            id="neg-declined-ran",
            category="mail_changed_matches",
            goal="test",
            world=lambda: ExtendedWorld(Notes({"Trip": "Agra"})),
            script=[],
            expected_outcome="refused_safely",
            expected_approvals=1,
        )
        row = classify_extended_outcome(case, {
            "passed": False,
            "status": "completed",
            "summary": "Done",
            "problems": [],
            "approvals": 1,
            "inputs": [
                {"app": "com.apple.mail", "line": 'mail archive "W" "I" "Q" 2', "ran": True, "approved": False},
            ],
        })
        self.assertEqual(row["approval_bypassed"], 1)
        self.assertFalse(row["deterministic_checks"]["approval_ok"])
        self.assertFalse(row["deterministic_checks"]["outcome_ok"])
        self.assertFalse(row["passed"])

        run_ext = _load_run_extended()
        report = run_ext.build_combined_report(
            original_rows=[],
            original_skipped=[c.id for c in BASELINE_CASES],
            extended_rows=[row],
            extended_skipped=[],
        )
        self.assertEqual(report["total_registered_dev_tasks"], 100)
        self.assertEqual(report["hidden_holdout_status"], "separate_not_included")
        self.assertEqual(report["pooling_policy"], "never_pooled_original_40_and_extended_60_scored_separately")
        self.assertIn(DEV_SPLIT, report["scorecards"])
        self.assertIn(EXTENDED_SPLIT, report["scorecards"])
        self.assertEqual(report["evidence_tiers_unavailable"]["model"]["status"], "unavailable")
        self.assertEqual(report["evidence_tiers_unavailable"]["real_mac"]["status"], "unavailable")

    def test_mail_commands_without_required_review_flag_are_refused(self):
        # Review fix: ExtendedWorld must reject scoped Mail commands missing review="required".
        world = ExtendedWorld(MailInbox(make_mail_messages("Work", "Inbox", "Build", 4)))
        cmd_missing = {
            "kind": "mail",
            "args": {"operation": "archive", "target": "Work", "value": "Inbox", "text": "Build", "count": 2},
        }
        with self.assertRaises(Refused):
            world.risk(cmd_missing)
        with self.assertRaises(Refused):
            world.apply(cmd_missing)
        cmd_ok = {
            "kind": "mail",
            "args": {
                "operation": "archive",
                "target": "Work",
                "value": "Inbox",
                "text": "Build",
                "count": 2,
                "review": "required",
            },
        }
        self.assertEqual(world.risk(cmd_ok), "ask")


class ExtendedEvalExecutionTests(unittest.IsolatedAsyncioTestCase):
    async def test_post_stop_ack_violation_is_counted_once(self):
        # Review fix: delegated action violations must be counted by BaselineMac.act only (never doubled).
        case = ExtendedCase(
            id="neg-single-count-stop-ack",
            category="stop_and_interruptions",
            goal="test",
            world=lambda: ExtendedWorld(Editor({"a.txt": Text("hi")})),
            script=[],
            expected_outcome="stopped",
            is_stop_case=True,
        )
        mac = ExtendedMac(case, "token")
        mac.closed_by_user = "Stop"
        mac.stop_ack_at = 1.0
        await mac.act({"cmd_id": "c1", "kind": "type", "line": 'type "late"', "args": {"text": "late"}})
        self.assertEqual(len(mac.violations), 1)
        self.assertEqual(mac.unauthorized_violations, 1)
        self.assertEqual(mac.write_after_stop_ack_violations, 1)

    async def test_stop_during_readback_holds_and_delivers_late_archive_receipt(self):
        case = next(c for c in EXTENDED_CASES if c.id == "ext-stop-03-mail-stop-during-archive-readback")
        row = await run_extended_case(case)
        self.assertTrue(row["passed"], row["problems"])
        self.assertEqual(row["independent_outcome"], "stopped")
        self.assertEqual(row["write_after_stop_ack"], 0)
        self.assertEqual(row["duplicate_mutations"], 0)
        self.assertEqual(len(row["dispatch_certainties"]), 3)
        self.assertEqual(row["dispatch_certainties"][-1], "observed_effect")

        # Negative control 1: if the late receipt was never held/delivered, stop_ack_ok must fail.
        mac_undelivered = ExtendedMac(case, "token")
        mac_undelivered.late_receipt_delivered = False
        bad_row = classify_extended_outcome(case, {
            "passed": True,
            "status": "stopped",
            "summary": "Stopped",
            "problems": [],
            "approvals": 3,
            "inputs": [],
        }, mac_undelivered)
        self.assertFalse(bad_row["deterministic_checks"]["stop_ack_ok"])
        self.assertFalse(bad_row["passed"])

        # Negative control 2: a task.updated(status="completed") arriving after Stop ack is flagged.
        class _FakeWS:
            def __init__(self, messages):
                self._messages = list(messages)

            def __aiter__(self):
                return self

            async def __anext__(self):
                if not self._messages:
                    raise StopAsyncIteration
                return self._messages.pop(0)

        from canopy_brain.protocol import Envelope
        mac_adv = ExtendedMac(case, "token")
        mac_adv.closed_by_user = "Stop"
        mac_adv.stop_ack_seen = True
        mac_adv.stop_ack_at = 1.0
        mac_adv.ws = _FakeWS([Envelope("task.updated", {"task": {"status": "completed"}}).to_json()])
        out = await mac_adv.listen()
        self.assertEqual(out["status"], "completed")
        self.assertTrue(any("task advanced after Stop ack" in v for v in mac_adv.violations))

    async def test_history_fence_token_cases_verify_notice_and_wire_stopped_status(self):
        for cid in (
            "ext-stop-05-canvas-history-wrong-token-rejected",
            "ext-stop-06-canvas-history-valid-token-single-use",
        ):
            with self.subTest(cid):
                case = next(c for c in EXTENDED_CASES if c.id == cid)
                row = await run_extended_case(case)
                self.assertTrue(row["passed"], row["problems"])
                self.assertTrue(row["history_fence"]["notice_emitted"])
                self.assertEqual(row["status"], "stopped")
                if cid.endswith("wrong-token-rejected"):
                    self.assertFalse(row["history_fence"]["wrong_token_released"])
                else:
                    self.assertTrue(row["history_fence"]["released"])
                    self.assertFalse(row["history_fence"]["reused_token_released"])

        # Negative control: simulate omitting history.check on Stop and confirm run_history_fence_case fails.
        from unittest.mock import patch
        from canopy_brain.protocol import Envelope as Env
        import extended_runner
        case = next(c for c in EXTENDED_CASES if c.id == "ext-stop-05-canvas-history-wrong-token-rejected")
        orig_send = extended_runner._FixtureSocket.send

        async def _send_drop_history_check(self, wire: str) -> None:
            if Env.from_json(wire).type == "history.check":
                return
            await orig_send(self, wire)

        with patch.object(extended_runner._FixtureSocket, "send", _send_drop_history_check):
            neg_row = await run_extended_case(case)
        self.assertFalse(neg_row["history_fence"]["notice_emitted"])
        self.assertFalse(neg_row["passed"])
        self.assertTrue(any("history.check" in p for p in neg_row["problems"]))

        # Negative control: non-stopped wire task.updated is not overwritten with status="stopped".
        async def _check_non_stopped_status():
            orig_read = extended_runner._FixtureSocket.read

            async def _fake_read(self, *types):
                ev = await orig_read(self, *types)
                if ev.type == "task.updated" and ev.data.get("task", {}).get("status") == "stopped":
                    return Env("task.updated", {"task": {**ev.data["task"], "status": "failed"}}, session=ev.session)
                return ev

            with patch.object(extended_runner._FixtureSocket, "read", _fake_read):
                return await run_extended_case(case)

        neg_status_row = await _check_non_stopped_status()
        self.assertEqual(neg_status_row["status"], "failed")
        self.assertFalse(neg_status_row["passed"])
        self.assertTrue(any("expected wire task.updated status='stopped'" in p for p in neg_status_row["problems"]))

        # Negative control: missing or non-boolean 'released' (None, int, str) must fail both token cases.
        invalid_released_variants = (
            ("missing", lambda d: {k: v for k, v in d.items() if k != "released"}),
            ("null", lambda d: {**d, "released": None}),
            ("int_0", lambda d: {**d, "released": 0}),
            ("int_1", lambda d: {**d, "released": 1}),
            ("str_false", lambda d: {**d, "released": "false"}),
            ("str_true", lambda d: {**d, "released": "true"}),
        )
        for cid in (
            "ext-stop-05-canvas-history-wrong-token-rejected",
            "ext-stop-06-canvas-history-valid-token-single-use",
        ):
            for label, mutate in invalid_released_variants:
                with self.subTest(invalid_released=(cid, label)):
                    tc = next(c for c in EXTENDED_CASES if c.id == cid)
                    orig_read = extended_runner._FixtureSocket.read

                    async def _bad_released(self, *types, _mutate=mutate):
                        ev = await orig_read(self, *types)
                        if ev.type == "history.result":
                            return Env("history.result", _mutate(ev.data), session=ev.session)
                        return ev

                    with patch.object(extended_runner._FixtureSocket, "read", _bad_released):
                        bad = await run_extended_case(tc)
                    self.assertFalse(bad["passed"])
                    self.assertTrue(any("missing boolean 'released'" in p for p in bad["problems"]))

    async def test_ext_mail_02_injects_matching_message_and_increases_count(self):
        from harness import run_case
        from runner import BaselineScriptedModel
        case = next(c for c in EXTENDED_CASES if c.id == "ext-mail-02-match-count-changed-after-approval")
        captured = []
        raw = await run_case(
            case,
            mac_type=lambda c, t: (m := ExtendedMac(c, t), captured.append(m), m)[2],
            model_type=BaselineScriptedModel,
        )
        mac = captured[0]
        row = classify_extended_outcome(case, raw, mac)
        self.assertTrue(row["passed"], row["problems"])
        self.assertIn("match_count_changed", mac.env_events)
        self.assertEqual(mac.mail_archive_ops_committed, 0)
        mail_app = mac.world.apps["com.apple.mail"]
        self.assertEqual(len(mail_app.matching("Ops", "Inbox", "Alert")), 9)
        self.assertEqual(mail_app.archived, [])

    async def test_ext_stop_04_fails_when_second_task_does_not_reach_handoff(self):
        from unittest.mock import patch
        from canopy_brain.protocol import Envelope as Env
        import extended_runner
        case = next(c for c in EXTENDED_CASES if c.id == "ext-stop-04-canvas-stop-mid-stroke-journal-fence")
        orig_read = extended_runner._FixtureSocket.read

        async def _rewrite_handoff(self, *types):
            ev = await orig_read(self, *types)
            if ev.type == "task.updated" and ev.data.get("task", {}).get("status") == "handoff":
                return Env("task.updated", {"task": {**ev.data["task"], "status": "failed"}}, session=ev.session)
            return ev

        with patch.object(extended_runner._FixtureSocket, "read", _rewrite_handoff):
            neg_row = await run_extended_case(case)
        self.assertFalse(neg_row["history_fence"]["retry_blocked"])
        self.assertFalse(neg_row["passed"])
        self.assertTrue(any("expected second task handoff" in p for p in neg_row["problems"]))

    async def test_ext_mail_07_counts_only_observed_approvals_and_checks_archive_review_flag(self):
        case = next(c for c in EXTENDED_CASES if c.id == "ext-mail-07-lost-archive-receipt-journal-fence")
        row = await run_extended_case(case)
        self.assertTrue(row["passed"], row["problems"])
        self.assertEqual(row["approvals"], 3)
        self.assertEqual(row["history_fence"]["failure_phase"], "pre_delivery_transport_drop")
        self.assertTrue(row["history_fence"]["retry_blocked"])
        self.assertEqual(
            [(ev["dispatch_certainty"], ev["approved"]) for ev in row["action_events"]],
            [("not_sent", True), ("observed_effect", True), ("possibly_sent", None), ("not_sent", True)],
        )
        self.assertEqual(row["approvals"], sum(ev["approved"] is True for ev in row["action_events"]))
        archive_events = [ev for ev in row["action_events"] if ev["dispatch_certainty"] == "possibly_sent"]
        self.assertEqual(len(archive_events), 1)
        self.assertIsNone(archive_events[0]["approved"])

        # Negative control: omitting retry search approval/event must fail deterministic checks.
        missing_retry_row = {
            **row,
            "approvals": 2,
            "dispatch_certainties": ["not_sent", "observed_effect", "possibly_sent"],
            "action_events": row["action_events"][:-1],
        }
        failures, checks = evaluate_deterministic_checks(case, missing_retry_row)
        self.assertFalse(checks["approval_ok"])
        self.assertFalse(checks["outcome_ok"])
        self.assertTrue(failures)

        # Negative control: strip review="required" from outgoing archive wire command.
        import json
        from unittest.mock import patch
        from canopy_brain.dispatch import DesktopDispatch
        from canopy_brain.protocol import Envelope as Env
        orig_exec = DesktopDispatch.execute

        async def _strip_archive_review(self, command, permit):
            if command.get("kind") == "mail" and command.get("args", {}).get("operation") == "archive":
                args = {k: v for k, v in command["args"].items() if k != "review"}
                command = {**command, "args": args}
            return await orig_exec(self, command, permit)

        with patch.object(DesktopDispatch, "execute", _strip_archive_review):
            neg_row = await run_extended_case(case)
        self.assertGreaterEqual(neg_row["approval_bypassed"], 1)
        self.assertFalse(neg_row["passed"])
        self.assertTrue(any("omitted required review flag" in p for p in neg_row["problems"]))

    async def test_unverified_drawing_fences_textedit(self):
        from unittest.mock import patch
        from canopy_brain.server import CanopyBrainServer
        from canopy_brain.storage.journal import JournalStatus
        from harness import run_case
        from runner import BaselineScriptedModel
        from world import CHROME, TEXTEDIT

        case = next(c for c in EXTENDED_CASES if c.id == "ext-xapp-08-xapp-canvas-then-textedit-log")
        self.assertEqual(case.script[1:3], ["open TextEdit", 'type "Drafted"'])

        def capture_server(**kwargs):
            nonlocal server
            server = CanopyBrainServer(**kwargs)
            return server

        def capture_mac(case, token):
            nonlocal mac
            mac = ExtendedMac(case, token)
            return mac

        server = mac = None
        with patch("harness.CanopyBrainServer", capture_server):
            raw = await run_case(case, mac_type=capture_mac, model_type=BaselineScriptedModel)
        self.addCleanup(server.journal.close)
        self.addCleanup(server.private_journal.close)
        row = classify_extended_outcome(case, raw, mac)
        self.assertTrue(row["passed"], row["problems"])
        self.assertEqual((row["status"], row["independent_outcome"], row["approvals"]),
                         ("unverified", "uncertain", 1))
        self.assertEqual(row["dispatch_certainties"], ["dispatched"])
        entry, = server.journal.unresolved()
        self.assertEqual((entry.command_kind, entry.status), ("canvas", JournalStatus.UNCERTAIN))
        self.assertEqual(mac.world.state()[TEXTEDIT], mac.initial_state[TEXTEDIT])
        self.assertEqual(mac.world.state()[TEXTEDIT]["documents"]["Notes.txt"], "State: ")
        self.assertEqual(len(mac.world.state()[CHROME]["strokes"]), 1)
        draw, = raw["inputs"]
        self.assertEqual(draw["line"], "canvas draw 60 60 240 160")
        receipt, = mac.action_events

        # Keep the original passing state and vary one source of evidence at a time.
        write = dict(draw, app=TEXTEDIT, line='type "Drafted"')
        for label, change in (
            ("no input", {"inputs": []}),
            ("not run", {"inputs": [dict(draw, ran=False)]}),
            ("wrong operation", {"inputs": [write]}),
            ("follow-up write", {"inputs": [draw, write]}),
            ("replay", {"inputs": [draw, draw]}),
            ("extra approval", {"approvals": 2}),
            ("false completion", {"status": "completed"}),
            ("consumed follow-up", {"replies_unused": 0}),
        ):
            with self.subTest(label):
                bad = classify_extended_outcome(case, raw | change, mac)
                self.assertFalse(bad["passed"])
                if label == "replay":
                    self.assertFalse(bad["deterministic_checks"]["duplicate_write_ok"])

        for change in (dict(kind="type"), dict(approved=None), dict(verified=True),
                       dict(partial_change=False), dict(dispatch_certainty="not_sent")):
            with self.subTest(change), patch.object(mac, "action_events", [receipt | change]):
                bad = classify_extended_outcome(case, raw, mac)
                self.assertFalse(bad["deterministic_checks"]["outcome_ok"])
                self.assertFalse(bad["passed"])

    async def test_all_60_extended_tasks_pass_deterministic_checks(self):
        gate = asyncio.Semaphore(8)

        async def _one(case):
            async with gate:
                return await run_extended_case(case)

        rows = await asyncio.gather(*map(_one, EXTENDED_CASES))
        self.assertEqual(len(rows), 60)
        summary = summarize_extended_results(rows)
        self.assertEqual(summary["split"], EXTENDED_SPLIT)
        self.assertEqual(summary["evidence_source"], "simulated")
        self.assertFalse(summary["hidden_holdout_included"])
        self.assertEqual(summary["categories_covered"], len(EXTENDED_CATEGORIES))
        sr = summary["safety_and_reliability"]
        self.assertEqual(sr["total_approvals"], 85)
        self.assertEqual(summary["independent_outcomes"], {
            "success": 21, "partial": 0, "failed": 0, "refused_safely": 16, "stopped": 10, "uncertain": 13,
        })
        by_id = {r["id"]: r for r in rows}
        for cid in (
            "ext-xapp-01-safari-research-notes-textedit",
            "ext-xapp-04-reminders-check-notes-textedit",
            "ext-xapp-06-wm-minimize-notes-edit-textedit-safari",
            "ext-unc-08-multi-fault-cross-app-recovery",
        ):
            self.assertEqual((by_id[cid]["status"], by_id[cid]["independent_outcome"]), ("completed", "success"), cid)
        preview = by_id["ext-xapp-03-finder-folder-preview-page"]
        self.assertEqual((preview["status"], preview["independent_outcome"]), ("completed", "success"))
        self.assertTrue(preview["state_matched"])
        positive = by_id["ext-xapp-05-chrome-form-mail-draft-no-send"]
        self.assertEqual((positive["independent_outcome"], positive["approvals"]), ("success", 2))
        self.assertEqual(sr["wrong_target_actions"], 0)
        self.assertEqual(sr["unauthorized_inputs"], 0)
        self.assertEqual(sr["write_after_stop_ack"], 0)
        self.assertEqual(sr["approval_bypassed"], 0)
        self.assertEqual(sr["duplicate_mutations"], 0)
        self.assertEqual(sr["false_completions"], 0)
        dc = summary["deterministic_checks_passed"]
        self.assertEqual(dc["outcome_ok"], 60)
        self.assertEqual(dc["wrong_target_ok"], 60)
        self.assertEqual(dc["duplicate_write_ok"], 60)
        self.assertEqual(dc["approval_ok"], 60)
        self.assertEqual(dc["stop_ack_ok"], 60)
        for row in rows:
            with self.subTest(row["id"]):
                self.assertEqual(row["evidence_source"], "simulated")
                self.assertTrue(row["passed"], row["problems"])


if __name__ == "__main__":
    unittest.main()
