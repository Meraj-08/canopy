"""Synthetic authenticated Guide turns, with no desktop or model."""
from canopy_brain.audio.stt import STTResult

if __package__:
    from .test_adaptive_lesson import AdaptiveFixture, button
else:
    from test_adaptive_lesson import AdaptiveFixture, button


class TestPowerPointGuide(AdaptiveFixture):
    options = AdaptiveFixture.options | {"target_app": "com.microsoft.Powerpoint"}

    async def test_insert_then_text_box_then_focused_editor(self):
        first = await self.scan(button("Insert"), text="Teach me to insert a text box in PowerPoint")
        self.assertEqual(first["workflow"], "slide_text_box")
        editor = button("Text Box", role="AXTextArea", focused=True)
        await self.scan(editor, status="blocked")
        self.submit("input.text.append", text="Actually, you do it.")
        self.assertEqual((await self.outcome("blocked"))["reason"], "unavailable")
        await self.scan(button("Text Box", 7), window_id=99, status="blocked")
        self.assertEqual((await self.scan(button("Text Box", 7)))["ref"], 7)
        await self.scan(dict(editor, focused=False), status="blocked")
        await self.scan(editor, status="completed")


class TestKeynoteGuide(AdaptiveFixture):
    options = AdaptiveFixture.options | {"target_app": "com.apple.iWork.Keynote"}

    async def test_addressed_voice_starts_manual_text_box_lesson(self):
        await self.listen()
        text = "Pip, teach me to add a text box in Keynote"
        self.stt.transcribe.return_value = STTResult(text, "en", 1.0, "fixture", confidence=0.99)
        self.feed(1)
        first = await self.scan(button("Text"), origin="voice")
        self.assertEqual(first["workflow"], "slide_text_box")
        await self.scan(button("Text Box", role="AXTextArea", focused=True), status="completed")


class TestFormFieldGuide(AdaptiveFixture):
    options = AdaptiveFixture.options | {"target_app": "com.apple.Safari"}

    async def test_focus_is_verified_without_typing_or_submitting(self):
        field = button("Project code", role="AXTextField")
        focused = dict(field, focused=True)
        task = await self.scan(field, text="Walk me through this unfamiliar form field")
        self.assertEqual(task["workflow"], "form_field")
        await self.scan(focused, button("Other", 2, role="AXTextField"), status="blocked")
        await self.scan(dict(focused, secure=True), status="blocked")
        await self.scan(dict(focused, label="Other"), status="blocked")
        await self.scan(focused, capture_generation=self.generation, status="blocked")
        self.assertIn("help text", (await self.scan(focused, status="completed"))["summary"])
