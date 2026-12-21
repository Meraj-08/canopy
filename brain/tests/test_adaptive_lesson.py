"""Offline authenticated adaptive lessons. All AX samples are synthetic."""
import unittest
import uuid

from canopy_brain import adaptive, lesson
from canopy_brain.audio.stt import STTResult

if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture


FINDER = "com.apple.finder"
WORKSPACE = "Pip, teach me how to show the sidebar and toolbar in Finder."
SIDEBAR = "Teach me to show the sidebar"


def button(label, ref=1, **changes):
    return dict(ref=ref, label=label, role="AXButton", enabled=True, secure=False,
                focused=False, frame=[10, 10, 90, 22]) | changes


class IntentTests(unittest.TestCase):
    def test_scoped_pairs(self):
        for name, (app, controls) in adaptive.APPS.items():
            for feature in controls:
                for action in ("show", "hide"):
                    text = f"Pip, show me how to {action} the {feature} in {name}."
                    self.assertEqual(lesson.request(text), "teach")
                    goal = adaptive.parse(text, None)
                    self.assertEqual(goal.app, app)
                    self.assertEqual(goal.pairs[0][0], action.title() + " " + feature.title())
                    self.assertNotEqual(*goal.pairs[0])

    def test_unsupported_teaching_never_becomes_a_planner_command(self):
        for text in ("Teach me to delete files", "Show me how to open the inspector in Safari",
                     "Pip, walk me through showing the ruler in Finder",
                     SIDEBAR + " then send mail", SIDEBAR):
            self.assertEqual(lesson.request(text), "teach")
            self.assertIsNone(adaptive.parse(text, None))


class AdaptiveFixture(VoiceSessionFixture):
    options = dict(mode="drive", drive_consent=True, target_app=FINDER,
                   capabilities=["task.started", "voice.observe", "lesson.v1"])
    generation = 0
    scope = str(uuid.uuid4())

    async def outcome(self, status):
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], status, task)
        await self.read("budget.update")
        self.assertEqual(self.session._cmd_counter, 0)
        return task

    async def scan(self, *elements, text=None, status="waiting_user", origin=None, **changes):
        if text:
            self.submit("input.text.append", text=text)
        elif not origin:
            self.submit("lesson.check", lesson_id=self.identifier)
        start = (await self.read("task.started")).data
        self.identifier = start["lesson_id"]
        query = (await self.read("ax.query")).data
        self.assertEqual(start["origin"], origin or ("typed" if text else "check"))
        self.assertEqual(query["origin"], start["origin"])
        self.assertEqual(query["purpose"], "lesson")
        self.assertEqual(start["target_app"], self.options["target_app"])
        self.generation += 1
        data = dict(active_app=start["target_app"], scope_id=self.scope, window_id=4,
                    scan_status="complete", lesson_document_id="bound", capture_generation=self.generation,
                    elements=list(elements), lesson_status_verified=False)
        self.submit("ax.result", request_id=query["request_id"], **(data | changes))
        task = await self.outcome(status)
        self.assertEqual(task["workflow"], start["workflow"])
        self.assertEqual(task["step"], "completed" if status == "completed" else "adaptive")
        return task

class TestAdaptiveLesson(AdaptiveFixture):
    async def test_workspace_skip_relayout_and_reverse(self):
        toolbar, sidebar = button("Show Toolbar"), button("Show Sidebar", 2)
        first = await self.scan(sidebar, toolbar, text=WORKSPACE)
        self.assertEqual(first["workflow"], "show_workspace")
        self.assertEqual(first["ref"], 1)
        moved = button("Show Toolbar", 77, frame=[15, 44, 50, 17])
        self.assertEqual((await self.scan(moved, button("Hide Sidebar", 3)))["ref"], 77)
        self.assertEqual((await self.scan(button("Hide Toolbar"), sidebar))["ref"], 2)
        await self.scan(toolbar, sidebar)
        await self.scan(button("Hide Toolbar"), button("Hide Sidebar", 4), status="completed")

    async def test_missing_ambiguous_stale_and_wrong_surface(self):
        show, hide = button("Show Sidebar"), button("Hide Sidebar", 2)
        await self.scan(hide, text=SIDEBAR, status="blocked")
        await self.scan(show)
        for elements in ([], [hide, show], [hide, dict(hide, ref=4)], [dict(hide, ambiguous=True)],
                         [dict(hide, enabled=False)], [dict(hide, role="AXStaticText")],
                         [dict(hide, secure=True)], [dict(hide, frame=[0, 0, 0, 0])]):
            await self.scan(*elements, status="blocked")
        for changes in (dict(window_id=9), dict(scope_id=str(uuid.uuid4())), dict(lesson_document_id="other"),
                        dict(scan_status="incomplete"), dict(capture_generation=1), dict(active_app="wrong")):
            await self.scan(hide, status="blocked", **changes)

    async def test_pause_resume_manual_only_and_stop(self):
        await self.scan(button("Show Sidebar"), text=SIDEBAR)
        self.submit("input.text.append", text="Pause lesson")
        self.assertNotIn("ref", await self.outcome("paused"))
        self.submit("lesson.check", lesson_id=self.identifier)
        await self.outcome("blocked")
        await self.scan(button("Hide Sidebar"), text="Resume lesson", origin="resume", status="blocked")
        await self.scan(button("Show Sidebar", 8), text="Resume lesson", origin="resume")
        self.submit("lesson.handoff", lesson_id=self.identifier)
        await self.outcome("blocked")
        self.submit("input.text.append", text="Stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")

    async def test_voice_lesson(self):
        await self.listen()
        self.stt.transcribe.return_value = STTResult(WORKSPACE, "en", 0, "fake", confidence=.99)
        self.feed(1)
        await self.scan(button("Show Toolbar"), button("Hide Sidebar", 2), origin="voice")

    async def test_unsupported(self):
        self.submit("input.text.append", text="Pip, teach me to delete everything")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")
        self.assertEqual(self.session._cmd_counter, 0)


class TestPreview(AdaptiveFixture):
    options = dict(AdaptiveFixture.options, target_app="com.apple.Preview")

    async def test_inspector(self):
        await self.scan(button("Show Inspector"), text="Walk me through opening the inspector in Preview")
        await self.scan(button("Hide Inspector", 5), status="completed")


class TestSafari(AdaptiveFixture):
    options = dict(AdaptiveFixture.options, target_app="com.apple.Safari")

    async def test_sidebar(self):
        await self.scan(button("Hide Sidebar"), text="Pip, show me how to hide the sidebar.")
        await self.scan(button("Show Sidebar", 6), status="completed")


class TestTextEdit(AdaptiveFixture):
    options = dict(AdaptiveFixture.options, target_app="com.apple.TextEdit")

    async def test_ruler(self):
        await self.scan(button("Show Ruler"), text="Guide me through showing the ruler")
        await self.scan(button("Hide Ruler", 7), status="completed")
