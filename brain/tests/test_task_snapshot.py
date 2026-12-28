"""Synthetic owner and native evidence only. No server or desktop."""
from dataclasses import replace
from pathlib import Path
import unittest

from canopy_brain.storage.journal import ActionJournal, JournalStatus as Status
from canopy_brain.task_plan import Obstacle, TaskPlan
from canopy_brain.task_snapshot import Native, Outcome, PauseOwner, Receipt, Run, Snapshot


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.db = ActionJournal(Path(":memory:"), comparison_key=b"x" * 32)
        self.addCleanup(self.db.close)
        plan = TaskPlan.parse("Open A then B then C",
                              '[[],[["app","A",[]],["app","B",[1]],["app","C",[2]]]]')
        rows = []
        for node, name in enumerate("AB", 1):
            rows.append(dict(action="open", activated=name, evidence="Foreground app verified"))
            plan = plan.observe(node, rows, cmd_id=name)
            self.write(name)
        self.run = Run("task", "session", plan, self.db, self.db.generation)
        self.owner = PauseOwner(self.run)
        self.rows = tuple(Receipt(self.run, name, node, 1, "open", "fixture") for node, name in enumerate("AB", 1))

    def write(self, cmd, status=Status.VERIFIED, kind="open"):
        key = self.db.record_intent(session_id="session", action_id=cmd, permit_id="p" + cmd,
                                    target_app="fixture", command_kind=kind)
        if status != Status.INTENT:
            self.assertTrue(self.db.mark(key, Status.DISPATCHED))
            if status != Status.DISPATCHED:
                self.assertTrue(self.db.mark(key, status))
        return key

    def capture(self, **changes):
        pause = self.owner.wait()
        return replace(Snapshot(pause, self.rows, True, (), 0, 0, Native(pause, True, True)), **changes)

    def decide(self, **changes):
        shot = self.capture(**changes)
        return self.owner.continue_once(shot.pause, shot)

    def test_repeat_wait_supersedes_old_continue_and_never_replays(self):
        first = self.capture()
        second = self.capture()
        self.assertIs(first.pause.run.plan, second.pause.run.plan)
        self.assertEqual(self.owner.continue_once(first.pause, first), Outcome.STALE)
        self.assertEqual(self.owner.continue_once(second.pause, second), Outcome.RECHECK)
        self.assertEqual(self.owner.continue_once(second.pause, second), Outcome.STALE)
        self.assertEqual(len(self.db.recent()), 2)

    def test_stop_wins_even_without_evidence(self):
        shot = self.capture()
        self.assertEqual(self.owner.stop(), Outcome.STOP)
        self.assertIsNone(self.owner.wait())
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.STOP)

    def test_order_identity_and_off_plan(self):
        a, b = self.rows
        for rows in [(b, a), (a, a), (a,), (a, b, replace(b, cmd_id="extra")),
                     (a, replace(b, cmd_id="A")), (a, replace(b, node=1)),
                     (a, replace(b, revision=True)), (a, replace(b, action="type")),
                     (a, replace(b, run=replace(self.run)))]:
            self.assertEqual(self.decide(receipts=rows), Outcome.GAP)

    def test_different_session_cannot_claim_same_command_ids(self):
        run = replace(self.run, session_id="other")
        self.owner = PauseOwner(run)
        self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)), Outcome.GAP)

    def test_sent_and_pending_without_graph_nodes(self):
        for changes in [dict(recovery_sent=1), dict(press_sent=1), dict(pending=("unknown",))]:
            self.assertEqual(self.decide(**changes), Outcome.UNSETTLED)
        self.owner = PauseOwner(replace(self.run, plan=self.run.plan.mark_sent(3)))
        self.assertEqual(self.decide(), Outcome.UNSETTLED)

    def test_verified_but_wrong_target_also_marks_sent(self):
        row = dict(action="open", activated="D", evidence="Foreground app verified")
        plan = self.run.plan.observe(3, [{}, {}, row], cmd_id="C")
        self.assertEqual(plan.sent, (3,))
        self.owner = PauseOwner(replace(self.run, plan=plan))
        self.assertEqual(self.decide(), Outcome.UNSETTLED)

    def test_late_mail_verified_is_still_a_gap(self):
        key = self.write("mail1", Status.UNCERTAIN, "mail")
        shot = self.capture()
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.UNSETTLED)
        self.assertTrue(self.db.reconcile(key, Status.VERIFIED))
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.STALE)
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_mail_zero_dispatch_does_not_clear_native_fence(self):
        key = self.write("mail2", Status.UNCERTAIN, "mail")
        self.assertTrue(self.db.reconcile(key, Status.NOT_SENT))
        self.assertEqual(self.decide(native=None), Outcome.UNKNOWN)
        for drained, clear in [(False, True), (True, False), (True, 1)]:
            shot = self.capture()
            blocked = replace(shot, native=Native(shot.pause, drained, clear))
            self.assertEqual(self.owner.continue_once(shot.pause, blocked), Outcome.UNKNOWN)
        self.assertEqual(self.decide(), Outcome.RECHECK)

    def test_unresolved_and_hidden_history(self):
        self.write("stroke", Status.STOPPED, "canvas")
        for i in range(24):
            self.write(str(i), Status.NOT_SENT)
        self.assertEqual(self.decide(), Outcome.UNSETTLED)
        self.db.clear_history()
        self.assertEqual(self.decide(), Outcome.UNKNOWN)
        self.assertEqual(self.db.unresolved_count(), 1)

    def test_restart_missing_or_stale_proof(self):
        old = self.capture()
        self.owner = PauseOwner(replace(self.run))
        self.assertEqual(self.owner.continue_once(old.pause, old), Outcome.STALE)
        for changes in [dict(complete=False), dict(pending=None), dict(press_sent=False),
                        dict(receipts=None), dict(native=old.native)]:
            self.assertEqual(self.decide(**changes), Outcome.UNKNOWN)
        pause = self.owner.wait()
        self.assertEqual(self.owner.continue_once(pause, None), Outcome.UNKNOWN)
        self.assertEqual(self.owner.continue_once(pause, old), Outcome.STALE)

    def test_changes_after_wait_are_seen_at_continue(self):
        shot = self.capture()
        self.write("stroke", Status.DISPATCHED, "canvas")
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.UNSETTLED)

    def test_missing_journal_rows_and_invalid_plan_bindings(self):
        empty = ActionJournal(Path(":memory:"), comparison_key=b"y" * 32)
        self.addCleanup(empty.close)
        run = replace(self.run, journal=empty)
        self.owner = PauseOwner(run)
        self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)), Outcome.GAP)
        first, second = self.run.plan.results
        for bad in [replace(second, receipt=1), replace(second, cmd_id=None),
                    replace(second, cmd_id="A"), replace(second, plan_revision=2)]:
            plan = replace(self.run.plan, results=(first, bad))
            run = replace(self.run, plan=plan)
            self.owner = PauseOwner(run)
            rows = tuple(replace(r, run=run) for r in self.rows)
            self.assertEqual(self.decide(receipts=rows), Outcome.GAP)

    def test_unknown_owner_inputs(self):
        for run in [replace(self.run, journal=None), replace(self.run, plan=None),
                    replace(self.run, generation=True), replace(self.run, task_id=" ")]:
            self.owner = PauseOwner(run)
            self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)),
                             Outcome.UNKNOWN)

    def test_unavailable_history(self):
        self.db.close()
        self.assertEqual(self.decide(), Outcome.UNKNOWN)

    def test_checked_mail_disappearance_survives_repeated_wait(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        self.owner.wait()
        self.assertTrue(self.db.release_checked(key))
        self.assertEqual(self.decide(), Outcome.GAP)
        self.owner = PauseOwner(self.run)
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_hidden_mail_settled_between_run_start_and_first_wait(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        self.db.clear_history()
        plan = replace(self.run.plan, results=())
        self.run = Run("task", "session", plan, self.db, self.db.generation)
        self.rows = ()
        self.assertTrue(self.db.reconcile(key, Status.VERIFIED))
        self.assertEqual(self.db.generation, self.run.generation)
        self.owner = PauseOwner(self.run)
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_stop_shared_by_all_owners_of_run(self):
        old = self.capture()
        PauseOwner(self.run).stop()
        self.assertEqual(self.owner.continue_once(old.pause, old), Outcome.STOP)
        self.assertIsNone(PauseOwner(self.run).wait())

    def test_interrupt_during_inspection(self):
        from unittest.mock import patch
        from canopy_brain import task_snapshot

        inspect = task_snapshot._inspect
        for interrupt, expected in [(self.owner.wait, Outcome.STALE), (self.owner.stop, Outcome.STOP)]:
            shot = self.capture()

            def interrupted(snapshot):
                result = inspect(snapshot)
                interrupt()
                return result

            with self.subTest(expected=expected), patch.object(task_snapshot, "_inspect", interrupted):
                self.assertEqual(self.owner.continue_once(shot.pause, shot), expected)

    def test_target_and_missing_proof(self):
        a, b = self.rows
        self.assertEqual(self.decide(receipts=(a, replace(b, target_app=None))), Outcome.UNKNOWN)
        self.assertEqual(self.decide(receipts=(a, replace(b, target_app="other"))), Outcome.GAP)
        run = replace(self.run, plan=replace(self.run.plan, obstacle=Obstacle.REVIEW))
        self.owner = PauseOwner(run)
        self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)), Outcome.UNSETTLED)

    def test_newer_pause_already_consumed_still_supersedes_inspection(self):
        from unittest.mock import patch
        from canopy_brain import task_snapshot

        shot = self.capture()
        inspect = task_snapshot._inspect

        def interrupted(snapshot):
            result = inspect(snapshot)
            other = PauseOwner(self.run)
            newer = other.wait()
            self.assertEqual(other.continue_once(newer, None), Outcome.UNKNOWN)
            return result

        with patch.object(task_snapshot, "_inspect", interrupted):
            self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.STALE)

    def test_release_before_first_wait_without_intermediate_observation(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        self.assertTrue(self.db.release_checked(key))
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_release_before_first_wait_of_already_unresolved_action(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        run = replace(self.run)
        self.owner = PauseOwner(run)
        self.assertTrue(self.db.release_checked(key))
        self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)), Outcome.GAP)

    def test_contradictory_journal_time_cannot_support_receipt_order(self):
        self.db._conn.execute("UPDATE action_journal SET created_at=CASE rowid WHEN 1 THEN 200 ELSE 100 END")
        self.db._conn.commit()
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_pre_wait_release_among_settled_zero_dispatch_rows(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        self.assertTrue(self.db.release_checked(key))
        for i in range(5):
            self.write(str(i), Status.NOT_SENT)
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_direct_not_sent_without_deletion(self):
        key = self.write("direct", Status.INTENT, "mail")
        self.assertTrue(self.db.mark(key, Status.NOT_SENT))
        self.assertEqual(self.decide(), Outcome.RECHECK)

    def test_short_transitions_cannot_hide_mail_deletion(self):
        for released, start, count, settle in [
            (Status.UNCERTAIN, Status.INTENT, 4, self.db.mark),
            (Status.UNCERTAIN, Status.DISPATCHED, 4, self.db.reconcile),
            (Status.INTENT, Status.INTENT, 2, self.db.mark),
            (Status.INTENT, Status.INTENT, 1, self.db.reconcile),
        ]:
            with self.subTest(released=released, start=start, count=count):
                run = replace(self.run)
                self.owner = PauseOwner(run)
                self.assertTrue(self.db.release_checked(self.write("late", released, "mail")))
                for i in range(count):
                    key = self.write(f"{start}-{count}-{i}", start, "mail")
                    self.assertTrue(settle(key, Status.NOT_SENT))
                self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)), Outcome.GAP)

    def test_lost_trigger_blocks_even_after_reinstallation(self):
        self.db._conn.execute("DROP TRIGGER temp.pause_count_delete")
        self.assertEqual(self.decide(), Outcome.UNKNOWN)
        replace(self.run)  # another synthetic run reinstalls the trigger
        self.assertEqual(self.decide(), Outcome.UNKNOWN)

    def test_deletion_counter_only_lives_in_temp(self):
        db = self.db._conn
        self.assertEqual(db.execute("SELECT count(*) FROM main.sqlite_schema WHERE name LIKE 'pause_%'").fetchone(),
                         (0,))
        for i in range(3):
            self.assertTrue(self.db.release_checked(self.write(str(i), Status.UNCERTAIN, "mail")))
        self.assertEqual(db.execute("SELECT * FROM temp.pause_deletions").fetchall(), [(3,)])

    def test_rollback_restores_mail_and_deletion_counter(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        db = self.db._conn
        db.execute("BEGIN")
        try:
            db.execute("DELETE FROM action_journal WHERE action_id=?", (key,))
            self.assertEqual(db.execute("SELECT n FROM temp.pause_deletions").fetchone(), (1,))
        finally:
            db.rollback()
        self.assertEqual(db.execute("SELECT n FROM temp.pause_deletions").fetchone(), (0,))
        self.assertEqual(self.decide(), Outcome.UNSETTLED)
        self.assertTrue(self.db.reconcile(key, Status.NOT_SENT))
        self.assertEqual(self.decide(), Outcome.RECHECK)

    def test_overlapping_runs_preserve_independent_deletion_baselines(self):
        first = self.capture()
        self.assertTrue(self.db.release_checked(self.write("early", Status.UNCERTAIN, "mail")))
        second = Run("second", "session", self.run.plan, self.db, self.db.generation)
        self.owner = PauseOwner(second)
        rows = tuple(replace(r, run=second) for r in self.rows)
        self.assertEqual(self.decide(receipts=rows), Outcome.RECHECK)
        self.assertEqual(PauseOwner(self.run).continue_once(first.pause, first), Outcome.GAP)
        self.assertTrue(self.db.release_checked(self.write("later", Status.UNCERTAIN, "mail")))
        self.assertEqual(self.decide(receipts=rows), Outcome.GAP)
        self.owner = PauseOwner(self.run)
        self.assertEqual(self.decide(), Outcome.GAP)

    def test_other_connection_release_stays_blocked(self):
        from tempfile import TemporaryDirectory

        with TemporaryDirectory() as directory:
            path = Path(directory) / "synthetic.db"
            first = ActionJournal(path, comparison_key=b"x" * 32)
            second = ActionJournal(path, comparison_key=b"x" * 32)
            try:
                plan = replace(self.run.plan, results=())
                self.owner = PauseOwner(Run("task", "session", plan, first, first.generation))
                self.assertEqual(self.decide(receipts=()), Outcome.RECHECK)
                key = second.record_intent(session_id="other", permit_id="p", action_id="late",
                                           command_kind="mail", target_app="fixture")
                self.assertTrue(second.release_checked(key))
                self.assertEqual(self.decide(receipts=()), Outcome.UNKNOWN)
                self.assertEqual(self.decide(receipts=()), Outcome.UNKNOWN)
            finally:
                second.close()
                first.close()

    def test_run_inside_delete_transaction_cannot_establish_baseline(self):
        key = self.write("before", Status.NOT_SENT, "mail")
        db = self.db._conn
        db.execute("BEGIN")
        db.execute("DELETE FROM action_journal WHERE action_id=?", (key,))
        run = replace(self.run)
        self.assertTrue(db.in_transaction)
        db.rollback()
        self.assertTrue(self.db.release_checked(self.write("after", Status.UNCERTAIN, "mail")))
        self.owner = PauseOwner(run)
        self.assertEqual(self.decide(receipts=tuple(replace(r, run=run) for r in self.rows)), Outcome.UNKNOWN)

    def test_lost_counter_never_breaks_journal_writes(self):
        self.db._conn.execute("DROP TABLE temp.pause_deletions")
        self.assertTrue(self.db.release_checked(self.write("released", Status.UNCERTAIN, "mail")))
        self.assertTrue(self.db.reconcile(self.write("settled", Status.UNCERTAIN, "mail"), Status.NOT_SENT))
        hidden = self.write("hidden", Status.UNCERTAIN, "mail")
        self.db.clear_history()
        self.assertTrue(self.db.reconcile(hidden, Status.VERIFIED))
        self.assertEqual(self.db.unresolved_count(), 0)
        self.assertEqual(self.decide(), Outcome.UNKNOWN)

    def test_monitor_replacement_does_not_restore_prior_baseline(self):
        db = self.db._conn
        db.execute("DROP TRIGGER temp.pause_count_delete")
        db.execute("DROP TABLE temp.pause_deletions")
        self.assertTrue(self.db.release_checked(self.write("late", Status.UNCERTAIN, "mail")))
        fresh = replace(self.run)
        self.assertEqual(self.decide(), Outcome.UNKNOWN)
        self.owner = PauseOwner(fresh)
        self.assertEqual(self.decide(receipts=tuple(replace(r, run=fresh) for r in self.rows)), Outcome.RECHECK)

    def test_same_name_trigger_without_observation_cannot_clear_fence(self):
        db = self.db._conn
        db.execute("DROP TRIGGER temp.pause_count_delete")
        db.execute("CREATE TEMP TRIGGER pause_count_delete AFTER DELETE ON main.action_journal "
                   "BEGIN SELECT 1; END")
        self.assertTrue(self.db.release_checked(self.write("late", Status.UNCERTAIN, "mail")))
        self.assertEqual(self.decide(), Outcome.UNKNOWN)

    def test_interrupted_counter_reinstall_cannot_revive_old_run(self):
        self.assertTrue(self.db.release_checked(self.write("late", Status.UNCERTAIN, "mail")))
        db = self.db._conn
        db.execute("DROP TABLE temp.pause_deletions")
        # SQLite refuses to replace the callback while a statement is active.
        reader = db.execute("SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3")
        try:
            reader.fetchone()
            interrupted = replace(self.run)
        finally:
            reader.close()
        self.assertTrue(interrupted._state.incomplete)
        fresh = replace(self.run)
        self.assertFalse(fresh._state.incomplete)
        self.assertEqual(self.decide(), Outcome.UNKNOWN)

    def test_journal_writes_survive_interrupted_monitor_reinstall(self):
        db = self.db._conn
        db.execute("DROP TABLE temp.pause_deletions")
        reader = db.execute("SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3")
        try:
            reader.fetchone()
            interrupted = replace(self.run)
            self.assertTrue(interrupted._state.incomplete)
            settled = self.write("settled", Status.UNCERTAIN, "mail")
            self.assertTrue(self.db.reconcile(settled, Status.NOT_SENT))
            released = self.write("released", Status.UNCERTAIN, "mail")
            self.assertTrue(self.db.release_checked(released))
            self.assertEqual(self.db.unresolved_count(), 0)
        finally:
            reader.close()

        fresh = replace(self.run)
        for run, expected in [(self.run, Outcome.UNKNOWN), (interrupted, Outcome.UNKNOWN),
                              (fresh, Outcome.RECHECK)]:
            self.owner = PauseOwner(run)
            rows = tuple(replace(row, run=run) for row in self.rows)
            self.assertEqual(self.decide(receipts=rows), expected)
        self.assertTrue(self.db.release_checked(self.write("later", Status.UNCERTAIN, "mail")))
        self.assertEqual(self.decide(receipts=rows), Outcome.GAP)

    def test_continue_rejects_uncommitted_mail_settlement(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        shot = self.capture()
        db = self.db._conn
        db.execute("BEGIN")
        try:
            db.execute("UPDATE action_journal SET status='not_sent' WHERE action_id=?", (key,))
            self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.UNKNOWN)
            self.assertTrue(db.in_transaction)
        finally:
            db.rollback()
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.UNSETTLED)
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.STALE)
        self.assertTrue(self.db.reconcile(key, Status.NOT_SENT))
        self.assertEqual(self.decide(), Outcome.RECHECK)

    def test_continue_after_committed_settlement_still_one_use(self):
        key = self.write("late", Status.UNCERTAIN, "mail")
        shot = self.capture()
        db = self.db._conn
        with db:
            db.execute("BEGIN")
            db.execute("UPDATE action_journal SET status='not_sent' WHERE action_id=?", (key,))
            self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.UNKNOWN)
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.RECHECK)
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.STALE)

    def wait_during_intent(self):
        db = self.db._conn
        db.execute("BEGIN")
        db.execute("""
            INSERT INTO action_journal
                (action_id, session_id, permit_id, command_kind, target_app, status, created_at, updated_at, reason)
            VALUES ('pending', 'session', 'permit', 'mail', 'fixture', 'intent', 1, 1, 'recorded')
        """)
        shot = self.capture()
        self.assertTrue(db.in_transaction)
        return shot

    def test_wait_ignores_rolled_back_intent_across_pauses(self):
        shot = self.wait_during_intent()
        self.db._conn.rollback()
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.RECHECK)
        self.assertEqual(self.decide(), Outcome.RECHECK)

    def test_continue_sees_intent_committed_after_wait(self):
        shot = self.wait_during_intent()
        self.db._conn.commit()
        self.assertEqual(self.owner.continue_once(shot.pause, shot), Outcome.UNSETTLED)
        self.assertEqual(self.decide(), Outcome.UNSETTLED)
