"""Offline paired Drive requests with scripted planning and command-tagged scans."""
from dataclasses import replace
from unittest.mock import AsyncMock, patch

if __package__:
    from .test_preliminary_voice import PairedOpenFixture
else:
    from test_preliminary_voice import PairedOpenFixture

from canopy_brain.commands import parse_command
from canopy_brain.dispatch import validate_registered_command

OPEN = 'plan 1 [[],[["app","TextEdit",[]],["window","move TextEdit left",[1]]]] :: open TextEdit'
MOVE = 'node 2 :: move_window TextEdit left'


class WindowFixture(PairedOpenFixture):
    goal = "open TextEdit, move TextEdit left"
    script = (OPEN + "\nminimize TextEdit", MOVE, 'done "Placed"')

    def placement(self, verb):
        clause = f"{verb} TextEdit to the left half"
        self.goal = f"open TextEdit, {clause}"
        return OPEN.replace("move TextEdit left", clause)

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.process = self.session.process_command = AsyncMock(wraps=self.session.process_command)
        self.validate = self.enterContext(patch("canopy_brain.recovery.validate_registered_command",
                                                wraps=validate_registered_command))

    async def start_open(self):
        self.submit("ax.elements", **self.initial)
        self.submit("input.text.append", text=self.goal)
        await self.read("task.started")
        return (await self.read("action.execute")).data["cmd_id"]


class TestLiveWindowPlan(WindowFixture):

    async def check_move(self, spoken, *, replies=2):
        opened = await self.begin(spoken)
        move = (await self.read("action.execute")).data
        self.assertEqual(move["kind"], "move_window")
        self.assertNotEqual(move["cmd_id"], opened)
        self.assertIn("permit", move)
        self.edited(move["cmd_id"])
        self.submit("action.result", cmd_id=move["cmd_id"], ok=True, verified=True,
                    evidence="AX position and size matched")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c.args[0]["kind"] for c in self.validate.call_args_list],
                         ["move_window"] if spoken else ["open", "move_window"])
        self.assertEqual(len(self.prompts), replies)
        self.assertTrue(any(plan and [r.cmd_id for r in plan.results] == [opened, move["cmd_id"]]
                            for (_, plan, _), _ in self.observe.call_args_list))

    async def test_typed(self):
        await self.check_move(False)

    async def test_spoken(self):
        await self.check_move(True)

    async def test_resize(self):
        self.script = (self.placement("resize"), MOVE, 'done "Placed"', "complete")
        await self.check_move(False, replies=4)

    async def test_arrange(self):
        self.script = (self.placement("arrange"), MOVE, 'done "Placed"', "complete")
        await self.check_move(False, replies=4)

    async def test_spoken_retry_same_window(self):
        self.script = ("malformed", OPEN, MOVE)
        await self.check_move(True, replies=3)
        self.assertEqual([c.args[0].kind.value for c in self.process.await_args_list],
                         ["open", "done", "move_window"])

    async def test_spoken_retry_changed_window(self):
        self.script = ("malformed", OPEN, MOVE)

        def parse(line):
            if line == "malformed":
                self.session.observed_window_id += 1
            return parse_command(line)

        with patch("canopy_brain.recovery.parse_command", side_effect=parse):
            await self.begin(True)
            task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "stale")
        self.assertEqual([c.args[0].kind.value for c in self.process.await_args_list], ["open", "done"])

    async def test_direction_only_placement(self):
        self.goal = "open TextEdit, left half"
        self.script = (OPEN.replace("move TextEdit left", "left half"), MOVE)
        await self.begin(False)
        move = (await self.read("action.execute")).data
        self.assertEqual(move["kind"], "move_window")
        self.assertEqual([c.args[0]["kind"] for c in self.validate.call_args_list], ["open", "move_window"])
        self.submit("action.result", cmd_id=move["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="not_sent", reason="You did not approve this step.")
        self.assertNotEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_plain_commands(self):
        self.script = ("open TextEdit", "move_window TextEdit left")
        await self.begin(False)
        move = (await self.read("action.execute")).data
        self.validate.assert_not_called()
        self.edited(move["cmd_id"])
        self.submit("action.result", cmd_id=move["cmd_id"], ok=True, verified=True,
                    evidence="AX position and size matched")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_busy_endpoint_and_unverified_open(self):
        key = await self.start_open()
        self.submit("capability.plan.execute", steps=[])
        self.assertEqual((await self.read("error")).data["code"], "busy")
        self.observation("ax.elements", self.opened, cmd_id=key)
        self.submit("action.result", cmd_id=key, ok=True, verified=False, dispatch_certainty="dispatched")
        task = (await self.read("task.updated")).data["task"]
        self.assertNotEqual(task["status"], "completed")
        self.assertFalse(task["steps"][1]["done"])
        self.process.assert_awaited_once()

    async def test_voice_endpoint(self):
        await self.listen()
        self.submit("capability.plan.execute", steps=[])
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.process.assert_not_awaited()


class TestWindowRejections(WindowFixture):
    async def rejected(self, child, *, first=OPEN, status="blocked"):
        self.script = (first, child)
        await self.begin(False)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], status)
        self.process.assert_awaited_once()

    async def test_unrelated_action(self):
        await self.rejected("node 2 :: type amber")

    async def test_wrong_window_action(self):
        await self.rejected("node 2 :: minimize TextEdit")

    async def reject_minimize(self, clause):
        self.goal = f"open TextEdit, {clause}"
        await self.rejected("node 2 :: minimize TextEdit", first=OPEN.replace("move TextEdit left", clause))

    async def test_window_object(self):
        await self.reject_minimize("put the TextEdit window on the right")

    async def test_named_window_without_article(self):
        await self.reject_minimize("move TextEdit window left")

    async def test_pronoun_object(self):
        await self.reject_minimize("place it on the right")

    async def test_implicit_window(self):
        await self.reject_minimize("snap to the left half")

    async def test_resize_rejects_minimize(self):
        await self.rejected("node 2 :: minimize TextEdit", first=self.placement("resize"))

    async def test_arrange_rejects_minimize(self):
        await self.rejected("node 2 :: minimize TextEdit", first=self.placement("arrange"))

    async def test_wrong_app(self):
        await self.rejected("node 2 :: move_window Safari left")

    async def test_wrong_position(self):
        await self.rejected("node 2 :: move_window TextEdit right")

    async def test_missing_dependency(self):
        await self.rejected(MOVE, first=OPEN.replace("[1]", "[]"))

    async def test_plain_child_cannot_bypass_structured_open(self):
        await self.rejected("move_window TextEdit left")

    async def test_lost_open_proof(self):
        publish = self.session.on_progress

        async def lose_proof(task):
            if publish:
                await publish(task)
            if task.verified_prefix:
                task.verified_prefix[0]["evidence"] = ""

        self.session.on_progress = lose_proof
        await self.rejected(MOVE, status="stale")

    async def test_wrong_node(self):
        await self.rejected(MOVE.replace("node 2", "node 1"))

    async def test_missing_opened_window(self):
        self.opened = dict(self.opened)
        del self.opened["window_id"]
        await self.rejected(MOVE, status="stale")

    async def test_ambiguous_opened_window(self):
        self.opened = dict(self.opened, scan_status="ambiguous")
        await self.rejected(MOVE, status="stale")

    async def check_focus_change(self, bundle):
        publish = self.session.on_progress

        async def drift(task):
            if publish:
                await publish(task)
            if task.verified_prefix:
                self.session.active_app = bundle
                self.session.observed_window_id += 1

        self.session.on_progress = drift
        await self.rejected(MOVE, status="stale")

    async def test_stale_window_between_turns(self):
        await self.check_focus_change("com.apple.TextEdit")

    async def test_unrelated_window_takes_focus(self):
        await self.check_focus_change("com.apple.Safari")

    async def test_registry_requires_observed_window(self):
        context = self.session.capability_execution_context

        def missing_window(**kwargs):
            return replace(context(**kwargs), observed_facts=frozenset())

        self.session.capability_execution_context = missing_window
        await self.rejected(MOVE, status="stale")
        self.assertEqual(self.validate.call_count, 2)


class TestDirectionalFocus(WindowFixture):
    preliminary_app = "Safari"
    initial = dict(WindowFixture.initial, active_app="com.apple.finder")
    opened = dict(WindowFixture.opened, active_app="com.apple.Safari",
                  elements=[dict(ref=1, role="AXTextField", label="Search")])
    rescanned = dict(opened, capture_generation=3)
    goal = "open Safari, put focus in the search field on the right"
    script = ('plan 1 [[],[["app","Safari",[]],["control","search field",[1]]]] :: open Safari',
              "node 2 :: focus #1")

    async def check_focus(self, spoken):
        await self.begin(spoken)
        focus = (await self.read("action.execute")).data
        self.assertEqual((focus["kind"], focus["element"]), ("focus", 1))
        self.assertIn("permit", focus)
        self.validate.assert_not_called()
        self.submit("action.result", cmd_id=focus["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="not_sent", reason="You did not approve this step.")
        self.assertNotEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_typed_focus(self):
        await self.check_focus(False)

    async def test_spoken_focus(self):
        await self.check_focus(True)


class TestDirectionalClicks(WindowFixture):
    preliminary_app = "Finder"
    opened = dict(WindowFixture.opened, active_app="com.apple.finder",
                  elements=[dict(ref=1, role="AXButton", label="file")])
    rescanned = dict(opened, capture_generation=3)

    async def check_click(self, phrase, spoken):
        self.goal = f"open Finder, {phrase} the file"
        button = phrase.replace("-", " ").split()[0]
        self.script = (
            f'plan 1 [[],[["app","Finder",[]],["control","{phrase} the file",[1]]]] :: open Finder',
            f"node 2 :: click #1 {button}",
        )
        await self.begin(spoken)
        click = (await self.read("action.execute")).data
        self.assertEqual((click["kind"], click["args"]["button"]), ("click", button))
        self.assertIn("permit", click)
        self.validate.assert_not_called()
        self.submit("action.result", cmd_id=click["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="not_sent", reason="You did not approve this step.")
        self.assertNotEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_typed_right_hyphen(self):
        await self.check_click("right-click", False)

    async def test_typed_right_space(self):
        await self.check_click("right click", False)

    async def test_typed_left_hyphen(self):
        await self.check_click("left-click", False)

    async def test_typed_left_space(self):
        await self.check_click("left click", False)

    async def test_spoken_right_hyphen(self):
        await self.check_click("right-click", True)

    async def test_spoken_right_space(self):
        await self.check_click("right click", True)

    async def test_spoken_left_hyphen(self):
        await self.check_click("left-click", True)

    async def test_spoken_left_space(self):
        await self.check_click("left click", True)


class TestPlacementFocus(WindowFixture):
    preliminary_app = "Safari"
    initial = TestDirectionalFocus.initial
    opened = TestDirectionalFocus.opened
    rescanned = TestDirectionalFocus.rescanned
    goal = 'open Safari, move Safari left, focus "Search"'
    script = ('plan 1 [[],[["app","Safari",[]],["window","move Safari left",[1]],'
              '["control","Search",[2]]]] :: open Safari',
              'node 2 :: move_window Safari left', 'node 3 :: focus #2', 'done "Focused"', 'complete')

    fields = [dict(ref=2, role="AXTextField", label="Search")]

    async def placed(self, spoken, **outcome):
        opened = await self.begin(spoken)
        move = (await self.read("action.execute")).data
        self.assertEqual(move["kind"], "move_window")
        self.assertIn("permit", move)
        self.opened = dict(self.opened, elements=self.fields)
        self.edited(move["cmd_id"])
        self.submit("action.result", cmd_id=move["cmd_id"], **(outcome or dict(
            ok=True, verified=True, evidence="AX position and size matched")))
        return opened, move["cmd_id"]

    async def check_chain(self, spoken):
        opened, moved = await self.placed(spoken)
        focus = (await self.read("action.execute")).data
        self.assertEqual((focus["kind"], focus["element"]), ("focus", 2))
        self.assertIn("permit", focus)
        self.opened = dict(self.opened, elements=[dict(self.opened["elements"][0], focused=True)])
        self.edited(focus["cmd_id"])
        self.submit("action.result", cmd_id=focus["cmd_id"], ok=True, verified=True,
                    evidence="AX focus matched")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c.args[0].kind.value for c in self.process.await_args_list],
                         ["open", "done", "move_window", "focus"] if spoken else ["open", "move_window", "focus"])
        self.assertEqual([c.args[0]["kind"] for c in self.validate.call_args_list],
                         ["move_window", "focus"] if spoken else ["open", "move_window", "focus"])
        self.assertTrue(any(plan and [r.cmd_id for r in plan.results] == [opened, moved, focus["cmd_id"]]
                            for (_, plan, _), _ in self.observe.call_args_list))

    async def test_typed_chain(self):
        await self.check_chain(False)

    async def test_spoken_chain(self):
        await self.check_chain(True)

    def control_objective(self, objective):
        self.script = (self.script[0].replace("Search", objective), *self.script[1:])

    async def test_typed_exact_focus_clause(self):
        self.control_objective(r'focus \"Search\"')
        await self.check_chain(False)

    async def test_spoken_exact_focus_clause(self):
        self.control_objective(r'focus \"Search\"')
        await self.check_chain(True)

    async def test_partial_focus_clause(self):
        self.control_objective("focus")
        await self.refused(False, "blocked")

    async def refused(self, spoken, status=None, **outcome):
        await self.placed(spoken, **outcome)
        task = (await self.read("task.updated")).data["task"]
        if status:
            self.assertEqual(task["status"], status, task)
        self.assertNotEqual(task["status"], "completed")
        self.assertFalse(task["steps"][2]["done"])
        self.assertEqual([c.args[0].kind.value for c in self.process.await_args_list],
                         ["open", "done", "move_window"] if spoken else ["open", "move_window"])

    async def test_typed_focus_depends_on_open_and_move(self):
        self.script = (self.script[0].replace("[2]", "[1,2]"), *self.script[1:])
        await self.check_chain(False)

    async def test_typed_focus_depends_on_move_and_open(self):
        self.script = (self.script[0].replace("[2]", "[2,1]"), *self.script[1:])
        await self.check_chain(False)

    async def test_spoken_focus_depends_on_open_and_move(self):
        self.script = (self.script[0].replace("[2]", "[1,2]"), *self.script[1:])
        await self.check_chain(True)

    async def test_spoken_focus_depends_on_move_and_open(self):
        self.script = (self.script[0].replace("[2]", "[2,1]"), *self.script[1:])
        await self.check_chain(True)

    async def test_missing_move_dependency(self):
        self.script = (self.script[0].replace("[2]", "[1]"), *self.script[1:])
        await self.refused(False, "blocked")

    async def test_spoken_missing_move_dependency(self):
        self.script = (self.script[0].replace("[2]", "[]"), *self.script[1:])
        await self.refused(True, "blocked")

    async def test_plain_focus_after_structured_move(self):
        self.script = (*self.script[:2], "focus #2")
        await self.refused(False, "blocked")

    async def test_wrong_field(self):
        self.fields = [dict(self.fields[0], label="Other")]
        await self.refused(True, "stale")

    async def test_duplicate_field(self):
        self.fields = [*self.fields, dict(self.fields[0], ref=3)]
        await self.refused(False, "stale")

    def after_move(self, change):
        publish = self.session.on_progress

        async def changed(task):
            if publish:
                await publish(task)
            if len(task.verified_prefix) == 2:
                change(task)

        self.session.on_progress = changed

    async def test_spoken_window_drift(self):
        self.after_move(lambda task: setattr(self.session, "observed_window_id", 99))
        await self.refused(True, "stale")

    async def test_scope_drift(self):
        self.after_move(lambda task: setattr(self.session, "scope_id", self.initial["scope_id"]))
        await self.refused(False, "stale")

    async def test_lost_move_evidence(self):
        self.after_move(lambda task: task.verified_prefix[1].update(evidence=""))
        await self.refused(False, "stale")

    async def test_stop(self):
        self.after_move(lambda task: setattr(self.session, "stopped", True))
        await self.refused(True, "stopped")

    async def test_denied_move(self):
        await self.refused(False, ok=False, verified=False, dispatch_certainty="not_sent",
                           reason="You did not approve this step.")

    async def test_uncertain_move(self):
        await self.refused(True, ok=False, verified=False, dispatch_certainty="possibly_sent")

    async def test_unverified_move(self):
        await self.refused(False, ok=True, verified=False, dispatch_certainty="dispatched")

    def change_registry_after_move(self, **changes):
        context = self.session.capability_execution_context

        def change(task):
            self.session.capability_execution_context = lambda **kwargs: replace(context(**kwargs), **changes)

        self.after_move(change)

    async def test_live_registry_lost_window(self):
        self.change_registry_after_move(observed_facts=frozenset())
        await self.refused(False, "stale")
        self.assertEqual(self.validate.call_args.args[0]["kind"], "focus")

    async def test_registry_window_drift(self):
        self.change_registry_after_move(window_id=99)
        await self.refused(True, "stale")

    async def test_unrelated_move_evidence(self):
        await self.refused(False, ok=True, verified=True, evidence="AX focus matched")

    async def test_focus_denial_does_not_replay(self):
        await self.placed(True)
        focus = (await self.read("action.execute")).data
        self.assertEqual(focus["kind"], "focus")
        self.submit("action.result", cmd_id=focus["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="not_sent", reason="You did not approve this step.")
        task = (await self.read("task.updated")).data["task"]
        self.assertNotEqual(task["status"], "completed")
        self.assertEqual([step["done"] for step in task["steps"]], [True, True, False])
        self.assertEqual([c.args[0].kind.value for c in self.process.await_args_list],
                         ["open", "done", "move_window", "focus"])
