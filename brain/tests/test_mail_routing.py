"""Routing boundary recorded against main with the same synthetic desktop."""
from unittest.mock import patch

if __package__:
    from .test_general_act import GeneralActFixture
else:
    from test_general_act import GeneralActFixture


class MailRoutingTests(GeneralActFixture):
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
