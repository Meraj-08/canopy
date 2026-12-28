"""Offline corrections through BrainSession, including the native Mail wire contract."""
import asyncio
import unittest
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, ReviewFixture, button, refused, verified
else:
    from test_general_act import GeneralActFixture, ReviewFixture, button, refused, verified

from canopy_brain.commands import CommandKind, parse_command
from canopy_brain.protocol import make_owner_proof
from canopy_brain.goal_check import task_steps
from canopy_brain.redirect import ArchiveRevision, MAIL, mail_negation_refusal, revise_remaining
from canopy_brain.server import TaskRecord
from canopy_brain.task_progress import target_context


GOAL = 'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work"'
CHANGE = "Instead, keep the latest five"


class RedirectTests(GeneralActFixture):
    def saved(self, goal=GOAL, app=MAIL):
        self.s.active_app = app
        self.s.scope_id = "fresh"
        self.s.scan_status = "complete"
        self.s.update_elements([], window_id=41)
        task = TaskRecord("fixture", goal, mode="drive", steps=task_steps(goal),
                          checkpoint_target=(app, 41), checkpoint_context=target_context({}))
        task, route, usage, _, *rest = self.s.checkpoint(task)
        return task, route, usage, "previous", *rest

    async def test_count_replaces_prior_limit_and_rejects_unscoped_write(self):
        saved = self.saved(GOAL + ", keeping the newest 2")
        self.outcomes = [(verified("Inspected"), [], MAIL, 41)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['press cmd+a'], 1))
        outcome = await self.s.resume_task(saved, CHANGE)
        self.assertEqual(outcome["task"]["status"], "blocked")
        self.assertIn("revised Mail scope", outcome["task"]["summary"])
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect"])
        self.assertEqual(saved[0].text, GOAL.split(", ")[1] + " while keeping the newest 5")
        self.assertTrue(saved[0].redirected)

    async def assert_scoped_correction(self, correction):
        saved = self.saved()
        self.outcomes = [(verified("Inspected"), [], MAIL, 41), (refused(), None)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["press cmd+a"], 1))
        result = await self.s.resume_task(saved, correction)
        self.assertEqual(saved[0].text, GOAL.split(", ")[1] + " while keeping the newest 5")
        self.assertIn("revised Mail scope", result["task"]["summary"])
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect"])

    async def test_localized_corrections_preserve_scope_and_reject_negation(self):
        for base, cue, negative, keep in [
            ('"Work" खाते के "Inbox" में "failed PR" से मेल खाते संदेश आर्काइव करो',
             "दरअसल", "नहीं", "सबसे नए पाँच रखो"),
            ('"Work" account ke "Inbox" mein "failed PR" se matching messages archive karo',
             "darasal", "nahi", "latest paanch rakho"),
        ]:
            for prefix in (cue, negative):
                with self.subTest(prefix=prefix):
                    self.setUp()
                    saved = self.saved(base)
                    self.outcomes = [(verified("Inspected"), [], MAIL, 41)]
                    self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["press cmd+a"], 1))
                    await self.s.resume_task(saved, f"{prefix}, {keep}")
                    if prefix == negative:
                        self.assertFalse(self.commands)
                        self.assertEqual(saved[0].text, base)
                    else:
                        self.assertEqual(saved[0].text, GOAL.split(", ")[1] + " while keeping the newest 5")
                        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect"])

    def verified_open(self, app):
        self.outcomes = [(verified("Inspected"), [], app, 41),
                         (verified("Foreground app verified"), [], MAIL, 42),
                         (refused(), None)]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["open Mail"], 1),
            ("local:fixture", ['mail prepare Work Inbox "failed PR" 5'], 1)])

    def test_negation_by_destination_and_grammar(self):
        # Expected refusal by state: Mail, explicit non-Mail, unknown.
        destinations = [(MAIL, ""), ("com.apple.finder", "open Notes then "), ("com.apple.finder", "")]
        for cue, verb, query, complete, archive, count in [
            ("no", "search", "search for {}", 'search for "PR" in "Inbox" of account "Work"',
             "archive old messages", "keep the newest five"),
            ("नहीं", "खोजो", "{} खोजो", '"Work" खाते के "Inbox" में "PR" खोजो',
             "पुराने संदेश आर्काइव करो", "सबसे नए पाँच रखो"),
            ("nahi", "search karo", "{} search karo", '"Work" account ke "Inbox" mein "PR" search karo',
             "old emails archive karo", "latest paanch rakho"),
        ]:
            cases = [(verb, False, (True, False, False)),
                     (complete, False, (True, True, True)),
                     ("Open the Archive Smart Mailbox", False, (True, True, True)),
                     (archive, False, (True, False, True)),
                     (count, False, (True, False, False)),
                     (count, True, (True, False, True))]
            for term in ("account details", "inbox", "messages", "category", "favourites", "archive messages",
                         "keep the newest five messages", "खाता", "संदेश", "इनबॉक्स", "श्रेणी", "पसंदीदा"):
                cases.append((query.format(term), True, (True, False, False)))
            for part, parked, expected in cases:
                for (app, prefix), refused in zip(destinations, expected):
                    goal = f"{cue}, {prefix}{part}"
                    with self.subTest(goal=goal, app=app, parked=parked):
                        reason = mail_negation_refusal(goal, active_app=app, parked_archive=parked)
                        self.assertEqual(bool(reason), refused)

    def test_named_app_carries_until_another_destination(self):
        for goal in ("nahi, open Notes then search for account details",
                     "no, find files in Finder then archive old messages",
                     "no, open Notes then search for in Mail folders then read the list",
                     "नहीं, नोट्स में खाता खोजो फिर संदेश पढ़ो",
                     "nahi, Notes mein PR search karo phir messages padho",
                     "no, open Notes then search for archive messages"):
            self.assertIsNone(mail_negation_refusal(goal, active_app=MAIL), goal)
        for goal in ("no, switch to Notes then open Mail then search for inbox",
                     "no, find files in Mail then read the list"):
            self.assertIsNotNone(mail_negation_refusal(goal, active_app="com.apple.finder"), goal)

    def test_generic_negative_verbs_do_not_imply_mail(self):
        for goal in ("no, read the document in Preview", "archive files with no extension",
                     "no, add Finder to favorites", "open the latest file with no extension",
                     'no, open Notes then search for "Mail"'):
            with self.subTest(goal=goal):
                self.assertIsNone(mail_negation_refusal(goal, active_app="com.apple.finder"))

    def test_mail_negation_is_local_unless_it_leads_the_goal(self):
        for goal in ("Find files with no extension in Finder then open Mail then search for PR",
                     "open Mail then search for PR then find files with no extension in Finder",
                     "no, switch to Notes then read the last note", "no, archive old files in Finder"):
            self.assertIsNone(mail_negation_refusal(goal, active_app=MAIL), goal)
        for goal in ("Find messages with no attachments", "नहीं, PR खोजो", "nahi, PR search karo",
                     "no, open Finder then open Mail then read PR"):
            self.assertIsNotNone(mail_negation_refusal(goal, active_app=MAIL), goal)
        for goal in ("no, archive messages",
                     "no, open the Archive Smart Mailbox", "no, show the Primary category"):
            self.assertIsNotNone(mail_negation_refusal(goal, active_app="com.apple.finder"), goal)

    async def test_generic_negative_search_routes_outside_mail(self):
        self.s.active_app = "com.apple.finder"
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["press tab"], 1))
        self.outcomes = [(refused(), None)]
        await self.s.run_task("Find files with no extension in Finder")
        self.s.router.stream_plan.assert_awaited()

        for app in (MAIL, "com.apple.TextEdit"):
            with self.subTest(app=app):
                self.setUp()
                saved = self.saved(GOAL, app)
                self.outcomes = [(verified("Inspected"), [], app, 41), (refused(), None)]
                self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["open Notes"], 1))
                await self.s.resume_task(saved, "nahi, open Notes then search for account details")
                self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect", "open"])
                self.assertEqual(self.commands[-1]["args"]["target"], "Notes")

    async def test_negative_mail_search_uses_scope_or_destination(self):
        for app, change in [
            (MAIL, "search for groceries"),
            (MAIL, "search for groceries in Notes"),
            ("com.apple.finder", "Work खाते के Updates में PR खोजो"),
            ("com.apple.finder", "open Notes then search for PR in Inbox of account Work"),
            ("com.apple.finder", "open Notes then open Mail then search for groceries"),
            ("com.apple.finder", 'find "PR" in "Inbox" of account "Work"'),
            ("com.apple.Notes", 'read selected headers matching "PR" in "Inbox" of account "Work"'),
            ("com.apple.Notes", "search for groceries in Mail"),
        ]:
            with self.subTest(app=app, change=change):
                self.setUp()
                saved = self.saved("Press Tab", app)
                self.verified_open(app)
                await self.s.resume_task(saved, "nahi, " + change)
                self.assertFalse(self.commands)
                self.s.router.stream_plan.assert_not_awaited()

    async def test_negative_replacements_stop_before_inspection_or_app_switch(self):
        for cue, operation, count in [
            ("no", GOAL, "keep the newest five"),
            ("नहीं", '"Work" खाते के "Inbox" में "failed PR" से मेल खाते संदेश आर्काइव करो', "सबसे नए पाँच रखो"),
            ("nahi", '"Work" account ke "Inbox" mein "failed PR" se matching messages archive karo', "latest paanch rakho"),
        ]:
            for app in (MAIL, "com.apple.TextEdit", "com.apple.Notes", "com.apple.finder"):
                for change in (operation, "open Mail then " + operation, "press Tab then " + operation,
                               "open Notes then open Mail then " + operation, count, "open Mail then " + count):
                    with self.subTest(cue=cue, app=app, change=change):
                        self.setUp()
                        saved = self.saved(GOAL, app)
                        self.verified_open(app)
                        outcome = await self.s.resume_task(saved, f"{cue}, {change}")
                        self.assertEqual(outcome["task"]["status"], "blocked")
                        self.assertFalse(self.commands)
                        self.s.router.stream_plan.assert_not_awaited()
                        self.assertEqual(saved[0].text, GOAL)

    async def test_negative_unquoted_mail_and_last_count_edits_never_open_mail(self):
        app = "com.apple.TextEdit"
        for cue, operation, count in [
            ("no", "archive messages matching PR", "keep the last five"),
            ("नहीं", "PR से मेल खाते संदेश आर्काइव करो", "आखिरी पाँच रखो"),
            ("nahi", "PR se matching messages archive karo", "last paanch rakho"),
        ]:
            for change in (operation, count):
                with self.subTest(cue=cue, change=change):
                    self.setUp()
                    saved = self.saved("press Tab", app)
                    self.verified_open(app)
                    outcome = await self.s.resume_task(saved, f"{cue}, open Mail then {change}")
                    self.assertEqual(outcome["task"]["status"], "blocked")
                    self.assertFalse(self.commands)
                    self.s.router.stream_plan.assert_not_awaited()

    async def test_negative_cue_survives_saved_goal_and_fresh_submission(self):
        app = "com.apple.TextEdit"
        for goal in ("nahi, open Mail then " + GOAL, "open Mail then no, keep the latest five",
                     'नहीं, open Mail then "Work" खाते के "Inbox" में "PR" खोजो',
                     "no, open Mail then open Builds smart mailbox"):
            for resume in (True, False):
                with self.subTest(goal=goal, resume=resume):
                    self.setUp()
                    saved = self.saved(goal, app)
                    self.verified_open(app)
                    outcome = await (self.s.resume_task(saved, "Resume") if resume else self.s.run_task(goal))
                    self.assertEqual(outcome["task"]["status"], "blocked")
                    self.assertFalse(self.commands)
                    self.s.router.stream_plan.assert_not_awaited()

    async def test_unrelated_negative_replacements_keep_review(self):
        for app, goal in [(MAIL, "Press Tab"), (MAIL, GOAL), ("com.apple.TextEdit", GOAL),
                          ("com.apple.Notes", GOAL), ("com.apple.finder", GOAL)]:
            for prefix, replacement in [("नहीं", "नोट्स में लिखो"), ("nahi", "open Notes"),
                                        ("nahin", 'type "archive" in Notes'), ("no", "open Mail"), ("nahi", "open Mail")]:
                with self.subTest(app=app, goal=goal, replacement=replacement):
                    self.setUp()
                    saved = self.saved(goal, app)
                    self.outcomes = [(verified("Inspected"), [], app, 41), (refused(), None)]
                    command = replacement if replacement.startswith("open ") else "press tab"
                    self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", [command], 1))
                    await self.s.resume_task(saved, f"{prefix}, {replacement}")
                    self.assertEqual(saved[0].text, replacement)
                    self.assertTrue(saved[0].redirected)
                    self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect", command.split()[0]])
                    if command == "press tab":
                        self.assertEqual(self.commands[-1]["args"]["review"], "required")

    async def test_negative_cue_never_grants_a_mail_operation_or_count_edit(self):
        for change in (GOAL, "keep the latest five",
                       '"Work" खाते के "Inbox" में "failed PR" से मेल खाते संदेश आर्काइव करो'):
            with self.subTest(change=change):
                self.setUp()
                saved = self.saved()
                self.s.router.stream_plan = AsyncMock()
                await self.s.resume_task(saved, "नहीं, " + change)
                self.s.router.stream_plan.assert_not_awaited()
                self.assertFalse(self.commands)

    async def test_live_count_change_requires_new_selection_with_same_scope(self):
        saved = self.saved("archive messages matching PR in Inbox of account Work keep the last two")
        self.outcomes = [(verified("Inspected"), [], MAIL, 41),
                         (verified("Mail selection verified 3, kept 5") | {"approved": True}, [], MAIL, 41),
                         (verified("Mail archive verified 3, kept 5") | {"approved": True}, [], MAIL, 41)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 1))
        result = await self.s.resume_task(saved, "Instead, keep the last five")
        self.assertEqual(result["task"]["status"], "completed", result["task"]["summary"])
        self.assertEqual([c["args"].get("operation") for c in self.commands], [None, "prepare", "archive"])
        for cmd in self.commands[1:]:
            self.assertEqual(cmd["args"], dict(operation=cmd["args"]["operation"], count=5, text="PR",
                                               target="Work", value="Inbox", expect="mail_live", review="required"))

    async def test_nahi_newest_count_corrects_only_a_parked_scoped_archive(self):
        goal = 'Mail mein "Work" account ke "Inbox" mein "failed PR" waale messages archive karo, newest five rakho.'
        for original in (goal, goal.replace('"', "")):
            with self.subTest(original=original):
                self.setUp()
                saved = self.saved(original)
                self.outcomes = [(verified("Inspected"), [], MAIL, 41),
                                 (verified("Mail selection verified 1, kept 7") | {"approved": True}, [], MAIL, 41),
                                 (verified("Mail archive verified 1, kept 7") | {"approved": True}, [], MAIL, 41)]
                plans = (
                    ['mail prepare Work Inbox "failed PR" 7', 'mail archive Work Inbox "failed PR" 7',
                     "done finished", "complete"] if '"' in original else ["complete"]
                )
                self.s.router.stream_plan = AsyncMock(side_effect=[("local:fixture", [plan], 1) for plan in plans])
                result = await self.s.resume_task(saved, "nahi, newest seven rakho")
                self.assertEqual(result["task"]["status"], "completed", result["task"]["summary"])
                self.assertEqual([c["args"].get("operation") for c in self.commands], [None, "prepare", "archive"])
                for cmd in self.commands[1:]:
                    args = cmd["args"]
                    self.assertEqual((args["target"], args["value"], args["text"], args["count"], args["review"]),
                                     ("Work", "Inbox", "failed PR", 7, "required"))
        for original, correction in [
            ("Press Tab", "nahi, newest seven rakho"),
            (goal, "nahi newest seven rakho"),
            (goal, "nahi, newest seven or eight rakho"),
            (goal, "nahi, newest seven rakho, newest eight rakho"),
            (goal, "nahi, newest seven mat rakho"),
        ]:
            with self.subTest(original=original, correction=correction):
                self.setUp()
                result = await self.s.resume_task(self.saved(original), correction)
                self.assertEqual(result["task"]["status"], "blocked")
                self.assertFalse(self.commands)

    async def test_nested_cue_cannot_drop_scope(self):
        await self.assert_scoped_correction("Instead, actually keep the latest five")

    async def test_polite_correction_binds_scope_before_planning(self):
        await self.assert_scoped_correction("Instead, please keep the latest five")

    async def test_already_matched_placement_exposes_archive_without_sending_shortcut(self):
        app = "com.apple.TextEdit"
        goal = "move TextEdit left then " + GOAL.split(", ")[1] + " while keeping the newest 5"
        saved = self.saved(goal, app)
        placed = verified("AX placement already matched") | {"dispatch_certainty": "not_sent"}
        self.outcomes = [(verified("Inspected"), [], app, 41), (placed, [], app, 41), (refused(), None)]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['move_window "TextEdit" left'], 1), ("local:fixture", ["press cmd+a"], 1)])
        result = await self.s.resume_task(saved, "Resume")
        self.assertEqual([step["done"] for step in result["task"]["steps"]], [True, False])
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect", "move_window"])
        self.assertEqual(result["task"]["status"], "blocked")
        self.assertIn("revised Mail scope", result["task"]["summary"])

    async def test_verified_focus_exposes_archive_and_blocks_generic_input(self):
        # Mail also forbids generic focus inside its own window. Exercise the
        # resume guard independently, before switching into the target app.
        app = "com.apple.TextEdit"
        goal = 'focus "Search" then ' + GOAL.split(", ")[1] + " while keeping the newest 5"
        saved = self.saved(goal, app)
        search = button(1, "Search", "AXTextField")
        focused = button(1, "Search", "AXTextField", focused=True)
        self.outcomes = [(verified("Inspected"), [search], app, 41),
                         (verified("AX focus matched"), [focused], app, 41),
                         (refused(), None)]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["focus #1"], 1), ("local:fixture", ["press cmd+a"], 1)])
        result = await self.s.resume_task(saved, "Resume")
        self.assertIn("revised Mail scope", result["task"]["summary"])
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect", "focus"])

    @unittest.skipUnless(hasattr(CommandKind, "MAIL"), "requires the P0.8 native Mail command")
    async def test_verified_open_allows_matching_prepare_for_review(self):
        app = "com.apple.TextEdit"
        saved = self.saved("Open Mail then " + GOAL + " while keeping the newest 5", app)
        self.verified_open(app)
        await self.s.resume_task(saved, "Resume")
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect", "open", "mail"])
        self.assertEqual(self.commands[-1]["args"]["review"], "required")
        self.assertEqual(self.permits[-1]["window_id"], 42)

    async def test_plain_resume_keeps_prior_exclusion_and_cannot_claim_success(self):
        saved = self.saved(GOAL + " while keeping the newest 5")
        saved[0].redirected = True
        self.outcomes = [(verified("Inspected"), [], MAIL, 41)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["done finished"], 1))
        outcome = await self.s.resume_task(saved, "Resume")
        self.assertIn("revised Mail scope", outcome["task"]["summary"])
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect"])

    async def test_ambiguous_exclusion_cannot_turn_into_a_new_goal(self):
        self.s.router.stream_plan = AsyncMock()
        for goal, change in [
            ('type "archive messages"', CHANGE),
            ("Organize my inbox", CHANGE),
            (GOAL + " then archive another folder", CHANGE),
            (GOAL, "Instead, keep the latest five or six"),
            (GOAL, "Instead, please keep the latest five then press Tab"),
            ("Organize my inbox", "Instead, please keep the latest five"),
            (GOAL, "Instead, actually keep the latest five or six"),
            ("Organize my inbox", "Instead, actually, keep the latest five"),
            (GOAL, "Actually, keep the newest 0"),
            (GOAL, "Instead, keep the latest 1001"),
        ]:
            with self.subTest(goal=goal, change=change):
                saved = self.saved(goal)
                result = await self.s.resume_task(saved, change)
                self.assertEqual(result["task"]["status"], "blocked")
                self.assertEqual(saved[0].text, goal)
        self.s.router.stream_plan.assert_not_awaited()
        self.assertFalse(self.commands)

    async def test_window_changed_during_fresh_inspection_blocks_redirect(self):
        saved = self.saved()
        self.outcomes = [(verified("Inspected"), [], MAIL, 53)]
        self.s.router.stream_plan = AsyncMock()
        self.assertEqual((await self.s.resume_task(saved, CHANGE))["task"]["status"], "blocked")
        self.s.router.stream_plan.assert_not_awaited()

    async def test_redirect_forces_fresh_review_even_for_a_reversible_control(self):
        saved = self.saved()
        self.outcomes = [(verified("Inspected"), [], MAIL, 41),
                         (dict(ok=False, verified=False, dispatch_certainty="not_sent", message="Denied"), None)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["press tab"], 1))
        await self.s.resume_task(saved, "Instead, press Tab")
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["inspect", "press"])
        self.assertEqual(self.commands[-1]["args"]["review"], "required")

    @unittest.skipUnless(hasattr(CommandKind, "MAIL"), "requires the P0.8 native Mail command")
    async def test_archive_cannot_follow_an_unrelated_redirect_or_changed_selection(self):
        from canopy_brain.protocol import AXElement

        for correction, expected in (("Instead, press Tab", "blocked"), (CHANGE, "stale")):
            with self.subTest(correction=correction):
                self.setUp()
                saved = self.saved()
                row = AXElement(1, "AXRow", "Other", (0, 0, 30, 10), selected=True)
                self.outcomes = [(verified("Inspected"), [], MAIL, 41)]
                plans = []
                if correction == CHANGE:
                    plans.append(("local:fixture", ["wait 50"], 1))
                    self.outcomes.append((verified("Inspected"), [row], MAIL, 41))
                plans.append(("local:fixture", ['mail prepare Work Inbox "failed PR" 5'], 1))
                self.s.router.stream_plan = AsyncMock(side_effect=plans)
                reply = await self.s.resume_task(saved, correction)
                self.assertEqual(reply["task"]["status"], expected)
                self.assertTrue(all(cmd["kind"] == "inspect" for cmd in self.commands))


class ArchiveScopeTests(unittest.TestCase):
    def test_task_prefixes_are_only_removed_for_exclusion_matching(self):
        remaining = GOAL.split(", ")[1]
        for cue in ("first", "Next please", "then", "finally", "and", "फिर", "और", "phir", "aur",
                    "actually, please", "please, actually", "please   instead, first"):
            with self.subTest(cue=cue):
                revised = revise_remaining(MAIL, remaining, f"{cue} keep the latest five")
                self.assertEqual(revised, remaining + " while keeping the newest 5")
        literal = 'please type "keep the latest five"'
        self.assertEqual(revise_remaining(MAIL, remaining, literal), literal)

    def test_repeated_corrections_preserve_quoted_scope(self):
        goal = GOAL.replace("failed PR", "Monday and Friday")
        for count in ("three", "5", "twelve"):
            remaining = " then ".join(s["request"] for s in task_steps(goal))
            goal = revise_remaining(MAIL, remaining, f"Keep the most recent {count} messages.")
        self.assertEqual(ArchiveRevision.from_remaining(goal), ArchiveRevision("Work", "Inbox", "Monday and Friday", 12))


@unittest.skipUnless(hasattr(CommandKind, "MAIL"), "requires the P0.8 native Mail command")
class MailInterruption(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, revoked_tasks=[],
                   capabilities=["task.started", "capture.invalidation", "act.general.v1", "task.progress"])

    def test_corrected_plan_rejects_other_scopes_and_stale_approval(self):
        plan = ArchiveRevision("Work", "Inbox", "failed PR", 5)
        for line in ('mail prepare Other Inbox "failed PR" 5', 'mail prepare Work Archive "failed PR" 5',
                     'mail prepare Work Inbox "PR" 5', 'mail prepare Work Inbox "failed PR" 0',
                     'mail archive Work Inbox "failed PR" 5'):
            self.assertFalse(plan.permits(parse_command(line), MAIL), line)
        self.assertTrue(plan.permits(parse_command('mail search Work Inbox "failed PR"'), MAIL))

    async def redirect_selection(self, *, duplicate):
        scope = '"Work" "Inbox" "failed PR"'
        target = dict(active_app=MAIL, elements=[], window_id=41, scan_status="complete",
                      scope_id="11111111-1111-1111-1111-111111111111")

        def settle(action, evidence):
            self.post("ax.elements", **target, cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], approved=True, **verified(evidence))

        self.post("ax.elements", **dict(target, active_app="com.apple.TextEdit"))
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["open Mail"], 1),
            ("local:fixture", [f"mail prepare {scope} 0"], 1),
            ("local:fixture", [f"mail archive {scope} 0"], 1),
        ])
        self.post("input.text.append", text="Open Mail then " + GOAL.replace("archive messages", "archive all messages"))
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        opened = (await self.read("action.execute")).data
        self.assertEqual(opened["kind"], "open")
        settle(opened, "Foreground app verified")
        self.assertTrue((await self.read("task.progress")).data["steps"][0]["done"])
        first = (await self.read("action.execute")).data
        self.assertEqual(first["args"]["operation"], "prepare")
        settle(first, "Mail selection verified 8, kept 0")
        pending = (await self.read("action.execute")).data
        self.assertEqual(pending["args"]["operation"], "archive")
        self.post("task.pause")
        await self.read("task.pausing")
        self.post("task.unsent", cmd_id=pending["cmd_id"])
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": token, "uncertain": False})
        await self.close()

        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce="fresh", owner_proof=make_owner_proof(self.owner_token, "fresh"),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **target)
        plans = [f"mail prepare {scope} 5", f"mail archive {scope} 5"]
        plans.extend([plans[-1]] if duplicate else ["done finished", "complete"])
        self.session.router.stream_plan = AsyncMock(side_effect=[("local:fixture", [line], 1) for line in plans])
        self.post("task.resume", text="resume", resume_id=token, correction=CHANGE)
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        settle(inspect, "Inspected")
        progress = (await self.read("task.progress")).data
        self.assertNotEqual(progress["id"], token)
        self.assertEqual([s["done"] for s in progress["steps"]], [True, False])
        for operation, proof in (("prepare", "selection"), ("archive", "archive")):
            action = (await self.read("action.execute")).data
            self.assertEqual(action["args"], dict(operation=operation, target="Work", value="Inbox",
                                                  text="failed PR", count=5, review="required"))
            self.assertNotEqual(action["permit"]["session_id"], pending["permit"]["session_id"])
            settle(action, f"Mail {proof} verified 3, kept 5")
        archived = (await self.read("task.progress")).data
        self.assertEqual(archived["id"], progress["id"])
        self.assertEqual([(s["state"], s["done"]) for s in archived["steps"]],
                         [("verified", True), ("verified", True)])
        self.assertNotIn(token, self.server.paused)

    async def test_interrupted_selection_requires_new_preparation_and_one_archive(self):
        await self.redirect_selection(duplicate=False)
        await self.status("completed")
        self.assertFalse(next(iter(self.session.tasks.values())).resumable)

    async def test_verified_archive_cannot_repeat(self):
        await self.redirect_selection(duplicate=True)
        await self.status("blocked")  # No second archive, even with an identical proposal.
        self.assertFalse(next(iter(self.session.tasks.values())).resumable)
