"""Offline workflow and voice fixtures. All reads and effects are in memory."""
from datetime import datetime
import unittest

from canopy_brain.audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
from canopy_brain.guardrails import VoiceEvidence
from canopy_brain.workflows import WorkflowRunner, WorkflowSpec, WorkflowStep, builtin_workflows


QUOTES = (
    ("Northwind", "Paper", 5, "12.50", "USD", "message-71"),
    ("Contoso", "Paper", 5, "11.75", "USD", "message-83"),
)
DATE_REFERENCE = {
    "title": "Quote review", "start": "2027-01-12T09:00:00-05:00",
    "end": "2027-01-12T09:30:00-05:00", "zone": "America/New_York",
    "recipient": "casey@example.test",
}


class CrossAppFixture:
    def __init__(self, *, events=()):
        self.events = events
        self.results = {}
        self.effects = []
        self.calls = []

    def execute(self, step):
        app, kind = step.params["app"], step.action_kind
        self.calls.append((app, kind))
        source = self.results.get(step.params.get("source"))
        match kind:
            case "mail.read_quotes":
                result = QUOTES
            case "spreadsheet.preview":
                result = (step.params["columns"], *source)
            case "schedule.read_dates":
                result = DATE_REFERENCE.copy()
            case "calendar.check_availability":
                start, end = (datetime.fromisoformat(source[key]) for key in ("start", "end"))
                if any(datetime.fromisoformat(existing_start) < end and start < datetime.fromisoformat(existing_end)
                       for existing_start, existing_end in self.events):
                    return False, "Calendar already has an event in that time slot."
                result = source | {"available": True}
            case "calendar.preview_event":
                result = {key: source[key] for key in ("title", "start", "end", "zone", "recipient")}
            case "calendar.save":
                result = source | {"notify": step.params["notify"]}
                self.effects.append((app, kind, result))
            case "mail.preview_reply":
                result = {key: source[key] for key in ("recipient", "title", "start", "zone")}
            case "spreadsheet.save" | "mail.send":
                result = source
                self.effects.append((app, kind, result))
            case _:
                raise AssertionError(kind)
        self.results[step.step_id] = result
        return True, "Fixture readback verified"


class TestCrossAppWorkflows(unittest.TestCase):
    def test_quote_table_variants_preview_and_require_approval(self):
        for mail in ("Mail", "Gmail"):
            for spreadsheet in ("Excel", "Numbers", "Sheets"):
                with self.subTest(mail=mail, spreadsheet=spreadsheet):
                    fixture = CrossAppFixture()
                    runner = WorkflowRunner(fixture.execute, auto_approve_confirm=True)
                    spec = builtin_workflows()[f"{mail.lower()}-quotes-{spreadsheet.lower()}"]
                    self.assertTrue(runner.run(spec).succeeded)
                    self.assertEqual(fixture.calls, [])
                    ticket = runner.run(spec, dry_run=False)
                    self.assertEqual(ticket.records[-1].status, "awaiting_confirm")
                    self.assertEqual(fixture.calls, [(mail, "mail.read_quotes"), (spreadsheet, "spreadsheet.preview")])
                    self.assertEqual(fixture.effects, [])
                    table = (("Vendor", "Item", "Quantity", "Unit price", "Currency", "Source"), *QUOTES)
                    self.assertEqual(fixture.results["table"], table)
                    self.assertTrue(runner.approve_and_resume(ticket, "save").succeeded)
                    self.assertEqual(fixture.effects, [(spreadsheet, "spreadsheet.save", table)])

    def test_calendar_save_and_invitation_are_separate_decisions(self):
        for source in ("Mail", "Gmail", "Notes"):
            with self.subTest(source=source):
                fixture = CrossAppFixture()
                runner = WorkflowRunner(fixture.execute, auto_approve_confirm=True)
                spec = builtin_workflows()[f"{source.lower()}-calendar-schedule"]
                ticket = runner.run(spec, False)
                self.assertEqual(ticket.records[-1].step_id, "save")
                self.assertEqual(ticket.records[-1].status, "awaiting_confirm")
                self.assertEqual(fixture.results["event"], DATE_REFERENCE)
                self.assertEqual(fixture.effects, [])
                after_save = runner.approve_and_resume(ticket, "save")
                self.assertEqual(fixture.effects, [("Calendar", "calendar.save", DATE_REFERENCE | {"notify": False})])
                if source == "Notes":
                    self.assertTrue(after_save.succeeded)
                    continue
                self.assertEqual(after_save.records[-1].step_id, "send")
                self.assertEqual(after_save.records[-1].status, "awaiting_confirm")
                with self.assertRaises(ValueError):
                    runner.approve_and_resume(ticket, "save")
                runner.cancel(after_save)
                self.assertEqual(len(fixture.effects), 1)
                self.assertNotIn("send", fixture.results)

    def test_mail_send_uses_checked_event_after_second_approval(self):
        fixture = CrossAppFixture()
        runner = WorkflowRunner(fixture.execute, auto_approve_confirm=True)
        saving = runner.run(builtin_workflows()["gmail-calendar-schedule"], False)
        sending = runner.approve_and_resume(saving, "save")
        self.assertTrue(runner.approve_and_resume(sending, "send").succeeded)
        expected = {key: DATE_REFERENCE[key] for key in ("recipient", "title", "start", "zone")}
        self.assertEqual(fixture.effects[-1], ("Gmail", "mail.send", expected))
        with self.assertRaises(ValueError):
            runner.approve_and_resume(sending, "send")

    def test_conflict_stops_before_drafting_or_saving(self):
        fixture = CrossAppFixture(events=(("2027-01-12T14:15:00+00:00", "2027-01-12T14:45:00+00:00"),))
        report = WorkflowRunner(fixture.execute).run(builtin_workflows()["notes-calendar-schedule"], False)
        self.assertFalse(report.succeeded)
        self.assertEqual(report.records[-1].step_id, "availability")
        self.assertNotIn("event", fixture.results)
        self.assertEqual(fixture.effects, [])


# Each row is a final transcript with the expected app, control and independently
# supplied before/after state. Terminal commands remain literal fixture data.
VOICE_FLOWS = (
    ("Figma", "Click Rename Layer", "Rename Layer", "layer_name", "Rectangle 1", "Title"),
    ("Photoshop", "Click Rectangle Tool", "Rectangle Tool", "selected_tool", "Move", "Rectangle"),
    ("Premiere Pro", "Click Blade Tool", "Blade Tool", "selected_tool", "Select", "Blade"),
    ("Premiere Pro", "Click Timeline Zoom Plus", "Timeline Zoom Plus", "timeline_zoom", 100, 125),
    ("Premiere Pro", "Click Export", "Export", "export_file", None, "review.mp4"),
    ("Visual Studio", "Click Build Project", "Build Project", "build_result", "pending", "succeeded"),
    ("Visual Studio", "Click Run Tests", "Run Tests", "test_result", "pending", "3 passed"),
    ("Visual Studio", "Show NuGet dependencies", "NuGet Dependencies", "report", None, ("Example.Core",)),
    ("Terminal", "Show installed dependencies in Terminal", "Dependency report", "report", None, ("pytest",)),
)


class TestOfflineVoiceWorkflows(unittest.TestCase):
    def test_final_voice_routes_and_readback(self):
        context = VoiceContext(evidence=VoiceEvidence(0.99, 0.15, 0.01))
        for app, words, control, key, before, after in VOICE_FLOWS:
            with self.subTest(app=app, request=words):
                transcript = "Canopy, " + words
                self.assertIs(classify_utterance(transcript, context, is_final=False).kind,
                              VoiceIntentKind.WRITTEN_CONFIRMATION)
                intent = classify_utterance(transcript, context)
                self.assertIs(intent.kind, VoiceIntentKind.DESKTOP_COMMAND)
                self.assertEqual(intent.payload, words)

                for observed_app, value, expected in ((app, after, True), (app, before, False),
                                                      ("Other App", after, False)):
                    # The fixture planner provides one bound step. Its receipt
                    # cannot substitute for observing the requested effect.
                    calls = []
                    params = {"app": app, "target": control}
                    step = WorkflowStep("effect", words, "ax.invoke", params,
                                        mandatory_confirm=control == "Export", verify_key=key)
                    proof = {key: value}

                    def execute(effect):
                        if observed_app != effect.params["app"]:
                            return False, "The intended app is no longer active"
                        calls.append((effect.params["app"], effect.params["target"]))
                        result = proof[effect.verify_key]
                        return result != before and result == after, "Readback"

                    runner = WorkflowRunner(execute, auto_approve_confirm=True)
                    report = runner.run(WorkflowSpec("voice-fixture", words, "", ("offline",), (step,)), False)
                    if control == "Export":
                        self.assertEqual(report.records[-1].status, "awaiting_confirm")
                        self.assertEqual(calls, [])
                        report = runner.approve_and_resume(report, "effect")
                    self.assertEqual(report.succeeded, expected)
                    self.assertEqual(calls, [(app, control)] if observed_app == app else [])

    def test_raw_terminal_command_requires_written_confirmation(self):
        context = VoiceContext(evidence=VoiceEvidence(0.99, 0.15, 0.01))
        result = classify_utterance("Canopy, run swift test", context)
        self.assertIs(result.kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
