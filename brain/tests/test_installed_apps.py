"""Exact launch requests and native receipts, with no real applications."""
import json
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, button, verified
else:
    from test_general_act import GeneralActFixture, button, verified

from canopy_brain.protocol import Envelope, ExecutionMode

BUNDLE = "org.example.Zed"


def launch(name="Zéd", state="opened", bundle=BUNDLE, front=True):
    return verified("Frontmost application verified") | {
        "open": dict(requested=name, state=state, bundle_id=bundle, came_forward=front)}


class InstalledApps(GeneralActFixture):
    async def request(self, reply, observed=BUNDLE, text="open Zéd"):
        self.s.router.stream_plan = AsyncMock(side_effect=AssertionError("unexpected planner"))
        self.outcomes = [(reply, [], observed)]
        out = await self.s.run_task(text)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(self.commands[0]["kind"], "open")
        self.assertEqual(out["route"], "instant")
        return out

    async def test_launch_requires_a_matching_fresh_observation(self):
        for state in ("opened", "already_open"):
            self.setUp()
            out = await self.request(launch(state=state), text="Zéd kholo")
            self.assertEqual(out["task"]["status"], "completed", out)
            self.assertEqual(self.commands[0]["args"], {"target": "Zéd"})
            self.assertEqual(self.s.last_app, "Zéd")
        for reply, app in [(launch(name="Different"), BUNDLE), (launch(), "org.example.Other"),
                           (launch(front=False), BUNDLE), (launch(front=1), BUNDLE),
                           (launch(bundle=""), BUNDLE), (verified(), BUNDLE)]:
            self.setUp()
            out = await self.request(reply, app)
            self.assertNotEqual(out["task"]["status"], "completed")
            self.assertFalse(self.s.last_app)

    async def test_known_app_cannot_be_redirected(self):
        out = await self.request(launch(name="Notes"), text="open Notes")
        self.assertNotEqual(out["task"]["status"], "completed")

    async def test_no_match_or_ambiguity_ends_a_chain(self):
        for state in ("ambiguous", "not_found"):
            self.setUp()
            reply = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                         open=dict(requested="Zéd", state=state, bundle_id=None, came_forward=None))
            if state == "ambiguous":
                reply["open"]["candidates"] = ["Private Choice", "Other Choice"]
            out = await self.request(reply, self.s.active_app, 'open "Zéd" then open Notes')
            self.assertEqual(out["task"]["status"], "response", out)
            self.assertEqual(out["task"]["commands_verified"], 0)
            self.assertNotIn("Private Choice", json.dumps(out))
            self.assertIsNone(self.s.pending_effect)

    async def test_no_new_observation_is_not_success(self):
        async def no_update(raw):
            event = Envelope.from_json(raw)
            self.commands.append(event.data)
            self.s.active_app = BUNDLE
            self.s.desktop.receive(Envelope("action.result", dict(cmd_id=event.data["cmd_id"], **launch()),
                                            session=self.s.session_id))
        self.s.desktop.send = no_update
        out = await self.request(launch())
        self.assertNotEqual(out["task"]["status"], "completed")

    async def test_bad_candidate_lists_are_not_returned(self):
        for choices in (["Secret"] * 6, ["Secret\ntext"], ["Secret", 2]):
            self.setUp()
            reply = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                         open=dict(requested="Zéd", state="ambiguous", candidates=choices))
            out = await self.request(reply, self.s.active_app)
            self.assertEqual(out["task"]["status"], "unverified")
            self.assertNotIn("Secret", json.dumps(out))

    async def test_planner_cannot_request_dynamic_launch(self):
        task = await self.run_goal(['open "Zéd"'], [], "Prepare my workspace")
        self.assertEqual(task["status"], "blocked")
        self.assertFalse(self.commands)

    async def test_question_is_not_a_local_launch(self):
        from canopy_brain.instant import match_instant_command
        for goal in ("open Notes?", "Notes kholo?", "नोट्स खोलो?", "open Zéd?",
                     "open Notes?!", "Notes kholo?!", "नोट्स खोलो?।"):
            self.assertIsNone(match_instant_command(goal))

    async def test_miss_plans_whole_goal_once_and_restricts_open(self):
        for goal, name in (("open Zéd Studio", "Zéd Studio"),
                           ("Zéd Studio खोलो", "Zéd Studio"),
                           ("Zéd Studio kholo", "Zéd Studio")):
            with self.subTest(goal=goal):
                await self.check_miss(goal, name)

    async def check_miss(self, goal, name):
        missing = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                       open=dict(requested=name, state="not_found"))
        for proposal in ('open "Notes"', 'open "Zé"', 'open "Zéd"'):
            self.setUp()
            second = dict(missing, open=dict(requested="Zéd", state="not_found"))
            task = await self.run_goal([proposal], [(missing, []), (second, [])], goal)
            self.assertEqual([p["goal"] for p in self.prompts], [goal])
            self.assertEqual(self.commands[0]["args"]["target"], name)
            allowed = proposal == 'open "Zéd"'
            self.assertEqual(len(self.commands), 2 if allowed else 1, task)
            self.assertEqual(task["status"], "response" if allowed else "blocked", task)

    async def test_unquoted_qualifiers_go_to_planner_without_lookup(self):
        from canopy_brain.instant import match_instant_command
        words = "baad बाद later if unless when after agar अगर jab जब"
        for goal in ["open Zéd if I say yes", *(f"Zéd {w} kholo" for w in words.split())]:
            with self.subTest(goal=goal):
                self.setUp()
                self.assertIsNone(match_instant_command(goal))
                await self.run_goal(['say "Please clarify"'], [], goal)
                self.assertEqual([p["goal"] for p in self.prompts], [goal])
                self.assertFalse(self.commands)
        for goal in ('open "Never Sleep"', '"Zéd बाद" खोलो', '"Zéd mat" kholo'):
            self.assertEqual(match_instant_command(goal).intent, "open_app")

    async def test_questions_reach_planner_intact(self):
        for goal in ("open Notes?", "नोट्स खोलो?", "Notes kholo?"):
            self.setUp()
            await self.run_goal(['open "Notes"', 'say "Check Notes"'],
                                [(verified("Foreground app verified"), [], "com.apple.Notes")], goal)
            self.assertEqual(self.prompts[0]["goal"], goal)
            self.assertEqual([c["args"]["target"] for c in self.commands], ["Notes"])

    async def test_launch_constraints_in_both_live_modes(self):
        from canopy_brain.instant import open_conflicts_with_request
        allowed = [
            ("Mail", "open Mail and draft a reply to Sam, don't send it"),
            ("Notes", "open Notes and write that I am not coming"),
            ("Notes", "write a note that I'm not coming today"),
            ("Mail", "reply to Sam but do not send it"),
            ("Notes", "open Notes then press Draft, do not delete anything"),
            ("Mail", "Mail kholo aur reply likho, bhejna mat"),
            ("Notes", "Notes खोलो और लिखो कि मैं नहीं आऊँगा"),
            ("Finder", "find the invoice in Downloads and do not move it"),
            ("Safari", "open Safari, do not use Chrome"),
            ("Safari", "don't open Notes, open Safari"),
            ("Safari", "Go to Safari, find flights, never book anything"),
            ("Notes", "Notes kholo aur likho main nahi aaunga"),
            ("Notes", 'open Notes and write "never open Notes"'),
            ("Notes", "don't open it, open Notes"),
            ("Notes", "write about letters, not Notes"),
            ("Notes", "don't forget to open Notes"), ("Notes", "never mind, open Notes"),
            ("Mail", "open Mail, don't open any attachments"), ("Notes", "open Notes. Do not delete anything."),
        ]
        refused = [
            ("Notes", "don't open Notes, open Safari"), ("Notes", "Notes mat kholo"),
            ("Notes", "नोट्स मत खोलो"), ("Notes", "don't open it"), ("Safari", "open Notes, not Safari"),
            ("Notes", "keep Notes closed while you open Safari and Calendar"),
            ("Notes", "नोट्स बंद ही रहने दो और सफारी फिर Calendar खोलो"),
            ("Notes", "Notes band rehne do aur Safari phir Calendar kholo"),
            ("Notes", "Safari kholo lekin Notes nahi kholna"),
            ("Notes", "do not open Notes, open Notes"), ("Notes", "don't open Notes until I say yes"),
            ("Notes", "Safari kholo, Notes nahin"), ("Notes", "Safari खोलो, नोट्स नहीं"),
            ("Notes", "dont start Notes"), ("Notes", "ise mat kholo"), ("Notes", "never launch Notes"),
        ]
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for name, goal in allowed + refused:
                with self.subTest(goal=goal, mode=mode):
                    self.setUp()
                    self.s.mode = mode
                    blocked = (name, goal) in refused
                    self.assertEqual(open_conflicts_with_request(goal, name), blocked)
                    # Other safety gates may still decline e.g. Background or an unknown app.
                    task = await self.run_goal([f'open "{name}"', 'say "Check"'],
                                               [(verified("Foreground app verified"), [])], goal)
                    if blocked:
                        self.assertFalse(self.commands)
                    else:
                        self.assertNotIn("Which app", task["summary"])

    async def test_two_requested_apps_open_in_order_despite_a_third_exclusion(self):
        for goal in ("Keep Notes closed while you open Safari and Calendar",
                     "don't open Notes, open Safari and Calendar"):
            with self.subTest(goal=goal):
                self.setUp()
                self.s.scan_status = "complete"
                await self.run_goal(['open "Safari"', 'open "Calendar"', 'say "Check the apps"'],
                                    [(verified("Foreground app verified"), [], "com.apple.Safari", 2),
                                     (verified("Foreground app verified"), [], "com.apple.iCal", 3)], goal)
                self.assertEqual([c["args"]["target"] for c in self.commands], ["Safari", "Calendar"])

    async def test_standalone_refusal_needs_no_lookup_or_planner(self):
        for goal in ("Zed mat kholo", "Zed मत खोलो", "नोट्स मत खोलो", "“Notes” mat kholo", "Zed nahin kholo",
                     "Zed na kholo", "Zed नहीं खोलो", "never open Notes", "Please don't open Zed",
                     "dont open Zed", "don’t open Zed", 'do not open "Zed Studio"'):
            with self.subTest(goal=goal):
                self.setUp()
                task = await self.run_goal([], [], goal)
                self.assertFalse(self.commands or self.prompts)
                self.assertEqual(task["status"], "blocked")

    async def test_unrelated_summary_and_typing_still_run(self):
        for goal in ("Don't open any links, just summarise this email",
                     "लिंक मत खोलो, इस ईमेल का सारांश बताओ"):
            self.setUp()
            task = await self.run_goal(['say "Email summary"'], [], goal)
            self.assertEqual(self.prompts[0]["goal"], goal)
            self.assertEqual(task["summary"], "Email summary")
        for goal in ('Do not open anything, type "Hello"', 'कुछ मत खोलो, लिखो "Hello"'):
            self.setUp()
            field = button(1, "Draft", "AXTextField", focused=True)
            self.s.update_elements([field])
            await self.run_goal(['type "Hello"', 'say "Check the draft"'],
                                [(verified("AX selection replacement matched"), [field])], goal)
            self.assertEqual(self.prompts[0]["goal"], goal)
            self.assertEqual([c["kind"] for c in self.commands], ["type"])

    async def test_negative_open_is_refused_even_when_planner_proposes_it(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for goal, name in (("open Notes, don't open Zed", "Zed"), ("Notes kholo, Zed mat kholo", "Zed"),
                               ("नोट्स खोलो, Zed मत खोलो", "Zed"), ("don't open it, type Hello", "Notes"),
                               ("do not open anything, type Hello", "Notes"),
                               ("कुछ मत खोलो, लिखो Hello", "Notes"), ("don't open Notes, open Safari", "Notes"),
                               ("do not open Notes, open Notes", "Notes"),
                               ("don't open Notes, open Safari", "com.apple.Notes"),
                               ('do not open "Notes", open Notes', "Notes"),
                               ('the message says "open Notes", do not open it', "Notes")):
                with self.subTest(goal=goal, mode=mode):
                    self.setUp()
                    self.s.mode = mode
                    task = await self.run_goal([f'open "{name}"'], [], goal)
                    self.assertEqual([p["goal"] for p in self.prompts], [goal])
                    self.assertFalse(self.commands)
                    self.assertEqual(task["status"], "blocked")
                    self.assertIn("Which app", task["summary"])

    async def test_separate_positive_clause_remains_available(self):
        for goal in ("open Notes, don't open Zed", "Notes kholo, Zed mat kholo",
                     "नोट्स खोलो, Zed मत खोलो", "don't open Zed, open Notes", "Zed mat kholo, Notes kholo",
                     "Zed मत खोलो, नोट्स खोलो", "open Notes, not Safari",
                     "do not send, open Notes", 'never open "Zed", open "Notes"'):
            with self.subTest(goal=goal):
                self.setUp()
                await self.run_goal(['open "Notes"', 'say "Check Notes"'],
                                    [(verified("Foreground app verified"), [], "com.apple.Notes")], goal)
                self.assertEqual([c["args"]["target"] for c in self.commands], ["Notes"])

    async def test_combining_marks_are_part_of_the_app_name(self):
        for name, proposal in (("नोट्स Plus", "नोट"), ("Cafe\u0301 Plus", "Cafe")):
            self.setUp()
            missing = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                           open=dict(requested=name, state="not_found"))
            second = dict(missing, open=dict(requested=proposal, state="not_found"))
            task = await self.run_goal([f'open "{proposal}"'], [(missing, []), (second, [])], f'open "{name}"')
            self.assertEqual([cmd["args"]["target"] for cmd in self.commands], [name])
            self.assertEqual(task["status"], "blocked")

    async def test_disconnected_miss_has_no_fallback(self):
        from canopy_brain.providers import ModelRouter
        self.s.router = ModelRouter([])
        reply = dict(ok=False, verified=False, dispatch_certainty="not_sent",
                     open=dict(requested="Zéd", state="not_found"))
        out = await self.request(reply, self.s.active_app)
        self.assertEqual(out["task"]["status"], "response")
        self.assertIn("can't find an app called Zéd", out["task"]["summary"])


class PlannedMail(GeneralActFixture):
    async def test_drive_opens_only_mail_for_draft_requests(self):
        for goal in ("open Mail and draft a reply to Sam, don't send it",
                     "reply to Sam but do not send it", "Mail kholo aur reply likho, bhejna mat",
                     "open Mail, don't open any attachments"):
            with self.subTest(goal=goal):
                self.setUp()
                self.s.scan_status = "complete"
                await self.run_goal(['open "Mail"', 'say "Check the draft"'],
                                    [(verified("Foreground app verified"), [], "com.apple.mail", 2)], goal)
                self.assertEqual([(c["kind"], c["args"]) for c in self.commands], [("open", {"target": "Mail"})])
                self.assertEqual(len(self.permits), 1)
                self.assertEqual(self.s.last_app, "Mail")

    async def test_opening_mail_cannot_prove_a_draft(self):
        task = await self.run_goal(['open "Mail"', 'done "Draft ready"', "complete"],
                                   [(launch("Mail", bundle="com.apple.mail"), [], "com.apple.mail", 2)],
                                   "open Mail and draft a reply to Sam, don't send it")
        self.assertEqual([c["kind"] for c in self.commands], ["open"])
        self.assertEqual(task["status"], "unverified")

    async def test_unrelated_mail_activity_cannot_prove_a_reply(self):
        for goal in ("open Mail and draft a reply to Sam, don't send it",
                     "reply to Sam but do not send it", "Mail kholo aur reply likho, bhejna mat",
                     "Mail खोलो और सैम के लिए मसौदा तैयार करो, भेजना मत",
                     "Mail kholo aur Sam ko jawaab likh do, bhejna mat",
                     "Open Mail and email sam@example.test tomorrow"):
            for cmd, control, proof, after in (
                ('type "Other"', button(7, "Signature", "AXTextArea", focused=True),
                 "AX selection replacement matched", []),
                ("ax_press #7", button(7, "Show Sidebar"), "Sidebar shown", [button(8, "Hide Sidebar")]),
                ('type "Sam"', button(7, "Search", "AXTextField", focused=True),
                 "AX selection replacement matched", []),
            ):
                with self.subTest(goal=goal, cmd=cmd):
                    self.setUp()
                    task = await self.run_goal(['open "Mail"', cmd, 'done "Draft ready"', "complete"],
                                               [(launch("Mail", bundle="com.apple.mail"), [control],
                                                 "com.apple.mail", 2), (verified(proof), after, "com.apple.mail", 2)], goal)
                    self.assertEqual(task["commands_verified"], 1 if cmd.startswith("type") else 2, task["summary"])
                    self.assertEqual(task["status"], "unverified")
                    self.assertEqual(len(self.prompts), 2 if cmd.startswith("type") else 3)

    async def test_mail_draft_needs_matching_content_destination_and_context(self):
        goal = 'draft an email to sam@example.com saying "Thanks"'
        for request, recipient, body, label, proof, verdict, expected in (
            (goal, "sam@example.com", "Thanks", "Message Body", "AX field value matched", "complete", "completed"),
            (goal, "sam@example.com", "Thanks", "Message Body", "AX field value matched", "incomplete", "unverified"),
            (goal, "pat@example.com", "Thanks", "Message Body", "AX field value matched", "complete", "unverified"),
            (goal, "sam@example.com", "Other", "Message Body", "AX field value matched", "complete", "unverified"),
            (goal, "sam@example.com", "Thanks", "Notes", "AX field value matched", "complete", "unverified"),
            (goal, "sam@example.com", "Thanks", "Message Body", "Field changed", "complete", "unverified"),
            (goal.replace("an email", "a reply"), "sam@example.com", "Thanks", "Message Body",
             "AX field value matched", "complete", "unverified"),
        ):
            with self.subTest(request=request, recipient=recipient, body=body, label=label, proof=proof, verdict=verdict):
                self.setUp()
                self.s.scan_status = "complete"
                fields = [button(6, "To", "AXTextField"), button(7, label, "AXTextArea")]
                task = await self.run_goal(
                    ['open "Mail"', f'ax_set #6 "{recipient}"', f'ax_set #7 "{body}"', 'done "Draft ready"', verdict],
                    [(result, fields, "com.apple.mail", 2) for result in (
                        launch("Mail", bundle="com.apple.mail"), verified("AX field value matched"), verified(proof))],
                    request)
                self.assertEqual(task["status"], expected, task["summary"])
                edits = 0 if request != goal or recipient != "sam@example.com" or label != "Message Body" else (
                    1 if body != "Thanks" else 2)
                self.assertEqual([c["kind"] for c in self.commands], ["open"] + ["ax_set"] * edits)
                reviewed = expected == "completed" or verdict == "incomplete"
                self.assertEqual(len(self.prompts), 2 + edits + int(reviewed))

    async def test_mail_proof_expires_after_another_change(self):
        self.s.scan_status = "complete"
        fields = [button(6, "To", "AXTextField"), button(7, "Message Body", "AXTextArea"),
                  button(8, "Show Sidebar")]
        task = await self.run_goal(
            ['open "Mail"', 'ax_set #6 "sam@example.com"', 'ax_set #7 "Thanks"',
             "ax_press #8", 'done "Draft ready"', "complete"],
            [(result, fields, "com.apple.mail", 2) for result in (
                launch("Mail", bundle="com.apple.mail"), verified("AX field value matched"),
                verified("AX field value matched"), verified("Sidebar shown"))],
            'draft an email to sam@example.com saying "Thanks"')
        self.assertEqual(task["status"], "unverified")
        self.assertEqual(len(self.commands), 4)
        self.assertEqual(len(self.prompts), 5)

    async def test_reply_cannot_be_proven_by_an_unrelated_body_edit(self):
        editor = button(7, "Message Body", "AXTextArea", focused=True)
        task = await self.run_goal(['open "Mail"', 'type "Other"', 'done "Draft ready"', "complete"],
                                   [(launch("Mail", bundle="com.apple.mail"), [editor], "com.apple.mail", 2),
                                    (verified("AX selection replacement matched"), [editor], "com.apple.mail", 2)],
                                   "reply to Sam but do not send it")
        self.assertEqual(task["status"], "unverified")
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(len(self.prompts), 2)

    async def test_matching_visible_fields_cannot_identify_a_reply_thread(self):
        # Different threads may have identical visible participants and subjects.
        goal = ('Open Mail and draft a reply to Sam in the Atlas thread in composer A '
                'saying "Thanks", do not send it')
        fields = [button(4, "Composer A", "AXStaticText"),
                  button(5, "To", "AXTextField", value_preview="Sam"),
                  button(6, "Subject", "AXTextField", value_preview="Re: Atlas"),
                  button(7, "Message Body", "AXTextArea", focused=True, value_preview="")]
        for proposal in ('type "Thanks"', 'ax_set #7 "Thanks"'):
            self.setUp()
            self.s.scan_status = "complete"
            task = await self.run_goal(['open "Mail"', proposal, 'done "Ready"', "complete"],
                                       [(launch("Mail", bundle="com.apple.mail"), fields, "com.apple.mail", 2)], goal)
            self.assertEqual([c["kind"] for c in self.commands], ["open"])
            self.assertEqual(task["status"], "unverified")
            self.assertEqual(len(self.prompts), 2)
            self.assertNotIn("Re: Atlas", str(self.prompts))

    async def test_no_reply_edit_in_wrong_app_or_editor(self):
        goal = 'Open Mail and draft a reply to Sam saying "Thanks", do not send it'
        for app, label in (("Notes", "Note Body"), ("Mail", "Signature"), ("Mail", "Message Body")):
            self.setUp()
            editor = button(7, label, "AXTextArea", focused=True)
            task = await self.run_goal([f'open "{app}"', 'type "Thanks"', 'done "Ready"', "complete"],
                                       [(launch("Mail", bundle="com.apple.mail"), [editor], "com.apple.mail", 2)], goal)
            self.assertEqual(task["status"], "unverified")
            self.assertEqual([c["kind"] for c in self.commands], ["open"] if app == "Mail" else [])

    async def test_bring_mail_to_foreground(self):
        for state in ("opened", "already_open"):
            self.setUp()
            task = await self.run_goal(['open "Mail"', 'done "Mail is open"', "complete"],
                                       [(launch("Mail", state, "com.apple.mail"), [], "com.apple.mail", 2)],
                                       "Please bring Mail to the foreground")
            self.assertEqual(task["status"], "completed")
            self.assertEqual(task["summary"], "Mail is in front.")
            self.assertEqual(len(self.commands), 1)

    async def test_foreground_request_does_not_authorize_another_action(self):
        task = await self.run_goal(['open "Mail"', "ax_press #1"],
                                   [(launch("Mail", bundle="com.apple.mail"), [button()], "com.apple.mail", 2)],
                                   "Please bring Mail to the foreground")
        self.assertEqual(task["status"], "blocked")
        self.assertEqual([c["kind"] for c in self.commands], ["open"])

    async def test_open_only_mail_still_completes(self):
        self.outcomes = [(launch("Mail", bundle="com.apple.mail"), [], "com.apple.mail", 2)]
        result = await self.s.run_task("open Mail")
        self.assertEqual(result["task"]["status"], "completed")
        self.assertEqual([c["kind"] for c in self.commands], ["open"])

    async def test_mail_launch_does_not_authorize_send(self):
        refusal = dict(ok=False, verified=False, dispatch_certainty="not_sent", retryable=False)
        task = await self.run_goal(['open "Mail"', "ax_press #1"],
                                   [(launch("Mail", bundle="com.apple.mail"), [button(1, "Send")],
                                     "com.apple.mail", 2), (refusal, [])],
                                   "open Mail and send my draft")
        self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press"])
        self.assertEqual(self.commands[1]["args"]["review"], "required")
        self.assertNotEqual(self.permits[0]["signature"], self.permits[1]["signature"])
        self.assertNotEqual(task["status"], "completed")

    async def test_no_followup_after_invalid_mail_observation(self):
        for result, controls, app in (
            (verified("Foreground app verified"), None, "com.apple.mail"),
            (verified("Foreground app verified"), [], "org.example.mail"),
            (launch("Mail", bundle="org.example.mail"), [], "com.apple.mail"),
        ):
            self.setUp()
            task = await self.run_goal(['open "Mail"', 'open "Notes"'], [(result, controls, app)],
                                       "Prepare a draft and check Notes")
            self.assertEqual([c["args"]["target"] for c in self.commands], ["Mail"])
            self.assertFalse(self.s.last_app)
            self.assertNotEqual(task["status"], "completed")

    async def test_planned_mail_does_not_extend_direct_command_authority(self):
        from canopy_brain.commands import parse_command
        result = await self.s.process_command(parse_command('open "Mail"'))
        self.assertFalse(result["ok"])
        self.assertFalse(self.commands)

    async def test_no_mail_open_outside_authority(self):
        for mode, goal in ((ExecutionMode.DRIVE, "don't open Mail, open Notes"),
                           (ExecutionMode.BACKGROUND, "prepare a reply")):
            self.setUp()
            self.s.mode = mode
            await self.run_goal(['open "Mail"'], [], goal)
            self.assertFalse(self.commands)
