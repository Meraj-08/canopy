import json
import unittest
import uuid
from pathlib import Path
from unittest.mock import AsyncMock

from canopy_brain.instant import match_instant_command, native_paragraph_command

if __package__:
    from .test_edit_review import APP, ReviewFixture
else:
    from test_edit_review import APP, ReviewFixture


# Produced and checked by ParagraphExecutorTests using GeneralAction and AXActiveLayer.
EXECUTOR = json.loads((Path(__file__).parent / "fixtures/paragraph-executor.json").read_text())


class ParagraphRouteTests(unittest.TestCase):
    def test_no_text_only_internal_requests(self):
        ref = "canopy-selection-" + "a" * 24
        for request in ("TextEdit bold selection", "TextEdit select then bold selection",
                        "TextEdit scroll then bold selection", "New TextEdit document with " + ref, "type " + ref):
            with self.subTest(request=request):
                self.assertIsNone(match_instant_command(request))

    def test_only_fixed_operations(self):
        reference = "canopy-selection-" + "a" * 24
        request = "New TextEdit document with " + reference
        route = native_paragraph_command(request)
        self.assertIsNotNone(route)
        self.assertEqual([command.kind.value for command in route.commands], ["open", "new_document", "type"])
        self.assertEqual(route.commands[-1].args, {"text": reference, "expect": "new_document", "review": "required"})
        self.assertIsNone(native_paragraph_command(request + " and send"))


class ParagraphProtocolTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True,
                   capabilities=["task.started", "task.progress", "capture.invalidation", "act.general.v1"])

    async def test_no_planner_fallback_for_internal_text(self):
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        for text in ("TextEdit bold selection", "TextEdit select then bold selection",
                     "TextEdit scroll then bold selection", "type canopy-selection-" + "x" * 24,
                     "New TextEdit document with canopy-selection-" + "x" * 24):
            self.post("input.text.append", text=text)
            await self.read("task.started")
            await self.status("blocked")
            await self.read("budget.update")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_speech_and_malformed_flags_cannot_start_native_edits(self):
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        result = await self.session.run_task("TextEdit bold selection", speech_start_ns=1)
        self.assertEqual(result["task"]["status"], "blocked")
        for flag, text in ((1, "TextEdit bold selection"), (True, "type arbitrary text")):
            self.post("input.text.append", native_paragraph=flag, text=text)
            self.assertEqual((await self.read("error")).data["code"], "invalid_paragraph")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_signed_sequence(self):
        await self.creation_sequence()

    async def test_standalone_open_panel_can_create(self):
        await self.creation_sequence(open_layer=EXECUTOR["panel"])

    async def test_panel_without_verified_open_stops_before_creation(self):
        await self.creation_sequence(open_layer=EXECUTOR["panel"], unverified=True, stop_after="open")

    async def test_nested_sheet_stops_before_creation(self):
        await self.creation_sequence(open_layer=EXECUTOR["sheet"], stop_after="open")

    async def test_new_window_must_be_clean_before_typing(self):
        await self.creation_sequence(created_layer=EXECUTOR["panel"], stop_after="new_document")

    async def test_menu_stops_before_creation(self):
        await self.creation_sequence(open_layer=EXECUTOR["menu"], stop_after="open")

    async def test_secure_open_panel_stops_before_creation(self):
        await self.creation_sequence(open_layer=EXECUTOR["panel"], secure=True, stop_after="open")

    async def test_panel_in_wrong_app_stops_before_creation(self):
        await self.creation_sequence(open_layer=EXECUTOR["panel"], app="com.apple.Notes", stop_after="open")

    async def test_open_panel_requires_valid_scope(self):
        await self.creation_sequence(open_layer=EXECUTOR["panel"], missing_scope=True, stop_after="open")

    async def creation_sequence(self, open_layer=None, created_layer=None, stop_after=None,
                                secure=False, app=APP, missing_scope=False, unverified=False):
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        reference = "canopy-selection-" + "a" * 24
        self.post("ax.elements", active_app="com.apple.Notes", elements=[], scope_id=str(uuid.uuid4()), scan_status="complete")
        self.post("input.text.append", native_paragraph=True, text="New TextEdit document with " + reference)
        await self.read("task.started")
        destination = str(uuid.uuid4())
        opened = None if missing_scope else str(uuid.uuid4())
        for kind in ("open", "new_document", "type"):
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], kind)
            self.assertTrue(action["action_proof"])
            self.assertTrue(action["cmd_id"].startswith("paragraph-"))
            if kind == "type":
                self.assertEqual(action["args"]["text"], reference)
                self.assertEqual(action["args"].get("review"), "required", action["args"])
            self.post("ax.elements", active_app=app, elements=[dict(self.field, secure=secure)],
                      cmd_id=action["cmd_id"], scope_id=opened if kind == "open" else destination, scan_status="complete",
                      transient_layer=open_layer if kind == "open" else created_layer)
            if kind == "type":
                self.post("action.result", cmd_id=action["cmd_id"], **EXECUTOR["type"])
            elif kind == "open" and unverified:
                self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=False,
                          dispatch_certainty="dispatched", evidence="No readback")
            else:
                self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX matched")
            if kind == stop_after:
                task = (await self.read("task.updated")).data["task"]
                self.assertEqual(task["status"], "unverified" if unverified else "stale")
                self.assertEqual(task["commands_dispatched"], 1 if kind == "open" else 2)
                self.assertIsNone(self.session.review)
                return
        await self.status("completed")
        self.assertEqual((await self.read("budget.update")).data["calls"], 0)
        self.session.router.stream_plan.assert_not_awaited()

    async def test_ordered_edit_after_clarification(self):
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        for first, kind in (("scroll", "scroll"), ("select", "press")):
            self.post("input.text.append", native_paragraph=True, text=f"TextEdit {first} then bold selection")
            await self.read("task.started")
            for step in (kind, "menu"):
                action = (await self.read("action.execute")).data
                self.assertEqual(action["kind"], step)
                self.assertTrue(action["cmd_id"].startswith("paragraph-"))
                self.assertEqual(action["args"].get("review"), "required", action["args"])
                self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
                if step == "menu":
                    self.post("action.result", cmd_id=action["cmd_id"], **EXECUTOR["bold"])
                elif step == "press":
                    self.assertEqual(action["args"]["keys"], "option+shift+up")
                    self.post("action.result", cmd_id=action["cmd_id"], **EXECUTOR["press"])
                else:
                    self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX matched")
            self.assertEqual(action["args"]["value"], "Font > Bold")
            await self.status("completed")
            await self.read("budget.update")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_unverified_creation_never_advances_to_type(self):
        self.post("ax.elements", active_app=APP, elements=[self.field], scope_id=str(uuid.uuid4()), scan_status="complete")
        self.post("input.text.append", native_paragraph=True, text="New TextEdit document with canopy-selection-" + "b" * 24)
        await self.read("task.started")
        for kind in ("open", "new_document"):
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], kind)
            self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"],
                      scope_id=str(uuid.uuid4()), scan_status="complete")
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=kind == "open",
                      dispatch_certainty="observed_effect" if kind == "open" else "dispatched", evidence="fixture")
        outcome = await self.read("task.updated")
        self.assertNotEqual(outcome.data["task"]["status"], "completed")

    async def test_creation_cannot_reuse_existing_window_scope(self):
        scope = str(uuid.uuid4())
        self.post("ax.elements", active_app=APP, elements=[self.field], scope_id=scope, scan_status="complete")
        self.post("input.text.append", native_paragraph=True, text="New TextEdit document with canopy-selection-" + "c" * 24)
        await self.read("task.started")
        for kind in ("open", "new_document"):
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], kind)
            self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"],
                      scope_id=scope, scan_status="complete")
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="fixture")
        await self.status("stale")

    async def test_bold_only_after_explicit_heading_choice(self):
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        self.post("input.text.append", native_paragraph=True, text="TextEdit bold selection")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "menu")
        self.assertEqual(action["args"], {"target": "Format", "value": "Font > Bold", "review": "required"})
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], **EXECUTOR["bold"])
        await self.status("completed")

    async def test_redirect_uses_reviewed_reference_only(self):
        reference = "canopy-selection-" + "x" * 24
        self.post("input.text.append", native_paragraph=True, text="type " + reference)
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "type")
        self.assertEqual(action["args"], {"text": reference, "review": "required"})
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=False, verified=False,
                  dispatch_certainty="possibly_sent", evidence="Lost receipt")
        outcome = await self.read("task.updated")
        self.assertNotEqual(outcome.data["task"]["status"], "completed")

    async def pause_paste(self, *, matching):
        self.post("input.text.append", native_paragraph=True, text="type canopy-selection-" + "x" * 24)
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.post("task.pause")
        await self.read("task.pausing")
        self.post("task.unsent", cmd_id=action["cmd_id"] if matching else "paragraph-stale")
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": None, "uncertain": not matching})

    async def test_unsent_paragraph_needs_no_checkpoint(self):
        await self.pause_paste(matching=True)

    async def test_stale_unsent_leaves_paragraph_uncertain(self):
        await self.pause_paste(matching=False)
