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


class LiveMailGrammar(unittest.TestCase):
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
            self.assertIsNone(revise_remaining(mail.APP, CASES[0][0], change))

    def test_change_only_the_count(self):
        for base, suffixes, first in CASES:
            for original in (base, first, base + " " + suffixes[0]):
                for edit in ("keep the last seven", "सबसे नए सात रखो", "latest saat rakho"):
                    with self.subTest(original=original, edit=edit):
                        revised = revise_remaining(mail.APP, original, edit)
                        args = mail.live_request(revised).arguments(False)
                        self.assertEqual(args, dict(operation="prepare", expect="mail_live", target="",
                                                    value="", text="PR", count=7))


class LiveMailDispatch(GeneralActFixture):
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
                     "archive messages matching PR but keep the newest 5 or 6"):
            self.setUp()
            self.s.active_app = mail.APP
            task = await self.run_goal(["mail prepare Work Inbox PR 5"], [], goal)
            self.assertEqual(task["status"], "blocked")
            self.assertIn("Try", task["summary"])
            self.assertFalse(self.prompts or self.commands)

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
