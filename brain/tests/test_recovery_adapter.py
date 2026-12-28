"""Disposable SQLite journals and synthetic observations. No execution path."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event
import unittest
from unittest.mock import patch

from canopy_brain.recovery_adapter import Approval, Evidence, RecoveryAdapter, Target, cold_restart
from canopy_brain.storage.journal import ActionJournal, JournalStatus as Status
from canopy_brain.task_plan import TaskPlan
from canopy_brain.task_snapshot import Native, Outcome, PauseOwner, Receipt, Run, Snapshot


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "fixture.sqlite"
        self.db = self.open_db()
        self.write("A", "open", Status.VERIFIED)
        plan = TaskPlan.parse("Open A then B", '[[],[["app","A",[]],["app","B",[1]]]]')
        plan = plan.observe(1, [dict(action="open", activated="A", evidence="Foreground app verified")],
                            cmd_id="A")
        self.run = Run("task", "session", plan, self.db, self.db.generation)
        self.target = Target("fixture", "window", "scope", "route")
        self.adapter = RecoveryAdapter(self.run, self.target)
        self.clock = self.enterContext(patch("canopy_brain.recovery_adapter.monotonic_ns", return_value=10))

    def open_db(self):
        journal = ActionJournal(self.path, comparison_key=b"x" * 32)
        self.addCleanup(journal.close)
        return journal

    def write(self, cmd, kind, status):
        key = self.db.record_intent(session_id="session", action_id=cmd, permit_id="p" + cmd,
                                    target_app="fixture", command_kind=kind)
        if status != Status.INTENT:
            self.assertTrue(self.db.mark(key, Status.DISPATCHED))
            if status != Status.DISPATCHED:
                self.assertTrue(self.db.mark(key, status))
        return key

    def attempt(self, request=None, **changes):
        request = request or self.adapter.pause()
        pause = request.pause
        receipt = Receipt(self.run, "A", 1, 1, "open", "fixture")
        shot = replace(Snapshot(pause, (receipt,), True, (), 0, 0, Native(pause, True, True)), **changes)
        now = request.issued_ns
        evidence = Evidence(request, shot, self.target, now + 1, now + 10, True)
        self.clock.return_value = now + 3
        return request, evidence, Approval(evidence, now + 2, True)

    def test_repeated_restart_and_wait_only_latest_can_recheck_once(self):
        before = self.db.recent()
        old = self.attempt()
        middle = self.attempt(self.adapter.restart(self.run))
        latest = self.attempt(self.adapter.restart(self.run))
        for args in (old, middle):
            self.assertEqual(self.adapter.recheck(*args), Outcome.STALE)
        self.assertEqual(self.adapter.recheck(*latest), Outcome.RECHECK)
        self.assertEqual(self.adapter.recheck(*latest), Outcome.STALE)
        self.assertEqual(self.db.recent(), before)
        self.assertEqual(self.run.plan, latest[0].pause.run.plan)

    def test_stop_retires_all_requests_and_owners(self):
        args = self.attempt()
        self.assertEqual(self.adapter.stop(), Outcome.STOP)
        self.assertEqual(self.adapter.recheck(*args), Outcome.STOP)
        self.assertIsNone(self.adapter.restart(self.run))
        self.assertIsNone(RecoveryAdapter(self.run, self.target).pause())

    def test_wrong_run_even_with_same_ids_retires_owner(self):
        args = self.attempt()
        other = Run("task", "session", self.run.plan, self.db, self.db.generation)
        self.assertIsNone(self.adapter.restart(other))
        self.assertEqual(self.adapter.recheck(*args), Outcome.STOP)
        self.assertIsNone(PauseOwner(self.run).wait())

    def test_cold_restart_cannot_rebuild_authority(self):
        self.assertIsNone(self.adapter.restart(None))
        self.assertIsNone(self.adapter.pause())
        self.db.close()
        for journal in (None, self.db, self.open_db(), self.open_db()):
            self.assertEqual(cold_restart(journal), Outcome.UNKNOWN)

    def test_interrupted_drawing_survives_reopen_and_history_clear(self):
        self.write("stroke", "canvas", Status.DISPATCHED)
        self.assertEqual(self.adapter.recheck(*self.attempt()), Outcome.UNSETTLED)
        self.db.clear_history()
        self.db.close()
        for _ in range(2):
            self.assertEqual(cold_restart(self.open_db()), Outcome.UNSETTLED)

    def test_late_mail_settlement_after_approval_is_still_off_plan(self):
        key = self.write("mail1", "mail", Status.UNCERTAIN)
        self.assertEqual(self.adapter.recheck(*self.attempt()), Outcome.UNSETTLED)
        args = self.attempt(self.adapter.restart(self.run))
        self.assertTrue(self.db.reconcile(key, Status.VERIFIED))
        self.assertEqual(self.adapter.recheck(*args), Outcome.GAP)

    def test_new_intent_between_approval_and_recheck(self):
        args = self.attempt()
        self.write("mail1", "mail", Status.INTENT)
        self.assertEqual(self.adapter.recheck(*args), Outcome.UNSETTLED)

    def test_deferred_read_requires_entirely_new_review(self):
        args = self.attempt()
        self.db._conn.execute("BEGIN")
        self.assertEqual(self.adapter.recheck(*args), Outcome.UNKNOWN)
        self.db._conn.rollback()
        self.assertEqual(self.adapter.recheck(*args), Outcome.STALE)
        fresh = self.attempt()
        self.assertEqual(self.adapter.recheck(fresh[0], *args[1:]), Outcome.UNKNOWN)
        self.assertEqual(self.adapter.recheck(*self.attempt()), Outcome.RECHECK)

    def test_missing_proof_and_both_sent_paths(self):
        for changes in (dict(native=None), dict(receipts=None), dict(complete=False)):
            self.assertEqual(self.adapter.recheck(*self.attempt(**changes)), Outcome.UNKNOWN)
        for changes in (dict(press_sent=1), dict(recovery_sent=1), dict(pending=("stroke",))):
            self.assertEqual(self.adapter.recheck(*self.attempt(**changes)), Outcome.UNSETTLED)

    def test_approval_is_explicit_and_bound_to_exact_observation(self):
        for change in (lambda a: None, lambda a: replace(a, granted=1),
                       lambda a: replace(a, evidence=replace(a.evidence)),
                       lambda a: replace(a, approved_ns=a.evidence.observed_ns - 1),
                       lambda a: replace(a, approved_ns=a.approved_ns + 5)):
            req, evidence, approval = self.attempt()
            self.assertEqual(self.adapter.recheck(req, evidence, change(approval)), Outcome.UNKNOWN)
            self.assertEqual(self.adapter.recheck(req, evidence, approval), Outcome.STALE)
        req, _, approval = self.attempt()
        self.assertEqual(self.adapter.recheck(req, None, approval), Outcome.UNKNOWN)

    def test_stale_or_swapped_observation(self):
        old = self.attempt()[1]
        for changes in (dict(snapshot=old.snapshot), dict(permissions_current=None),
                        dict(observed_ns=1), dict(expires_ns=1),
                        *(dict(target=replace(self.target, **{key: "other"}))
                          for key in ("app", "window", "scope", "route"))):
            req, evidence, approval = self.attempt()
            wrong = replace(evidence, **changes)
            self.assertEqual(self.adapter.recheck(req, wrong, replace(approval, evidence=wrong)), Outcome.UNKNOWN)

    def test_expiry_during_inspection(self):
        args = self.attempt()
        self.clock.side_effect = [13, 20]
        self.assertEqual(self.adapter.recheck(*args), Outcome.UNKNOWN)

    def test_stop_during_journal_inspection_wins(self):
        args = self.attempt()
        read = self.db._records

        def interrupted(*params):
            self.adapter.stop()
            return read(*params)

        with patch.object(self.db, "_records", interrupted):
            self.assertEqual(self.adapter.recheck(*args), Outcome.STOP)

    def test_same_task_receipt_from_different_run(self):
        other = Run("task", "session", self.run.plan, self.db, self.db.generation)
        wrong = Receipt(other, "A", 1, 1, "open", "fixture")
        self.assertEqual(self.adapter.recheck(*self.attempt(receipts=(wrong,))), Outcome.GAP)

    def test_confirmed_unsent_requires_new_native_clearance(self):
        key = self.write("mail1", "mail", Status.UNCERTAIN)
        request = self.adapter.restart(self.run)
        self.assertTrue(self.db.reconcile(key, Status.NOT_SENT))
        args = self.attempt(request, native=Native(request.pause, True, False))
        self.assertEqual(self.adapter.recheck(*args), Outcome.UNKNOWN)
        fresh = self.attempt(self.adapter.restart(self.run))
        self.assertEqual(self.adapter.recheck(*fresh), Outcome.RECHECK)

    def test_restart_during_inspection_supersedes_old_request(self):
        args = self.attempt()
        read = self.db._records
        latest = []

        def interrupted(*params):
            if not latest:
                latest.append(None)
                latest[0] = self.adapter.restart(self.run)
            return read(*params)

        with patch.object(self.db, "_records", interrupted):
            self.assertEqual(self.adapter.recheck(*args), Outcome.STALE)
        self.assertIsNotNone(latest[0])
        self.assertEqual(self.adapter.recheck(*self.attempt(latest[0])), Outcome.RECHECK)

    def test_explicit_permission_loss_retires_run_without_approval(self):
        request, evidence, _ = self.attempt()
        revoked = replace(evidence, permissions_current=False)
        self.assertEqual(self.adapter.recheck(request, revoked, None), Outcome.STOP)
        self.assertIsNone(self.adapter.restart(self.run))
        self.assertIsNone(RecoveryAdapter(self.run, self.target).pause())

    def test_stale_observation_cannot_retire_successor(self):
        request, evidence, _ = self.attempt()
        latest = self.attempt()
        revoked = replace(evidence, permissions_current=False)
        self.assertEqual(self.adapter.recheck(request, revoked, None), Outcome.STALE)
        self.assertEqual(self.adapter.recheck(*latest), Outcome.RECHECK)

    def test_exact_typed_prefix_required(self):
        row = Receipt(self.run, "A", 1, 1, "open", "fixture")
        for rows in ((), (row, row), (replace(row, revision=True),), (replace(row, revision=2),),
                     (replace(row, cmd_id="B"),), (replace(row, target_app="other"),)):
            self.assertEqual(self.adapter.recheck(*self.attempt(receipts=rows)), Outcome.GAP)

    def test_preempted_restart_cannot_replace_newer_pause(self):
        lock = self.adapter._lock
        reserved, resume = Event(), Event()

        class PreemptOnce:
            def __enter__(self):
                lock.acquire()

            def __exit__(self, *exc):
                lock.release()
                if not reserved.is_set():
                    reserved.set()
                    if not resume.wait(5):
                        raise AssertionError("newer restart did not complete")

        with patch.object(self.adapter, "_lock", PreemptOnce()), ThreadPoolExecutor(1) as pool:
            older = pool.submit(self.adapter.restart, self.run)
            try:
                self.assertTrue(reserved.wait(5))
                latest = self.adapter.restart(self.run)
            finally:
                resume.set()
            self.assertIsNone(older.result(timeout=5))
        self.assertIsNotNone(latest)
        args = self.attempt(latest)
        self.assertEqual(self.adapter.recheck(*args), Outcome.RECHECK)
        self.assertEqual(self.adapter.recheck(*args), Outcome.STALE)

    def test_stop_can_finish_during_restart_journal_scan(self):
        read = self.db.unresolved
        with ThreadPoolExecutor(1) as pool:
            def interrupted():
                stopped = pool.submit(self.adapter.stop)
                try:
                    self.assertEqual(stopped.result(timeout=5), Outcome.STOP)
                except TimeoutError:
                    self.fail("Stop blocked on the journal scan")
                return read()

            with patch.object(self.db, "unresolved", side_effect=interrupted) as scan:
                self.assertIsNone(self.adapter.restart(self.run))
                scan.assert_called_once_with()
        self.assertIsNone(self.adapter.pause())

    def test_restart_from_inspection_while_another_restart_needs_journal(self):
        args = self.attempt()
        read = self.db._records
        journal_lock = self.db._lock
        contended = Event()

        class BoundedJournalLock:
            def __enter__(self):
                if not journal_lock.acquire(blocking=False):
                    contended.set()
                    if not journal_lock.acquire(timeout=5):
                        raise AssertionError("restart deadlocked with journal callback")

            def __exit__(self, *exc):
                journal_lock.release()

        with ThreadPoolExecutor(1) as pool:
            older = latest = None

            def interrupted(*params):
                nonlocal older, latest
                if older is None:
                    older = pool.submit(self.adapter.restart, self.run)
                    self.assertTrue(contended.wait(5))
                    latest = self.adapter.restart(self.run)
                return read(*params)

            with patch.object(self.db, "_lock", BoundedJournalLock()), patch.object(
                    self.db, "_records", interrupted):
                self.assertEqual(self.adapter.recheck(*args), Outcome.STALE)
                self.assertIsNone(older.result(timeout=5))
        self.assertIsNotNone(latest)
        fresh = self.attempt(latest)
        self.assertEqual(self.adapter.recheck(*fresh), Outcome.RECHECK)
        self.assertEqual(self.adapter.recheck(*fresh), Outcome.STALE)
