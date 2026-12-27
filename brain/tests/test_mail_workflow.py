"""Signed, offline Mail workflow. Neither a Mail process nor a provider is used."""
if __package__:
    from .test_general_act import GeneralActFixture, button, verified, sent
else:
    from test_general_act import GeneralActFixture, button, verified, sent

from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.goal_check import _evidence_covers_goal, normalize_app
from canopy_brain.protocol import ExecutionMode
from canopy_brain.safety import SafetyDecision, SafetyGate

MAIL = "com.apple.mail"
SCOPE = 'Work Inbox "failed PR"'


def reviewed(proof, read=False):
    return {**verified(proof), "approved": True, "dispatch_certainty": "not_sent" if read else "observed_effect"}


class MailTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.active_app = MAIL

    async def test_launch_by_name_or_bundle(self):
        self.s.active_app = "com.apple.finder"
        for name in ["Mail", MAIL]:
            cmd = parse_command("open " + name)
            self.assertEqual(normalize_app(cmd), MAIL)
            self.assertEqual(cmd.args["target"], "Mail")
        task = await self.run_goal(["open Mail", "done finished"],
                                   [(verified("Foreground app verified"), [button()], MAIL)], "Open Mail.")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(self.commands[0]["args"]["target"], "Mail")

    async def test_signed_workflow(self):
        task = await self.run_goal(
            [f"mail search {SCOPE}", f"mail prepare {SCOPE} 5", f"mail archive {SCOPE} 5", "done finished", "complete"],
            [(reviewed("Mail search matched 8", True), [button(2)]),
             (reviewed("Mail selection verified 3, kept 5"), [button(3)]),
             (reviewed("Mail archive verified 3, kept 5"), [button(4)])],
            'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest 5.')
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(task["commands_verified"], 3)
        self.assertEqual([c["args"]["operation"] for c in self.commands], ["search", "prepare", "archive"])
        for wire in self.commands:
            self.assertEqual(wire["args"]["review"], "required")
            self.assertEqual(wire["permit"]["target_app"], MAIL)
            permit = type("P", (), {"signature": wire["permit"]["signature"]})
            for key, replacement in dict(operation="delete", count=0, text="other", target="Other", value="Spam").items():
                other = dict(wire, args=dict(wire["args"], **{key: replacement}))
                self.assertNotEqual(wire["action_proof"], self.s.permits.action_proof(other, permit))

    async def test_missing_proof_does_not_count(self):
        for result in [sent(), verified("Mail archive verified 3, kept 5"), reviewed("AX row selected"),
                       reviewed("Mail selection verified 3, kept 5"), reviewed("Mail archive verified 3, kept 0"),
                       reviewed("Mail archive verified 3, kept 5", True)]:
            self.setUp()
            self.outcomes = [(result, [button()])]
            outcome = await self.s.process_command(parse_command(f"mail archive {SCOPE} 5"), provider_name="local:fixture")
            self.assertFalse(outcome["ok"], result)
            self.assertEqual(outcome["dispatch_certainty"], "possibly_sent")

    async def test_no_input_fallback(self):
        for line in ["menu Message Archive", "press delete", "ax_press #1", "type delete"]:
            self.setUp()
            task = await self.run_goal([line], [], "Archive failed PR messages in Mail")
            self.assertEqual(task["status"], "blocked")
            self.assertEqual(self.commands, [])

    async def test_search_terms_do_not_authorize_changes(self):
        for goal, line in [
            ('Search for "archive" in Mail', f"mail archive {SCOPE} 0"),
            ("Do not archive messages in Mail", f"mail prepare {SCOPE} 0"),
            ("Archive failed PR messages, keep the five newest", f"mail prepare {SCOPE} 0"),
            ("Archive failed PR messages, keep 5 most recent", f"mail archive {SCOPE} 1"),
            ("Read selected headers in Mail", "press delete"),
            ("Open the Builds Smart Mailbox", 'mail favorite "Smart Mailboxes" Builds Builds'),
        ]:
            self.setUp()
            task = await self.run_goal([line], [], goal)
            self.assertEqual(task["status"], "blocked", task)
            self.assertEqual(self.commands, [])

    async def test_management_needs_distinct_readback(self):
        for goal, line, proof in [
            ("Switch to the Primary category in Mail", "mail category Work Inbox Primary", "Mail category verified"),
            ("Open the Builds Smart Mailbox", "mail smart Work Inbox Builds", "Mail Smart Mailbox verified"),
            ("Add the Builds Smart Mailbox to Favorites", 'mail favorite "Smart Mailboxes" Builds Builds',
             "Mail favorite verified"),
        ]:
            self.setUp()
            task = await self.run_goal([line, "done finished", "complete"], [(reviewed(proof), [button(2)])], goal)
            self.assertEqual(task["status"], "completed", task)
            self.assertFalse(_evidence_covers_goal(goal, [
                dict(action="mail", before=MAIL, after=MAIL, evidence="Mail search matched 1")
            ], MAIL))

    async def test_generic_questions_and_missing_scope_cannot_dispatch_mail(self):
        scope = '"failed PR" in "Inbox" of account "Work"'
        for goal, operation in [
            ("Where are the failed pull request notifications?", "search"),
            ("Where are the failed pull request notifications?", "read"),
            (f"Where is {scope}?", "search"),
            ('In Mail, search for "failed PR" in "Inbox"', "search"),
            ('Read selected headers matching "failed PR" in Mail', "read"),
            ("Archive failed PR messages in Mail", "prepare"),
            ("Archive failed PR messages in Mail", "archive"),
            (f"Read selected headers matching {scope}", "search"),
            (f"Search for {scope}", "read"),
            (f"Search for {scope} then archive other messages", "archive"),
        ]:
            with self.subTest(goal=goal, operation=operation):
                self.setUp()
                count = " 0" if operation in {"prepare", "archive"} else ""
                task = await self.run_goal([f"mail {operation} {SCOPE}{count}"], [], goal)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual(self.commands, [])

    async def test_scoped_search_and_selected_read_still_work(self):
        for operation, request in [("search", "search for"), ("read", "read selected headers matching")]:
            self.setUp()
            goal = f'In Mail, {request} "failed PR" in "Inbox" of account "Work".'
            task = await self.run_goal(
                [f"mail {operation} {SCOPE}", "done finished", "complete"],
                [(reviewed(f"Mail {operation} matched 2", True), [button(2)])], goal)
            self.assertEqual(task["status"], "completed", task)
            self.assertEqual(len(self.commands), 1)

    async def test_canonical_draft_scope_cannot_be_substituted(self):
        scope = '"failed PR" in "Inbox" of account "Work"'
        for other in ['Personal Inbox "failed PR"', 'Work Other "failed PR"', 'Work Inbox PR']:
            for goal, cmd in [
                (f"In Mail, search for {scope}", f"mail search {other}"),
                (f"In Mail, archive messages matching {scope}, keeping the newest 5", f"mail prepare {other} 5"),
                (f"Archive messages matching {scope} while keeping the newest 5", f"mail archive {other} 5"),
            ]:
                self.setUp()
                task = await self.run_goal([cmd], [], goal)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual(self.commands, [])

    async def test_wrong_count_or_scope_after_selection(self):
        goal = 'Archive messages matching "failed PR" in "Inbox" of account "Work", keeping the latest five.'
        task = await self.run_goal([f"mail archive {SCOPE} 0"], [], goal)
        self.assertEqual(task["status"], "blocked")
        self.assertEqual(self.commands, [])
        self.setUp()
        task = await self.run_goal(
            [f"mail prepare {SCOPE} 5", 'mail archive Personal Inbox "failed PR" 5'],
            [(reviewed("Mail selection verified 3, kept 5"), [button(2)])], goal)
        self.assertEqual(task["status"], "blocked")
        self.assertEqual(len(self.commands), 1)

    def test_only_the_requested_effect_can_complete_a_goal(self):
        def covers(goal, evidence):
            return _evidence_covers_goal(goal, [dict(action="mail", before=MAIL, after=MAIL, evidence=evidence)], MAIL)
        self.assertTrue(covers("Search for failed PR messages in Mail", "Mail search matched 8"))
        self.assertFalse(covers("Search for failed PR messages in Mail", "Mail selection verified 3, kept 5"))
        goal = "In Mail, archive failed PR messages, keeping the latest five."
        self.assertFalse(covers(goal, "Mail selection verified 3, kept 5"))
        self.assertFalse(covers(goal, "Mail archive verified 8, kept 0"))
        self.assertTrue(covers(goal, "Mail archive verified 3, kept 5"))

    def test_explicit_scope_and_count(self):
        for line in ["mail delete Work Inbox message", 'mail search "" Inbox all', 'mail smart Work Inbox ""',
                     f"mail archive {SCOPE}", f"mail read {SCOPE} 5", f"mail prepare {SCOPE} 1.5",
                     f"mail archive {SCOPE} -1", f"mail archive {SCOPE} 1001", f"mail archive {SCOPE} 5 extra"]:
            with self.assertRaises(CommandParseError, msg=line):
                parse_command(line)
        cmd = parse_command(f"mail archive {SCOPE} 0")
        for general, consent, confirm, mode, app in [
            (True, True, True, ExecutionMode.BACKGROUND, MAIL), (True, True, False, ExecutionMode.DRIVE, MAIL),
            (False, True, True, ExecutionMode.DRIVE, MAIL), (True, False, True, ExecutionMode.DRIVE, MAIL),
            (True, True, True, ExecutionMode.DRIVE, "com.example.mail")]:
            gate = SafetyGate(general=general, drive_consent=consent, confirmations_enabled=confirm)
            self.assertEqual(gate.evaluate(cmd, mode=mode, active_app=app).decision, SafetyDecision.DENY)
