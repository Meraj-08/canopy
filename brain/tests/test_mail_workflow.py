"""Signed, offline Mail workflow. Neither a Mail process nor a provider is used."""
if __package__:
    from .test_routine_scope import LocalPlanFixture
    from .test_general_act import GeneralActFixture, button, verified, sent, refused
else:
    from test_routine_scope import LocalPlanFixture
    from test_general_act import GeneralActFixture, button, verified, sent, refused

from canopy_brain import mail_workflow as mail
from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.goal_check import _clauses, _QUOTED, _evidence_covers_goal, advance_step, normalize_app, task_steps
from canopy_brain.redirect import ArchiveRevision, revise_remaining
from canopy_brain.protocol import ExecutionMode
from canopy_brain.safety import SafetyDecision, SafetyGate

MAIL = "com.apple.mail"
SCOPE = 'Work Inbox "failed PR"'


def reviewed(proof, read=False):
    return {**verified(proof), "approved": True, "dispatch_certainty": "not_sent" if read else "observed_effect"}


class DirectMailLaunch(LocalPlanFixture):
    async def test_open_mail_without_providers(self):
        self.assertFalse(self.s.router.specs)
        self.outcomes = [(verified("Foreground app verified"), [], MAIL)]
        result = await self.s.run_task("Open Mail.")
        self.assertEqual(result["route"], "instant")
        self.assertEqual(result["task"]["status"], "completed", result)
        self.assertEqual([(c["kind"], c["args"]["target"]) for c in self.commands], [("open", "Mail")])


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

    def test_keep_words_and_digits(self):
        for phrase, words in [
            ("keep the newest {}", "zero one two three four five six seven eight nine ten eleven twelve"),
            ("सबसे नए {} रखो", "शून्य एक दो तीन चार पाँच छह सात आठ नौ दस ग्यारह बारह"),
            ("latest {} rakho", "zero ek do teen chaar paanch chhe saat aath nau das gyarah baarah"),
        ]:
            for count, word in enumerate(words.split()):
                self.assertEqual(mail.requested_keep(phrase.format(word)), count)
                self.assertEqual(mail.requested_keep(phrase.format(count)), count)
            if "keep" not in phrase:
                self.assertEqual(mail.requested_keep(phrase.format("१२")), 12)

    async def test_scoped_languages(self):
        cases = [
            ('"failed PR" in "Inbox" of account "Work"', 'search for {}',
             'read selected messages matching {}', 'archive all messages matching {}',
             'keep the newest five', 'keep the newest 2', 'do not', 'except', 'or 6'),
            ('"Work" खाते के "Inbox" में "failed PR"', '{} खोजो',
             '{} से मेल खाते चुने हुए संदेश पढ़ो', '{} से मेल खाते सभी संदेश आर्काइव करो',
             'सबसे नए पाँच रखो', 'सबसे नए २ रखो', 'मत', 'छोड़कर', 'या ६'),
            ('"Work" account ke "Inbox" mein "failed PR"', '{} search karo',
             '{} se matching selected messages padho', '{} se matching sab messages archive karo',
             'latest paanch rakho', 'latest 2 rakho', 'mat', 'ke alawa', 'ya 6'),
        ]
        for scope, search, read, archive, keep, prior, negative, exclusion, extra in cases:
            literal = "archive करो archive karo keep the newest 2"
            request = search.format(scope.replace("failed PR", literal))
            literals = [m[0][1:-1] for m in _QUOTED.finditer(request)]
            args = dict(text=literal, value="Inbox", target="Work")
            self.assertTrue(mail.matches_scope(_clauses(request), literals, dict(args, operation="search")))
            self.assertFalse(mail.matches_scope(_clauses(request), literals, dict(args, operation="archive")))
            self.assertFalse(mail.requires_mail(_clauses(f'"{literal}"')[0]))
            base = archive.format(scope)
            goal = base + ', ' + keep
            self.assertTrue(mail.requires_mail(_clauses(base)[0]))
            self.assertEqual(mail.requested_keep(_clauses(goal)[0]), 5)
            self.assertEqual(mail.scope_refusal(_clauses(base)[0]).count('"PR"'), 1)
            for op, request, count, proof in [
                ('search', search.format(scope), '', 'search matched 3'),
                ('read', read.format(scope), '', 'read matched 1'),
                ('archive', base, ' 0', 'archive verified 8, kept 0'),
                ('archive', goal, ' 5', 'archive verified 3, kept 5'),
            ]:
                with self.subTest(request=request):
                    self.setUp()
                    plan = [f"mail {op} {SCOPE}{count}", "done finished", "complete"]
                    outcomes = [(reviewed("Mail " + proof, op != "archive"), [button(3)])]
                    if op == "archive":
                        plan.insert(0, f"mail prepare {SCOPE}{count}")
                        selection = proof.replace("archive", "selection")
                        outcomes.insert(0, (reviewed("Mail " + selection), [button(2)]))
                    task = await self.run_goal(plan, outcomes, request)
                    self.assertEqual(task["status"], "completed", task)
            for bad in [negative + ' ' + base, base.replace('"failed PR"', '"failed PR" ' + exclusion),
                        goal + ' ' + extra, base + ', ' + prior + ', ' + keep, goal.replace('"Work"', ''),
                        search.format(scope.replace('failed PR', 'archive करो archive karo')),
                        base.replace('"failed PR"', '"failed PR" नहीं'), goal]:
                with self.subTest(refused=bad):
                    self.setUp()
                    if bad != goal:
                        literals = [m[0][1:-1] for m in _QUOTED.finditer(bad)]
                        args = dict(text="failed PR", value="Inbox", target="Work", operation="prepare")
                        self.assertFalse(mail.matches_scope(_clauses(bad), literals, args))
                    task = await self.run_goal([f"mail prepare {SCOPE} 0"], [], bad)
                    self.assertEqual(task["status"], "blocked", task)
                    self.assertEqual(self.commands, [])
                    if bad == goal or bad == negative + ' ' + base:
                        example = mail.scope_refusal(_clauses(base)[0], wrong_count=bad == goal)
                        self.assertIn(example, task["summary"])
            with self.subTest(correction=keep):
                remaining = task_steps(base + ', ' + prior)[0]['request']
                revised = revise_remaining(MAIL, remaining, keep)
                self.assertEqual(ArchiveRevision.from_remaining(revised), ArchiveRevision("Work", "Inbox", "failed PR", 5))
                self.assertIsNone(revise_remaining(MAIL, remaining, keep + ' ' + extra))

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

    async def move_mail_window(self):
        self.outcomes = [(verified("AX position and size matched"), [button()])]
        moved = await self.s.process_command(parse_command("move_window Mail left"))
        self.assertEqual(moved["status"], "verified", moved)
        self.assertEqual(self.s.undo_stack[-1].cmd_id, moved["cmd_id"])
        return moved["cmd_id"]

    async def test_verified_mail_reads_preserve_window_undo(self):
        for op, request in [("search", "search for"), ("read", "read selected headers matching")]:
            with self.subTest(operation=op):
                self.setUp()
                origin = await self.move_mail_window()
                task = await self.run_goal(
                    [f"mail {op} {SCOPE}", "done finished", "complete"],
                    [(reviewed(f"Mail {op} matched 2", True), [button()])],
                    f'In Mail, {request} "failed PR" in "Inbox" of account "Work".')
                self.assertEqual(task["status"], "completed", task)
                self.outcomes = [(verified("AX original window position and size restored"), [button()])]
                undo = await self.s.process_command(parse_command("undo"))
                self.assertEqual(undo["status"], "verified", undo)
                self.assertEqual(self.commands[-1]["args"], dict(app="Mail", position="undo", value=origin))
                self.assertEqual(self.commands[-1]["permit"]["target_app"], MAIL)
                self.assertFalse(self.s.undo_stack)

    async def test_mail_changes_and_uncertain_reads_clear_window_undo(self):
        for command, result, expected in [
            (f"mail prepare {SCOPE} 5", reviewed("Mail selection verified 3, kept 5"), "verified"),
            (f"mail archive {SCOPE} 5", reviewed("Mail archive verified 3, kept 5"), "verified"),
            ("mail smart Work Inbox Builds", reviewed("Mail Smart Mailbox verified"), "verified"),
            (f"mail search {SCOPE}", reviewed("Mail search matched 2"), "unverified"),
            (f"mail read {SCOPE}", reviewed("Mail search matched 2", True), "unverified"),
        ]:
            with self.subTest(command=command):
                self.setUp()
                await self.move_mail_window()
                self.outcomes = [(result, [button()])]
                outcome = await self.s.process_command(parse_command(command), provider_name="local:fixture")
                self.assertEqual(outcome["status"], expected, outcome)
                self.assertFalse(self.s.undo_stack)
                if expected == "unverified":
                    self.assertEqual(outcome["dispatch_certainty"], "possibly_sent")
                    self.assertIsNotNone(self.s.pending_effect)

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

    def test_qualified_organization_names(self):
        for name in ("Archive", "Search", "Old", "Keep"):
            for verb in ("open", "show", "select", "switch to", "add"):
                for kind in ("category", "smart", "favorite"):
                    if (verb == "add") != (kind == "favorite"):
                        continue
                    noun = {"category": "category", "smart": "Smart Mailbox",
                            "favorite": "Smart Mailbox to Favorites"}[kind]
                    for frame in ("In Mail, {}", "in Apple Mail {}", "{} in Mail", "open Mail then {}",
                                  "मेल में, {}", "Mail mein {}", "मेल खोलो फिर {}", "Mail kholo phir {}"):
                        goal = frame.format(f"{verb} the {name} {noun}")
                        args = dict(operation=kind, text=name, target="Smart Mailboxes", value=name)
                        with self.subTest(goal=goal):
                            self.assertIsNone(mail.unclear_live_request(goal))
                            self.assertTrue(mail.matches_organization(_clauses(goal), [], args))
                            self.assertFalse(mail.matches_organization(_clauses(goal), [], dict(args, text="Other")))

    async def test_organization_names_are_data(self):
        for name in ("Archive", "Search", "Old", "Keep"):
            for template, line, proof in [
                ("Switch to the {} category in Mail", "mail category Work Inbox {}", "Mail category verified"),
                ("In Mail, open the {} Smart Mailbox", "mail smart Work Inbox {}", "Mail Smart Mailbox verified"),
                ("Open the {} Smart Mailbox", "mail smart Work Inbox {}", "Mail Smart Mailbox verified"),
                ("Open {} Smart Mailbox", "mail smart Work Inbox {}", "Mail Smart Mailbox verified"),
                ('Open the "{}" Smart Mailbox', "mail smart Work Inbox {}", "Mail Smart Mailbox verified"),
                ('Show the "{}" Smart Mailbox', "mail smart Work Inbox {}", "Mail Smart Mailbox verified"),
                ("Add the {} Smart Mailbox to Favorites", 'mail favorite "Smart Mailboxes" {0} {0}', "Mail favorite verified"),
            ]:
                with self.subTest(name=name, template=template):
                    self.setUp()
                    task = await self.run_goal([line.format(name), "done finished", "complete"],
                                               [(reviewed(proof), [button(2)])], template.format(name))
                    self.assertEqual(task["status"], "completed", task)
                    self.assertEqual(len(self.commands), 1)

    async def test_unqualified_archive_cannot_get_a_planner_count(self):
        for goal in ('archive messages matching "failed PR" in "Inbox" of account "Work"',
                     'archive messages matching "failed PR" in "Inbox" of account "Work" keep the newest zero',
                     'archive messages matching "all" in "Inbox" of account "Work"',
                     '"Work" खाते के "Inbox" में "failed PR" से मेल खाते संदेश आर्काइव करो',
                     '"Work" account ke "Inbox" mein "failed PR" se matching messages archive karo'):
            for count in (0, 5):
                self.setUp()
                scope = SCOPE.replace("failed PR", "all") if '"all"' in goal else SCOPE
                task = await self.run_goal([f"mail prepare {scope} {count}"], [(refused(), None)], goal)
                self.assertEqual(task["status"], "blocked")
                self.assertFalse(self.commands)

    async def test_management_needs_distinct_readback(self):
        for goal, line, proof in [
            ("Switch to the Primary category in Mail", "mail category Work Inbox Primary", "Mail category verified"),
            ("Open the Builds Smart Mailbox", "mail smart Work Inbox Builds", "Mail Smart Mailbox verified"),
            ("Open Builds Smart Mailbox", "mail smart Work Inbox Builds", "Mail Smart Mailbox verified"),
            ('Open the "CI Builds" Smart Mailbox', 'mail smart Work Inbox "CI Builds"', "Mail Smart Mailbox verified"),
            ('Show the "CI Builds" Smart Mailbox', 'mail smart Work Inbox "CI Builds"', "Mail Smart Mailbox verified"),
            ("Add the Builds Smart Mailbox to Favorites", 'mail favorite "Smart Mailboxes" Builds Builds',
             "Mail favorite verified"),
        ]:
            self.setUp()
            task = await self.run_goal([line, "done finished", "complete"], [(reviewed(proof), [button(2)])], goal)
            self.assertEqual(task["status"], "completed", task)
            self.assertFalse(_evidence_covers_goal(goal, [
                dict(action="mail", before=MAIL, after=MAIL, evidence="Mail search matched 1")
            ], MAIL))

    async def test_smart_mailbox_named_after_app_requires_mail_proof(self):
        goal = "Open the Notes Smart Mailbox"
        task = await self.run_goal(
            ["mail smart Work Inbox Notes", "done finished", "complete"],
            [(reviewed("Mail Smart Mailbox verified"), [button(2)])], goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["mail"])

    def test_app_activation_cannot_prove_mailbox_change_or_favorite(self):
        opened = dict(action="open", before=MAIL, after="com.apple.Notes", evidence="Foreground app verified")
        self.assertTrue(_evidence_covers_goal("Open Notes", [opened], opened["after"]))
        for goal, proof in [("Open the Notes Smart Mailbox", "Mail Smart Mailbox verified"),
                            ("Add the Notes Smart Mailbox to Favorites", "Mail favorite verified")]:
            row = dict(action="mail", before=MAIL, after=MAIL, evidence=proof)
            self.assertFalse(_evidence_covers_goal(goal, [opened], opened["after"]))
            self.assertFalse(_evidence_covers_goal(goal, [dict(row, evidence="Mail search matched 1")], MAIL))
            self.assertTrue(_evidence_covers_goal(goal, [row], MAIL))

    async def test_only_one_named_organization_target_can_be_signed(self):
        for goal, line in [
            ("Switch to the Primary category in Mail", "mail category Work Inbox Promotions"),
            ("Select the Primary or Promotions category", "mail category Work Inbox Primary"),
            ("Switch to a category in Mail", "mail category Work Inbox Primary"),
            ("Open the Builds Smart Mailbox", "mail smart Work Inbox Releases"),
            ("Open the Builds Smart Mailbox then open the CI Smart Mailbox", "mail smart Work Inbox Builds"),
            ("Add the Builds Smart Mailbox to Favorites", 'mail favorite "Smart Mailboxes" CI CI'),
            ("Add the Builds Smart Mailbox to Favorites", 'mail favorite "Smart Mailboxes" CI Builds'),
        ]:
            self.setUp()
            task = await self.run_goal([line], [], goal)
            self.assertEqual(task["status"], "blocked", task)
            self.assertEqual(self.commands, [])

    async def test_excluded_messages_cannot_be_previewed_selected_or_archived(self):
        scope = '"failed PR" in "Inbox" of account "Work"'
        for request in [f"Archive messages not matching {scope}", f"Archive all messages except {scope}",
                        f"Archive messages matching {scope} except unread messages",
                        f"Archive messages matching {scope}, except unread messages",
                        f"Archive messages matching {scope}, do not archive flagged messages",
                        f"Archive messages matching {scope}. Leave flagged messages alone.",
                        f"Archive messages matching {scope} and skip unread messages",
                        f"Only unflagged messages; archive messages matching {scope}",
                        f"Archive messages matching {scope}, keep the newest 5, skip flagged messages"]:
            for operation in ["search", "prepare", "archive"]:
                self.setUp()
                count = "" if operation == "search" else (" 5" if "newest 5" in request else " 0")
                task = await self.run_goal([f"mail {operation} {SCOPE}{count}"], [], request)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual(self.commands, [])

    async def test_archive_all_binds_zero_unless_preservation_is_explicit(self):
        goal = 'In Mail, archive all messages matching "failed PR" in "Inbox" of account "Work"'
        for request, keep, wrong in [(goal, 0, 5), (goal + ", except the newest five", 5, 0)]:
            for operation in ["prepare", "archive"]:
                self.setUp()
                task = await self.run_goal([f"mail {operation} {SCOPE} {wrong}"], [], request)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual(self.commands, [])
            self.setUp()
            task = await self.run_goal(
                [f"mail prepare {SCOPE} {keep}", f"mail archive {SCOPE} {keep}", "done finished", "complete"],
                [(reviewed(f"Mail selection verified {8 - keep}, kept {keep}"), [button(2)]),
                 (reviewed(f"Mail archive verified {8 - keep}, kept {keep}"), [button(3)])], request)
            self.assertEqual(task["status"], "completed", task)

    def test_archive_all_requires_zero_kept_in_progress_and_final_evidence(self):
        goal = 'Archive all emails matching "failed PR" in "Inbox" of account "Work"'
        for request, keep in [(goal, 0), (goal + " while keeping the newest 5", 5)]:
            for actual in [0, 5]:
                row = dict(action="mail", before=MAIL, after=MAIL,
                           evidence=f"Mail archive verified {8 - actual}, kept {actual}")
                self.assertEqual(advance_step(task_steps(request), row, 0), keep == actual)
                self.assertEqual(_evidence_covers_goal(request, [row], MAIL), keep == actual)

    async def test_generic_questions_and_missing_scope_cannot_dispatch_mail(self):
        scope = '"failed PR" in "Inbox" of account "Work"'
        for goal, operation in [
            ("Can you see those failed PR emails?", "search"),
            ("Can you see those failed PR emails?", "read"),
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

    async def test_search_and_read_cannot_drop_separate_restrictions(self):
        scope = '"failed PR" in "Inbox" of account "Work"'
        for goal, operation in [
            (f"In Mail, search for {scope}, only in selected messages", "search"),
            (f"Only selected rows; search for {scope}", "search"),
            (f"Find {scope} and skip unread messages", "search"),
            (f"Read selected headers matching {scope}. Exclude flagged messages.", "read"),
            (f"Read selected headers matching {scope}, only the newest 2 then open Notes", "read"),
        ]:
            with self.subTest(goal=goal):
                self.setUp()
                task = await self.run_goal([f"mail {operation} {SCOPE}"], [], goal)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual(self.commands, [])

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

    async def test_account_article_binds_every_literal(self):
        goal = 'Archive messages matching "failed PR" in "Inbox" of the account "Work", keeping the newest 5'
        for other in ['Personal Inbox "failed PR"', 'Work Other "failed PR"', 'Work Inbox PR']:
            self.setUp()
            task = await self.run_goal([f"mail prepare {other} 5"], [], goal)
            self.assertEqual(task["status"], "blocked")
            self.assertEqual(self.commands, [])
        self.setUp()
        task = await self.run_goal(
            [f"mail prepare {SCOPE} 5", f"mail archive {SCOPE} 5", "done finished", "complete"],
            [(reviewed("Mail selection verified 3, kept 5"), [button(2)]),
             (reviewed("Mail archive verified 3, kept 5"), [button(3)])], goal)
        self.assertEqual(task["status"], "completed", task)

    async def test_partial_preservation_counts_are_not_authorized_or_verified(self):
        scope = 'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work"'
        for phrase, partial in [("1,000 newest", 0), ("newest 1,000", 1), ("1.000 latest", 0),
                                ("latest 1.5", 1), ("-2 most recent", 2), ("newest 1 or 2", 1)]:
            goal = f"{scope}, keeping the {phrase}"
            row = dict(action="mail", before=MAIL, after=MAIL, evidence=f"Mail archive verified 8, kept {partial}")
            self.assertFalse(_evidence_covers_goal(goal, [row], MAIL), goal)
            for op in ("prepare", "archive"):
                self.setUp()
                task = await self.run_goal([f"mail {op} {SCOPE} {partial}"], [], goal)
                self.assertEqual(task["status"], "blocked", task)
                self.assertEqual(self.commands, [])

    async def test_read_then_open_notes_advances_both_steps(self):
        goal = 'In Mail, read selected headers matching "failed PR" in "Inbox" of account "Work" then open Notes'
        task = await self.run_goal(
            [f"mail read {SCOPE}", "open Notes", "done finished", "complete"],
            [(reviewed("Mail read matched 2", True), [button(2)]),
             (verified("Foreground app verified"), [], "com.apple.Notes")], goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([s["state"] for s in next(iter(self.s.tasks.values())).steps], ["verified", "verified"])

    def test_verified_progress_requires_mail_operation_and_keep_count(self):
        for goal, evidence in [
            ("Read selected headers in Mail then open Notes", "Mail read matched 1"),
            ("In Mail, archive matching messages, keeping the newest five then open Notes",
             "Mail archive verified 3, kept 5"),
            ("Open the Builds Smart Mailbox", "Mail Smart Mailbox verified"),
        ]:
            steps = task_steps(goal)
            row = dict(action="mail", before=MAIL, after=MAIL, evidence=evidence)
            for wrong in ("Mail selection verified 3, kept 5", "Mail archive verified 8, kept 0", "Mail search matched 1"):
                self.assertFalse(advance_step(steps, dict(row, evidence=wrong), 0), goal)
            self.assertFalse(advance_step(steps, dict(row, after="com.apple.Notes"), 0))
            self.assertTrue(advance_step(steps, row, 0), goal)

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
