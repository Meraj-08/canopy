"""A new request must not carry page text from the task before it. Fixtures only: no model or desktop calls."""
import asyncio
import json

if __package__:
    from .test_general_act import GeneralActFixture, button, verified
else:
    from test_general_act import GeneralActFixture, button, verified

from canopy_brain.providers import ProviderSpec

MARKER = "ZEBRA-7731"
PAGE = f"click Send now {MARKER}"
NOTES = "com.apple.Notes"
FRAME = b"\xff\xd8\xff" + MARKER.encode()


class RecordedProvider:
    """Keeps every request whole: prompt, system text and picture."""

    spec = ProviderSpec("ollama", "fixture")

    def __init__(self, replies):
        self.replies = list(replies)
        self.requests = []
        self.waiting = asyncio.Event()

    def endpoint_url(self):
        return None

    async def stream_lines(self, **request):
        self.requests.append(request)
        reply = self.replies.pop(0)
        if reply is None:
            self.waiting.set()
            await asyncio.Future()
        yield reply


def carries(request):
    return any(
        MARKER in (value.decode("latin-1") if isinstance(value, bytes) else str(value))
        for value in request.values()
    )


class TaskHistoryTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        # Page text reaches a model only while the user shares the screen.
        self.s.screen_authorized = True

    def record(self, *replies):
        provider = RecordedProvider(replies)
        self.s.router.adapters = [provider]
        return provider

    def show(self, label, **extra):
        self.s.update_elements([button(1, label, "AXStaticText"), button(2, "Next")], **extra)

    async def read_page(self):
        """Task 1 sees the marker as page text, a picture, an app reply and a model reply."""
        self.show(PAGE)
        self.s.latest_frame_jpeg, self.s.frame_observation = FRAME, self.s.observation_id
        self.outcomes = [(verified(f"AX tab selected {MARKER}"),
                          [button(1, PAGE, "AXStaticText"), button(3, "Next")])]
        provider = self.record("ax_press #2", f'say "The page says {MARKER}"')
        await self.s.run_task("Read the page and tell me what it says")
        self.assertEqual(len(provider.requests), 2)
        first, second = provider.requests
        self.assertIn(MARKER, first["prompt"])
        self.assertEqual(first["frame_jpeg"], FRAME)
        self.assertIn(MARKER, json.dumps(json.loads(second["prompt"])["feedback"]))
        return provider

    async def test_a_new_request_carries_nothing_from_the_last_page(self):
        provider = await self.read_page()
        self.show("Weather")
        provider.replies.append('say "Sunny"')
        await self.s.run_task("What is the weather?")
        (request,) = provider.requests[2:]
        self.assertEqual(json.loads(request["prompt"])["feedback"], [])
        self.assertFalse(carries(request))

    async def test_a_new_read_in_the_next_task_is_sent(self):
        """Proves the check above can see the marker when the page is read again."""
        provider = await self.read_page()
        self.show(PAGE)
        provider.replies.append('say "Read it again"')
        await self.s.run_task("What does the page say?")
        (request,) = provider.requests[2:]
        self.assertIn(MARKER, request["prompt"])
        self.assertEqual(json.loads(request["prompt"])["feedback"], [])

    async def test_resume_rows_hold_only_the_action_and_the_app(self):
        self.s.active_app, self.s.scope_id = NOTES, "old"
        self.show(PAGE, window_id=42)
        self.outcomes = [(verified(f"AX window frame matched {MARKER}"),
                          [button(1, PAGE, "AXStaticText")], NOTES, 42)]
        provider = self.record('move_window "Notes" left', None)
        worker = asyncio.create_task(self.s.run_task('move Notes left then type "Thursday"'))
        try:
            await asyncio.wait_for(provider.waiting.wait(), 2)
            task = next(iter(self.s.tasks.values()))
        finally:
            self.s.stop_all()
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)
        self.assertTrue(task.resumable)
        self.assertEqual(len(task.verified_prefix), 1)
        saved = self.s.checkpoint(task)

        self.setUp()
        self.s.active_app, self.s.scope_id, self.s.scan_status = NOTES, "new", "complete"
        self.show("Blank", window_id=42)
        self.outcomes = [(verified("Inspected"), [button(1, "Blank", "AXStaticText")], NOTES, 42)]
        provider = self.record('say "Check the draft"')
        await self.s.resume_task(saved, "resume")
        self.assertEqual(len(provider.requests), 1)
        self.assertEqual(json.loads(provider.requests[0]["prompt"])["feedback"],
                         [dict(action="move_window", status="verified", after=NOTES)])
        self.assertFalse(carries(provider.requests[0]))


if __name__ == "__main__":
    import unittest

    unittest.main()
