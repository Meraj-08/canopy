"""Synthetic transcripts and signed actions, without speech, Mail or a provider."""
import json
import time
import unittest
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, verified
else:
    from test_general_act import GeneralActFixture, button, refused, verified

from canopy_brain import mail_workflow as mail
from canopy_brain.redirect import revise_remaining


def approved(proof, read=False):
    return ({**verified("Mail " + proof), "approved": True,
             "dispatch_certainty": "not_sent" if read else "observed_effect"}, [button(2)])


CASES = [
    ("archive messages matching PR", [
        "but keep the newest 5", "leaving the newest five", "keep the last ५"],
     "keep the newest five and archive the rest matching PR"),
    ("PR से मेल खाते संदेश आर्काइव करो", [
        "लेकिन सबसे नए पाँच रखो", "सबसे नए ५ रखते हुए", "आखिरी 5 रखो"],
     "सबसे नए पाँच रखो और PR से मेल खाते बाकी संदेश आर्काइव करो"),
    ("PR se matching messages archive karo", [
        "lekin latest paanch rakho", "latest 5 rakhte hue", "last ५ rakho"],
     "latest paanch rakho aur PR se matching baaki messages archive karo"),
]

NATURAL_ARCHIVES = (
    'Mail में "Work" खाते के "Inbox" में "failed PR" वाले संदेश आर्काइव करो, सबसे नए पाँच रखो।',
    'Mail mein "Work" account ke "Inbox" mein "failed PR" waale messages archive karo, newest five rakho.',
)


class LiveMailGrammar(unittest.TestCase):
    def test_full_hinglish_matching_phrase_binds_scope(self):
        scope = "Work account ke Inbox mein PR se match karne wale messages"
        for verb, operation in (("archive karo", "archive"), ("archive ke liye select karo", "prepare")):
            with self.subTest(operation=operation):
                request = mail.live_request(f"{scope} {verb}, newest five rakho")
                self.assertEqual((request.operation, request.account, request.mailbox, request.query, request.keep),
                                 (operation, "Work", "Inbox", "PR", 5))

    def test_matching_spellings(self):
        for marker in ("waale", "wale", "vaale"):
            for prefix in ("", "Mail mein "):
                scope = f"{prefix}Work account ke Inbox mein failed PR {marker} messages"
                for goal, operation, count in [
                    (scope + " dhundo", "search", 0),
                    (scope + " archive karo, newest five rakho", "archive", 5),
                    (scope + " archive ke liye select karo aur newest seven rakho", "prepare", 7),
                ]:
                    with self.subTest(goal=goal):
                        request = mail.live_request(goal)
                        self.assertEqual((request.operation, request.account, request.mailbox,
                                          request.query, request.keep), (operation, "Work", "Inbox", "failed PR", count))

    def test_explicit_cutoff_or_all(self):
        for base, suffixes, _ in CASES:
            self.assertIsNone(mail.live_request(base))
        for goal in ("archive old messages matching PR", "archive the old ones matching PR"):
            self.assertIsNone(mail.live_request(goal))
            self.assertIsNone(mail.live_request(goal + " keep the last zero"))
            self.assertEqual(mail.live_request(goal + " keep the last five").keep, 5)
        for goal in ("archive all messages matching PR", "PR से मेल खाते सभी संदेश आर्काइव करो",
                     "PR se matching sab messages archive karo", "PR se matching saare messages archive karo"):
            self.assertEqual(mail.live_request(goal).keep, 0)
        for goal in ("search for", "search for in Inbox", "search for for", "search for unread",
                     "archive those matches", "prepare messages matching PR for archive",
                     "archive messages matching PR keep the newest 0",
                     "keep the newest zero and archive the rest matching PR"):
            self.assertIsNone(mail.live_request(goal), goal)

    def test_unsupported_qualifiers_at_every_boundary(self):
        sentences = [
            "archive old messages matching PR keep the last five",
            "archive the old ones matching PR keep the newest five",
            "archive messages matching PR in Inbox of account Work keep the last two",
            "search PR", "search for PR in Inbox of account Work", "Work खाते के Inbox में PR खोजो",
            "Work account ke Inbox mein PR search karo", "prepare messages matching PR for archive keep the last five",
            "PR से मेल खाते संदेश आर्काइव के लिए चुनो आखिरी पाँच रखो",
            "PR se matching messages archive ke liye select karo last paanch rakho",
            "archive those matches keep the last five", "खोज के परिणाम आर्काइव करो आखिरी पाँच रखो",
            "search results archive karo last paanch rakho", "archive all messages matching PR",
            "PR से मेल खाते सभी संदेश आर्काइव करो", "PR se matching sab messages archive karo",
        ]
        for base, suffixes, first in CASES:
            sentences.extend([first, *(base + " " + suffix for suffix in suffixes)])
        for sentence in sentences:
            self.assertIsNotNone(mail.live_request(sentence), sentence)
            words = sentence.split()
            for extra in ("old", "the old ones", "unread", "from last week", "before Monday",
                          "with attachments", "except", "only", "पुराने", "सिर्फ", "छोड़कर",
                          "pichle hafte", "sirf", "ke alawa"):
                for index in range(len(words) + 1):
                    # “archive old messages … keep N” is supported syntax.
                    if extra == "old" and index == 1 and sentence.startswith("archive messages matching"):
                        continue
                    changed = " ".join([*words[:index], extra, *words[index:]])
                    self.assertIsNone(mail.live_request(changed), changed)

    def test_scope_and_names_are_whole_slots(self):
        for goal, account, mailbox in [
            ("Search for Inbox in Inbox of account Work", "Work", "Inbox"),
            ("Work खाते के Inbox में Inbox खोजो", "Work", "Inbox"),
            ("Work account ke Inbox mein Inbox search karo", "Work", "Inbox"),
            ("Search for Inbox in account Work", "Work", ""),
            ("Search for Inbox in Inbox", "", "Inbox"),
            ("Search for Inbox", "", ""),
        ]:
            with self.subTest(goal=goal):
                request = mail.live_request(goal)
                self.assertEqual((request.account, request.mailbox, request.query), (account, mailbox, "Inbox"))

    def test_refuse_ambiguous_or_negative(self):
        for goal in [
            "archive the old ones", "archive the rest", "archive messages matching the rest",
            "archive messages matching PR except Work", "archive messages matching PR not bugs",
            "archive messages matching PR but keep the newest five or six",
            "archive messages matching PR keep the last 1.5", "archive messages matching PR keep the last several",
            "archive messages matching PR keep the last five and keep the latest 2",
            "PR छोड़कर से मेल खाते संदेश आर्काइव करो", "PR से मेल खाते संदेश आर्काइव मत करो",
            "PR से मेल खाते संदेश आर्काइव करो सबसे नए ५ या ६ रखो",
            "PR se matching messages archive mat karo", "PR ke alawa se matching messages archive karo",
            "PR se matching messages archive karo last 5.5 rakho", "PR mat search karo",
            "search for PR in Inbox in Sent", "search for PR in Inbox of account Work or Personal",
            'search for "archive" in Inbox',
        ]:
            with self.subTest(goal=goal):
                self.assertIsNone(mail.live_request(goal))

    def test_ambiguous_correction_does_not_replace_the_goal(self):
        for change in ["keep the last few", "keep the last 5 or 6", "latest 2.5 rakho", "सबसे नए पाँच या छह रखो"]:
            self.assertIsNone(revise_remaining(mail.APP, CASES[0][2], change))

    def test_change_only_the_count(self):
        for base, suffixes, first in CASES:
            for original in (first, *(base + " " + suffix for suffix in suffixes)):
                for edit in ("keep the last seven", "सबसे नए सात रखो", "latest saat rakho"):
                    with self.subTest(original=original, edit=edit):
                        revised = revise_remaining(mail.APP, original, edit)
                        args = mail.live_request(revised).arguments(False)
                        self.assertEqual(args, dict(operation="prepare", expect="mail_live", target="",
                                                    value="", text="PR", count=7))


class LiveMailDispatch(GeneralActFixture):
    async def test_relative_days_are_not_unquoted_mail_filters(self):
        for day, search, archive in [
            ("aaj", "wale messages dhundo", "wale messages archive karo, newest five rakho"),
            ("kal", "wale messages dhundo", "wale messages archive karo, newest five rakho"),
            ("आज", "वाले संदेश खोजो", "वाले संदेश आर्काइव करो, सबसे नए पाँच रखो"),
            ("कल", "वाले संदेश खोजो", "वाले संदेश आर्काइव करो, सबसे नए पाँच रखो"),
        ]:
            for verb in (search, archive):
                with self.subTest(day=day, verb=verb):
                    self.setUp()
                    self.s.active_app = mail.APP
                    task = await self.run_goal([], [], f"{day} {verb}")
                    self.assertEqual(task["status"], "blocked", task)
                    self.assertFalse(self.prompts or self.commands)

    async def test_quoted_relative_days_are_literal_mail_searches(self):
        for day, template in [
            ("aaj", '"Work" account ke "Inbox" mein "{}" wale messages dhundo'),
            ("kal", '"Work" account ke "Inbox" mein "{}" wale messages dhundo'),
            ("आज", '"Work" खाते के "Inbox" में "{}" वाले संदेश खोजो'),
            ("कल", '"Work" खाते के "Inbox" में "{}" वाले संदेश खोजो'),
        ]:
            with self.subTest(day=day):
                self.setUp()
                self.s.active_app = mail.APP
                task = await self.run_goal([f'mail search Work Inbox "{day}"', "done finished", "complete"],
                                           [approved("search matched 1", True)], template.format(day))
                self.assertEqual(task["status"], "completed", task)
                self.assertEqual([cmd["args"]["text"] for cmd in self.commands], [day])

    async def test_natural_scoped_archive_search_and_prepare(self):
        for archive, verb, search, prepare in [
            (NATURAL_ARCHIVES[0], "आर्काइव करो", "खोजो", "आर्काइव के लिए चुनो"),
            (NATURAL_ARCHIVES[1], "archive karo", "search karo", "archive ke liye select karo"),
        ]:
            for goal, operations in [
                (archive, ("prepare", "archive")),
                (archive.split(",")[0].replace(verb, search), ("search",)),
                (archive.replace(verb, prepare), ("prepare",)),
            ]:
                for request in (goal, goal.replace('"', "")):
                    with self.subTest(request=request):
                        self.setUp()
                        self.s.active_app = mail.APP
                        scope = 'Work Inbox "failed PR"'
                        plans = [f"mail {op} {scope}" + ("" if op == "search" else " 5") for op in operations]
                        proofs = dict(search=approved("search matched 8", True),
                                      prepare=approved("selection verified 3, kept 5"),
                                      archive=approved("archive verified 3, kept 5"))
                        task = await self.run_goal(
                            plans + ["done finished", "complete"] if '"' in request else ["complete"],
                            [proofs[op] for op in operations], request)
                        self.assertEqual(task["status"], "completed", task["summary"])
                        self.assertEqual([cmd["args"]["operation"] for cmd in self.commands], list(operations))
                        for op, cmd in zip(operations, self.commands, strict=True):
                            args = cmd["args"]
                            self.assertEqual((args["target"], args["value"], args["text"], args["review"]),
                                             ("Work", "Inbox", "failed PR", "required"))
                            self.assertEqual(args.get("count"), None if op == "search" else 5)

    async def test_natural_quoted_archive_cannot_substitute_scope(self):
        for scope in ('Personal Inbox "failed PR"', 'Work Sent "failed PR"', 'Work Inbox "CI"'):
            with self.subTest(scope=scope):
                self.setUp()
                self.s.active_app = mail.APP
                task = await self.run_goal([f"mail prepare {scope} 5"], [], NATURAL_ARCHIVES[1])
                self.assertEqual(task["status"], "blocked", task)
                self.assertFalse(self.commands)

    async def test_natural_archive_refuses_ambiguous_or_excluded_scope(self):
        archive = NATURAL_ARCHIVES[1]
        base = archive.split(",")[0]
        for goal in [
            base, base + ", newest few rakho", base + ", newest five or seven rakho",
            base + ", newest five rakho, newest five rakho", base + ", newest five rakho, newest seven rakho",
            archive.replace('"failed PR" ', ""), archive.replace('"failed PR"', '"failed PR" aur "CI"'),
            archive.replace('"failed PR"', '"failed PR" chhodkar'),
            archive.replace('"failed PR"', '"failed PR" ke alawa'),
            archive.replace("archive karo", "archive mat karo"),
            NATURAL_ARCHIVES[0].replace("आर्काइव करो", "आर्काइव मत करो"),
        ]:
            for request in (goal, goal.replace('"', "")):
                with self.subTest(request=request):
                    self.setUp()
                    self.s.active_app = mail.APP
                    task = await self.run_goal(['mail prepare Work Inbox "failed PR" 5'], [], request)
                    self.assertEqual(task["status"], "blocked", task)
                    self.assertFalse(self.commands)

    async def test_natural_archive_still_requires_approved_preview(self):
        goal = NATURAL_ARCHIVES[1]
        for request in (goal, goal.replace('"', "")):
            with self.subTest(request=request):
                self.setUp()
                self.s.active_app = mail.APP
                plan = ['mail prepare Work Inbox "failed PR" 5'] if '"' in request else []
                await self.run_goal(plan, [(refused(), None)], request)
                self.assertEqual([cmd["args"]["operation"] for cmd in self.commands], ["prepare"])

    async def test_spoken_goal_keeps_app_names_in_filter_and_out_of_receipts(self):
        self.s.active_app = mail.APP
        self.outcomes = [approved("search matched 8", True)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 1))
        result = await self.s.run_task("search for Notes in Inbox of account Work", speech_start_ns=time.monotonic_ns())
        self.assertEqual(result["task"]["status"], "completed")
        self.assertEqual(self.commands[0]["args"]["text"], "Notes")
        self.assertEqual(self.commands[0]["line"], "mail")
        self.s.router.stream_plan.assert_awaited_once()
        facts = json.loads(self.s.router.stream_plan.await_args.kwargs["prompt"])
        for name in ("Notes", "Inbox", "Work"):
            self.assertNotIn(name, str(facts["receipts"]))
            self.assertNotIn(name, result["task"]["summary"])

    async def test_refused_selection_never_archives(self):
        self.s.active_app = mail.APP
        await self.run_goal([], [(refused(), None)], CASES[0][-1])
        self.assertEqual([cmd["args"]["operation"] for cmd in self.commands], ["prepare"])

    async def test_missing_filter_cannot_be_filled_by_planner(self):
        for goal in ("archive the old ones and keep the newest 5", "archive the rest",
                     "search for", "search for in Inbox", "archive old messages matching PR",
                     "archive messages matching PR", "archive messages matching PR keep the newest zero",
                     "archive messages matching PR but keep the newest 5 or 6"):
            self.setUp()
            self.s.active_app = mail.APP
            task = await self.run_goal(["mail prepare Work Inbox PR 5"], [], goal)
            self.assertEqual(task["status"], "blocked")
            self.assertIn("Try", task["summary"])
            self.assertFalse(self.prompts or self.commands)

    async def test_archive_all_and_explicit_old_cutoff(self):
        for goal, count in [
            ("archive all messages matching PR", 0),
            ("PR से मेल खाते सभी संदेश आर्काइव करो", 0),
            ("PR se matching sab messages archive karo", 0),
            ("archive the old ones matching PR keep the last five", 5),
        ]:
            with self.subTest(goal=goal):
                self.setUp()
                self.s.active_app = mail.APP
                outcomes = [approved(f"{op} verified {8-count}, kept {count}") for op in ("selection", "archive")]
                result = await self.run_goal(["complete"], outcomes, goal)
                self.assertEqual(result["status"], "completed")
                self.assertEqual([cmd["args"]["count"] for cmd in self.commands], [count, count])

    async def test_signed_archive_for_each_wording(self):
        for base, endings, first in CASES:
            for goal in [first, *(base + " " + end for end in endings)]:
                with self.subTest(goal=goal):
                    self.setUp()
                    self.s.active_app = mail.APP
                    result = await self.run_goal(["complete"], [approved("selection verified 3, kept 5"),
                                                              approved("archive verified 3, kept 5")], goal)
                    self.assertEqual(result["status"], "completed", result["summary"])
                    self.assertEqual(len(self.prompts), 1)  # Independent final verifier only.
                    self.assertEqual([cmd["args"]["operation"] for cmd in self.commands], ["prepare", "archive"])
                    for cmd in self.commands:
                        self.assertEqual(cmd["args"], dict(operation=cmd["args"]["operation"], text="PR",
                                                           target="", value="", expect="mail_live",
                                                           count=5, review="required"))

    async def test_search_prepare_and_explicit_search_reference(self):
        for goal, ops in [
            ("search for Inbox in Inbox of account Work", ["search"]),
            ("prepare messages matching Inbox for archive keep the last five", ["prepare"]),
            ("Inbox से मेल खाते संदेश आर्काइव के लिए चुनो आखिरी पाँच रखो", ["prepare"]),
            ("Inbox se matching messages archive ke liye select karo last paanch rakho", ["prepare"]),
            ("archive those matches keep the last five", ["prepare", "archive"]),
            ("खोज के परिणाम आर्काइव करो आखिरी पाँच रखो", ["prepare", "archive"]),
            ("search results archive karo last paanch rakho", ["prepare", "archive"]),
        ]:
            with self.subTest(goal=goal):
                self.setUp()
                self.s.active_app = mail.APP
                outcomes = {"search": approved("search matched 8", True),
                            "prepare": approved("selection verified 3, kept 5"),
                            "archive": approved("archive verified 3, kept 5")}
                task = await self.run_goal(["complete"], [outcomes[op] for op in ops], goal)
                self.assertEqual(task["status"], "completed", task["summary"])
                self.assertEqual([cmd["args"]["operation"] for cmd in self.commands], ops)
                self.assertEqual(self.commands[0]["args"]["text"], "" if len(ops) == 2 else "Inbox")
