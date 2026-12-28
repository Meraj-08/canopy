"""Offline coverage for redacted storage, clearance, and checked recovery."""

import json
import sqlite3
import stat
import tempfile
import unittest
from http.client import HTTPConnection
from pathlib import Path
from unittest.mock import patch

from canopy_brain.memory_graph import Capability, MemoryGraph
from canopy_brain.routines import Routine, RoutineStep
from canopy_brain.storage import ActionJournal, JournalStatus, PersistentStore
from canopy_brain.web_console import CanopyWebConsole, ConsoleSnapshot
from canopy_brain.workflows import RecoveryPlaybooks, WindowState, WindowTarget, WorkflowRunner, WorkflowSpec, WorkflowStep


SECRET = "sk-private-fixture-token"
PROMPT = "Find the private quarterly draft"
URL = "https://example.test/notes?token=private-query-fixture"
PRIVATE = (SECRET, PROMPT, URL, "private-query-fixture", "private-pixel", "private-audio", "private-transcript")


class StoragePrivacyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.journal = ActionJournal(self.directory / "journal.sqlite")
        self.graph = MemoryGraph(self.directory / "graph.sqlite")
        self.store = PersistentStore(self.directory / "scratch.sqlite")
        for name in ("store", "graph", "journal"):
            self.addCleanup(lambda name=name: getattr(self, name).close())

    def intent(self, **kwargs):
        return self.journal.record_intent(**(
            dict(session_id="session", permit_id="permit", command_kind="move_window", target_app="Demo")
            | kwargs
        ))

    def reopen(self):
        self.journal.close()
        self.journal = ActionJournal(self.directory / "journal.sqlite")

    def assert_redacted(self, data):
        for private in PRIVATE:
            self.assertNotIn(private.encode(), data)

    def assert_database_redacted(self):
        for path in self.directory.iterdir():
            self.assert_redacted(path.read_bytes())
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_payloads_are_excluded_from_disk_and_export(self):
        action = self.intent(session_id=PROMPT, permit_id=SECRET, target_app=URL,
                             command_kind=PROMPT, action_id=URL, effect=URL, route=URL, window=(URL, SECRET))
        self.journal.mark(action, JournalStatus.VERIFIED, reason=SECRET, elapsed_ms=12.5, cost_usd=0.007)
        self.graph.remember(PROMPT, "ax_locator", URL, {
            "role": "AXTextField", "text": SECRET, "url": URL, "transcript": "private-transcript",
            "image": b"private-pixel", "audio": b"private-audio",
        })
        self.graph.remember(URL, SECRET, PROMPT, {"role": SECRET})
        self.store.set_app_note(URL, PROMPT)
        self.store.set_memory(SECRET, URL)
        self.store.save_routine(Routine(PROMPT, URL, SECRET, [RoutineStep("type", text=SECRET)]))
        export = self.journal.export_redacted()
        self.assert_redacted(json.dumps(export | {"memory_graph": self.graph.inspect()}).encode())
        self.assert_database_redacted()
        receipt = export["receipts"][0]
        self.assertEqual((receipt["action_id"], receipt["elapsed_ms"], receipt["cost_usd"]), (action, 12.5, 0.007))
        self.assertEqual((receipt["command_kind"], receipt["reason"], receipt["route"]), ("unknown",) * 3)
        self.assertEqual(self.graph.recall(PROMPT)[0].payload, {"role": "AXTextField"})
        self.assertEqual(PersistentStore(self.directory / "scratch.sqlite").load_routines(), [])

    def test_structured_capabilities_and_comparisons_survive_restart(self):
        self.graph.record_capability(URL, Capability.MOVE_WINDOW, verified=True, window_id=PROMPT)
        self.graph.record_capability(URL, Capability.INSPECT, verified=False)
        before = self.graph.inspect()
        self.graph.close()
        self.graph = MemoryGraph(self.directory / "graph.sqlite")
        self.assertEqual(self.graph.inspect(), before)
        self.assertEqual([node.key for node in self.graph.recall(URL, "capability")], ["move_window", "inspect"])
        self.assertEqual(before[0]["payload"], {"verified": True})
        self.assertIsNotNone(before[0]["window_id"])
        self.assert_database_redacted()

    def test_expiring_memory_does_not_reappear_before_update_after_restart(self):
        with patch("canopy_brain.memory_graph.time") as clock:
            clock.time.return_value = 100
            self.graph.remember("Demo", "preference", SECRET, {})
            self.graph.record_capability("Other", Capability.INSPECT, verified=True, ttl_seconds=50)
            clock.time.return_value = 120
            self.graph.remember("Demo", "preference", SECRET, {}, ttl_seconds=0)
            self.graph.record_capability("Demo", Capability.MOVE_WINDOW, verified=True, ttl_seconds=10)
            self.assertEqual([n.key for n in self.graph.recall("Demo")], ["move_window"])
            self.assertEqual(self.graph.recall("Demo", now=130), [])

            # The wall clock moves backwards across the overwrite. Neither
            # the immediately expired row nor the later observation is current.
            clock.time.return_value = 110
            for session in ("first", "second"):
                self.graph.close()
                self.graph = MemoryGraph(self.directory / "graph.sqlite")
                console = CanopyWebConsole(ConsoleSnapshot(session_id=session, provider_chain="local",
                                                           mode="observe"), memory_graph=self.graph)
                host, port = console.start()
                try:
                    for path in ("/api/memory", "/api/export"):
                        with self.subTest(session=session, path=path):
                            client = HTTPConnection(host, port, timeout=3)
                            try:
                                client.request("GET", path)
                                response = client.getresponse()
                                body = response.read()
                            finally:
                                client.close()
                            self.assertEqual(response.status, 200)
                            self.assert_redacted(body)
                            self.assertEqual([row["key"] for row in json.loads(body)["memory_graph"]], ["inspect"])
                finally:
                    console.stop()
            self.assertEqual(self.graph.recall("Demo"), [])
            self.assertEqual(self.graph.prune_expired(now=120), 1)
            self.assertEqual(self.graph.forget_app("Demo"), 1)
            self.assertEqual(self.graph.recall("Demo", now=125), [])
            self.assertEqual(len(self.graph.recall("Other", now=125)), 1)

    def test_uncertain_partial_and_stopped_survive_restart_until_reconciled(self):
        pending = [self.intent()]
        for status in (JournalStatus.DISPATCHED, JournalStatus.INCOMPLETE, JournalStatus.UNCERTAIN, JournalStatus.STOPPED):
            action_id = self.intent()
            self.journal.mark(action_id, status)
            pending.append(action_id)
        self.reopen()
        self.assertEqual({r.action_id for r in self.journal.unresolved()}, set(pending))
        self.assertFalse(self.journal.mark(pending[-1], JournalStatus.VERIFIED))
        for action_id in pending:
            self.assertTrue(self.journal.reconcile(action_id, JournalStatus.VERIFIED))
        self.reopen()
        self.assertEqual(self.journal.unresolved_count(), 0)

    def test_clear_revokes_pending_grants_and_preserves_warnings(self):
        ticket_generation = self.journal.generation
        verified = self.intent()
        self.journal.mark(verified, JournalStatus.VERIFIED)
        possible = self.intent(effect=PROMPT)
        self.journal.mark(possible, JournalStatus.DISPATCHED)
        self.graph.record_capability("Demo", Capability.INSPECT, verified=True)
        self.store.set_memory("draft", PROMPT)
        self.assertEqual(self.store.clear_history(self.journal, self.graph), 2)
        self.assertFalse(self.journal.mark(possible, JournalStatus.VERIFIED, generation=ticket_generation))
        self.reopen()
        self.assertFalse(self.journal.automatic_continuation)
        self.assertEqual(self.journal.recent(), [])
        self.assertEqual(self.graph.inspect(), [])
        self.assertEqual(self.store.get_all_memory(), {})
        with self.assertRaises(PermissionError):
            self.intent(generation=ticket_generation)
        with self.assertRaises(PermissionError):
            self.intent(generation=self.journal.generation, automatic=True)
        with self.assertRaises(ValueError):
            self.intent(effect=PROMPT)
        self.assertEqual([r["action_id"] for r in self.journal.export_redacted()["unresolved"]], [possible])
        self.assertTrue(self.journal.reconcile(possible, JournalStatus.VERIFIED))
        self.assertFalse(self.journal.export_redacted()["unresolved"])
        self.assertFalse(self.journal.recent())

    def test_restatement_cannot_replay_an_uncertain_workflow_after_restart(self):
        attempts = []
        step = WorkflowStep("first", "Edit", "ax_set", {"app": "Demo", "text": SECRET}, max_retries=5)
        spec = WorkflowSpec("workflow", "Example", "", (), (step,))
        broken = WorkflowRunner(lambda step: (attempts.append(step.step_id) is not None, PROMPT), journal=self.journal)
        self.assertFalse(broken.run(spec, False).succeeded)
        self.reopen()
        second = WorkflowStep("different-step", "Same effect", "ax_set", {"text": SECRET, "app": "Demo"})
        restarted = WorkflowRunner(lambda step: (attempts.append(step.step_id) is None, "ok"), journal=self.journal)
        self.assertFalse(restarted.run(WorkflowSpec("new-run", "Example", "", (), (second,)), False).succeeded)
        self.assertEqual(attempts, ["first"])
        self.assertEqual(self.journal.unresolved()[0].status, JournalStatus.UNCERTAIN)
        self.assert_database_redacted()

    def test_clear_invalidates_workflow_approval_and_disables_auto_approval(self):
        attempts = []
        spec = WorkflowSpec("workflow", "Example", "", (), (
            WorkflowStep("edit", "Edit", "ax_set", requires_confirm=True),
        ))
        executor = lambda step: (attempts.append(step.step_id) is None, "ok")
        runner = WorkflowRunner(executor, journal=self.journal)
        approval = runner.run(spec, False)
        self.journal.clear_history()
        with self.assertRaises(ValueError):
            runner.approve_and_resume(approval, "edit")
        fresh = WorkflowRunner(executor, auto_approve_confirm=True, journal=self.journal)
        new_approval = fresh.run(spec, False)
        self.assertEqual(new_approval.records[-1].status, "awaiting_confirm")
        self.assertEqual(attempts, [])
        self.assertTrue(fresh.approve_and_resume(new_approval, "edit").succeeded)
        self.assertEqual(attempts, ["edit"])

    def test_legacy_plaintext_is_scrubbed_and_pending_journal_entry_migrates(self):
        self.journal.close()
        path = self.directory / "legacy.sqlite"
        with sqlite3.connect(path) as conn:
            conn.execute("""
                CREATE TABLE action_journal (
                    action_id TEXT PRIMARY KEY, session_id TEXT, permit_id TEXT, command_kind TEXT,
                    target_app TEXT, status TEXT, created_at REAL, updated_at REAL
                )
            """)
            conn.execute("INSERT INTO action_journal VALUES (?, ?, ?, ?, ?, 'dispatched', 0, 0)",
                         (SECRET, PROMPT, URL, SECRET, URL))
            conn.execute("CREATE TABLE app_notes (note TEXT)")
            conn.execute("INSERT INTO app_notes VALUES (?)", (PROMPT,))
            conn.execute("CREATE TABLE memory_nodes (payload_json TEXT)")
            conn.execute("INSERT INTO memory_nodes VALUES (?)", (URL,))
        conn.close()
        self.graph.close()
        self.journal = ActionJournal(path)
        self.store = PersistentStore(path)
        self.graph = MemoryGraph(path)
        self.assertEqual(self.journal.unresolved_count(), 1)
        self.assertEqual(self.journal.unresolved()[0].command_kind, "unknown")
        self.assertEqual(self.graph.inspect(), [])
        self.assert_database_redacted()

    def test_inspection_export_is_versioned_complete_and_read_only(self):
        for i in range(24):
            self.intent(action_id=str(i), route="openai")
        self.graph.record_capability(URL, Capability.MOVE_WINDOW, verified=True, window_id=PROMPT)
        stops = []
        console = CanopyWebConsole(
            ConsoleSnapshot(session_id=PROMPT, provider_chain="openai:" + URL, mode=SECRET),
            on_stop=lambda: stops.append(True), journal=self.journal, memory_graph=self.graph,
        )
        host, port = console.start()
        self.addCleanup(console.stop)
        self.assertEqual(host, "127.0.0.1")

        def call(method, path, headers=None):
            client = HTTPConnection(host, port, timeout=3)
            try:
                client.request(method, path, headers=headers or {})
                response = client.getresponse()
                body = response.read()
                self.assert_redacted(body)
                self.assertEqual(response.getheader("Cache-Control"), "no-store")
                return response, json.loads(body) if body and path != "/" else body
            finally:
                client.close()

        response, export = call("GET", "/api/export")
        self.assertIn("attachment", response.getheader("Content-Disposition"))
        self.assertEqual(export, self.journal.export_redacted() | {"memory_graph": self.graph.inspect()})
        self.assertEqual(len(export["receipts"]), 24)
        self.assertEqual(len(call("GET", "/api/receipts")[1]["receipts"]), 20)
        self.assertEqual(len(call("GET", "/api/unresolved")[1]["unresolved"]), 24)
        self.assertEqual(call("GET", "/api/memory")[1], {"memory_graph": self.graph.inspect()})
        self.assertEqual(call("GET", "/api/status")[1]["provider_chain"], "openai")
        self.assertIn(b"Download redacted export", call("GET", "/")[1])
        self.assertEqual(call("GET", "/api/clear")[0].status, 404)
        for path in ("/api/clear", "/api/stop", "/api/export", "/api/undo"):
            self.assertEqual(call("POST", path)[0].status, 405)
        self.assertEqual(call("GET", "/api/export", {"Host": "rebinding.invalid"})[0].status, 403)
        self.assertEqual(call("GET", "/api/export", {"Origin": "https://elsewhere.invalid"})[0].status, 403)
        self.assertEqual(stops, [])
        self.assertEqual(self.journal.generation, 0)


class RecoveryPlaybookTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "journal.sqlite"
        self.journal = ActionJournal(self.path)
        self.addCleanup(lambda: self.journal.close())
        self.target = WindowTarget("Demo", "window-1", "process-instance")
        self.before = WindowState(self.target, (10, 10, 500, 600), "display-1")
        self.after = WindowState(self.target, (0, 0, 600, 700), "display-2")
        self.current = self.after
        self.restores = []
        self.playbooks = RecoveryPlaybooks(self.journal, lambda _: self.current, self.restore)

    def restore(self, expected, desired):
        self.assertEqual(expected, self.current)
        self.restores.append(desired)
        self.current = desired

    def receipt(self, kind="move_window", status=JournalStatus.VERIFIED, reason="verified"):
        action_id = self.journal.record_intent(
            session_id="session", permit_id="permit", command_kind=kind, target_app="Demo",
            window=self.target.identity,
        )
        self.journal.mark(action_id, status, reason=reason)
        return action_id

    def undo(self):
        return self.playbooks.undo(self.target, session_id="session", permit_id="new-permit")

    def test_offers_checked_inverse_only_for_observed_placement(self):
        edit = self.receipt("ax_set")
        self.assertEqual(self.playbooks.recovery_mode("ax_set", self.target), "manual")
        self.assertFalse(self.playbooks.remember_placement(edit, self.before, self.after))
        self.assertFalse(self.playbooks.remember_placement(self.receipt(status=JournalStatus.UNCERTAIN),
                                                           self.before, self.after))
        action = self.receipt(status=JournalStatus.INCOMPLETE, reason="partial_effect")
        self.assertTrue(self.playbooks.remember_placement(action, self.before, self.after))
        self.assertEqual(self.playbooks.recovery_mode("move_window", self.target), "undo")
        self.assertEqual(self.playbooks.recovery_mode("minimize", self.target), "manual")
        self.assertTrue(self.undo())
        self.assertFalse(self.undo())
        self.assertEqual(self.restores, [self.before])
        self.assertIn(("window.restore", JournalStatus.VERIFIED),
                      [(r.command_kind, r.status) for r in self.journal.recent()])

    def test_rechecks_same_instance_and_frame_before_undo(self):
        action = self.receipt()
        self.assertTrue(self.playbooks.remember_placement(action, self.before, self.after))
        self.current = WindowState(WindowTarget("Demo", "window-1", "replacement"),
                                   self.after.frame, self.after.display_id)
        self.assertFalse(self.playbooks.undo_available(self.target))
        self.assertFalse(self.undo())
        self.current = self.after
        self.assertFalse(self.undo())
        self.assertEqual(self.restores, [])

    def test_placement_receipt_cannot_be_reused_for_another_window(self):
        action = self.receipt()
        other = WindowTarget("Demo", "window-2", "process-instance")
        before = WindowState(other, self.before.frame, self.before.display_id)
        after = WindowState(other, self.after.frame, self.after.display_id)
        self.current = after
        self.assertFalse(self.playbooks.remember_placement(action, before, after))

    def test_clear_revokes_a_verified_inverse(self):
        self.assertTrue(self.playbooks.remember_placement(self.receipt(), self.before, self.after))
        self.journal.clear_history()
        self.assertFalse(self.playbooks.undo_available(self.target))
        self.assertFalse(self.undo())
        self.assertEqual(self.restores, [])

    def test_failed_readback_preserves_inverse_attempt_across_restart(self):
        self.playbooks = RecoveryPlaybooks(self.journal, lambda _: self.current, lambda _, desired: self.restores.append(desired))
        self.assertTrue(self.playbooks.remember_placement(self.receipt(), self.before, self.after))
        self.assertFalse(self.undo())
        self.assertFalse(self.undo())
        self.assertEqual(self.restores, [self.before])
        self.journal.close()
        self.journal = ActionJournal(self.path)
        [warning] = self.journal.unresolved()
        self.assertEqual((warning.command_kind, warning.status), ("window.restore", JournalStatus.UNCERTAIN))
