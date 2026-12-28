"""Routing boundary recorded against main with the same synthetic desktop."""
from unittest.mock import patch

from canopy_brain import mail_workflow as mail
from canopy_brain.goal_check import APP_NAMES
from canopy_brain.redirect import mail_negation_refusal

if __package__:
    from .test_general_act import GeneralActFixture, refused
else:
    from test_general_act import GeneralActFixture, refused


class MailRoutingTests(GeneralActFixture):
    async def test_notes_switch_reaches_dispatch(self):
        self.s.active_app = mail.APP
        await self.run_goal(["open Notes"], [(refused(), None)], "open Notes then search for account details")
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["open"])
        self.assertEqual(self.commands[0]["args"]["target"], "Notes")

    def test_switch_before_search(self):
        for goal in ("open Notes then search for account details", "search for groceries in Notes",
                     "open Notes then search for archive messages", "Notes mein PR search karo"):
            self.assertIsNone(mail.unclear_live_request(goal), goal)
            self.assertIsNone(mail.live_request(goal), goal)
        self.assertIsNotNone(mail.unclear_live_request("open Notes then open Mail then search for"))
        self.assertIsNone(mail.live_count("open Notes then keep the newest five"))
        self.assertIsNone(mail.live_request("open Notes then open Mail then search for PR"))

    async def test_matching_words_stay_in_the_active_or_named_app(self):
        for app, text in [
            ("com.apple.finder", "PDF waale files dhundo"),
            ("com.apple.Notes", "meeting wale notes dhundo"),
            ("com.apple.TextEdit", "draft vaale paragraphs dhundo"),
            ("com.apple.Safari", "recipe waale pages dhundo"),
            ("com.apple.freeform", "नक्शे वाले चित्र खोजो"),
        ]:
            with self.subTest(app=app):
                for active, goal in [
                    (app, text),
                    (mail.APP, f"open {APP_NAMES[app]} then {text}"),
                ]:
                    self.s.active_app = active
                    self.assertEqual(mail.route_goal(goal, active)[1:], (None, None))
                    with patch("canopy_brain.server.run_live_plan") as plan:
                        await self.s.run_task(goal)
                    plan.assert_awaited_once()
                    self.assertEqual(plan.await_args.args[2], goal)

    async def test_non_mail_corpus_reaches_planner_unchanged(self):
        apps = [
            ("com.apple.finder", "files", "फ़ाइलें"),
            ("com.apple.Notes", "notes", "नोट्स"),
            ("com.apple.TextEdit", "paragraphs", "अनुच्छेद"),
            ("com.apple.Safari", "pages", "पेज"),
            ("com.apple.freeform", "drawings", "चित्र"),
        ]
        for app, noun, hindi in apps:
            for goal in (
                f"Find old {noun} with no title", f"Search for {noun} about my account",
                f"No, keep the newest five {noun}", f"Archive old {noun} but not the last one",
                f"पुराने {hindi} खोजो", f"नहीं, आखिरी {hindi} पढ़ो",
                f"नहीं, सबसे नए पाँच {hindi} रखो", f"पुराने {hindi} आर्काइव मत करो",
                f"nahi, old {noun} search karo", f"last {noun} read mat karo",
                f"nahi, latest paanch {noun} rakho", f"purane {noun} archive mat karo",
                f"Read the last two {noun} with no heading",
            ):
                with self.subTest(app=app, goal=goal):
                    self.s.active_app = app
                    with patch("canopy_brain.server.run_live_plan") as plan:
                        await self.s.run_task(goal)
                    plan.assert_awaited_once()
                    self.assertEqual(plan.await_args.args[2], goal)
                    self.assertIsNone(plan.await_args.kwargs.get("request"))
                    for prefix in (f"open {APP_NAMES[app]} then ", f"open Mail then open {APP_NAMES[app]} then "):
                        switched = prefix + goal
                        self.assertIsNone(mail_negation_refusal(switched, active_app=mail.APP), switched)
                        self.assertIsNone(mail.unclear_live_request(switched), switched)
                        self.assertIsNone(mail.live_request(switched), switched)
                    # Baseline in Mail: two unnegated searches need a clearer
                    # filter. The remaining requests hit the negation guard.
                    search = goal in (f"Search for {noun} about my account", f"पुराने {hindi} खोजो")
                    for request in (goal, "open Mail then " + goal):
                        self.assertEqual(bool(mail_negation_refusal(request, active_app=mail.APP)), not search, request)
                        self.assertIsNone(mail.live_request(request), request)
                        if search:
                            self.assertIsNotNone(mail.unclear_live_request(request), request)
