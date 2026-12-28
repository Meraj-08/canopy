"""General Act production loop with scripted planner and in-memory desktop."""
from dataclasses import replace
import json

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
else:
    from test_general_act import GeneralActFixture, button, refused, sent, verified


CASES = [
    ('Open Notes then set Caption to "47 cobalt beads" then open Preview', "47 cobalt beads", "47"),
    ('Notes खोलो फिर Caption में "४७ नीले मनके" सेट करो फिर Preview खोलो', "४७ नीले मनके", "४७"),
    ('Notes kholo phir Caption mein "47 neele moti" set karo phir Preview kholo', "47 neele moti", "47"),
]


class LiveReplanningTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scan_status = "complete"
        self.s.scope_id = "1" * 36
        self.field = button(42, "Caption", "AXTextField", focused=True)

    async def exercise(self, case, *, alternatives=None, after=None, failure=None,
                       outcome=None, destination=True, finish=False):
        goal, value, number = case
        constraints = [["quantity", number]]
        if destination:
            constraints.append(["destination", "Caption"])
        payload = json.dumps([constraints, [
            ["app", "Notes", []], ["text", value, [1]], ["app", "Preview", [2]],
        ]], ensure_ascii=False)
        plans = [f"plan 1 {payload} :: open Notes", f'node 2 :: type "{value}"']
        plans.extend(alternatives or [f'node 2 :: ax_set #42 "{value}"'])
        window = ("com.apple.Notes", 51)
        outcomes = [(verified("Foreground app verified"), [self.field], *window),
                    (failure or refused("Moved", retryable=True),
                     [self.field] if after is None else after, *window),
                    (outcome or verified("AX field value matched"), [self.field], *window)]
        if finish:
            plans.append("open Preview")
            outcomes.append((verified("Foreground app verified"), [button()], "com.apple.Preview", 52))
        return await self.run_goal([*plans, 'say "Check the field"'], outcomes, goal)

    async def test_changed_quantity_corrected_before_native_input(self):
        for case in CASES:
            with self.subTest(goal=case[0]):
                self.setUp()
                _, value, number = case
                wrong = value.replace(number, "51")
                task = await self.exercise(case, alternatives=[
                    f'node 2 :: ax_set #42 "{wrong}"', f'node 2 :: ax_set #42 "{value}"',
                ], finish=True)
                self.assertEqual([c["kind"] for c in self.commands], ["open", "type", "ax_set", "open"], task)
                self.assertEqual(self.commands[2]["args"]["value"], value)
                self.assertEqual(self.commands[-1]["args"]["target"], "Preview")
                self.assertEqual(task["commands_verified"], 3)
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(len(set(c["cmd_id"] for c in self.commands)), 4)
                self.assertEqual(self.commands[2]["args"].get("review"), "required")
                self.assertNotEqual(self.permits[1], self.permits[2])
                self.assertEqual(self.prompts[3]["task_plan"]["effects"], [[1, "app", 1]])
                self.assertEqual(self.prompts[3]["task_plan"]["ready"], [2])

    async def test_no_inferred_replacement_authority(self):
        for case, prefix, suffix in zip(CASES, ("Do not ", "मत ", "mat "),
                                        (" if connected", " अगर जुड़े हों", " agar connected ho")):
            goal, value, number = case
            for changed in (goal.replace("Caption", prefix + "Caption"), goal + suffix, goal):
                with self.subTest(goal=changed):
                    self.setUp()
                    task = await self.exercise((changed, value, number), destination=changed != goal)
                    self.assertEqual([c["kind"] for c in self.commands], ["open", "type"], task)
                    self.assertEqual(task["status"], "blocked")

    async def test_rescan_and_owner_fences(self):
        for change in [dict(after=[replace(self.field, ref=43)]),
                       dict(after=[replace(self.field, label="Title")]),
                       dict(after=[replace(self.field, frame=(1, 2, 6, 7))]),
                       dict(after=[self.field, replace(self.field, ref=43, focused=False)]),
                       dict(after=[self.field, button(3, "Other", selected=True)]),
                       dict(failure=sent()), dict(failure=refused()), dict(failure=dict(refused(retryable=True),
                                                                  dispatch_certainty="possibly_sent"))]:
            with self.subTest(change=change):
                self.setUp()
                task = await self.exercise(CASES[0], **change)
                self.assertEqual(len(self.commands), 2, task)
                self.assertNotEqual(task["status"], "completed")

    async def test_no_loop_or_unbound_replacement(self):
        case = CASES[0]
        correct = f'node 2 :: ax_set #42 "{case[1]}"'
        retry = f'node 2 :: type "{case[1]}"'
        for proposals, outcome, expected in [
            ([retry, retry], None, 2),
            ([correct.split(" :: ")[1]] * 2, None, 2),
            ([correct, retry], refused("Moved", retryable=True), 3),
            ([correct, retry], sent(), 3),
            (["open Notes"], None, 2),
        ]:
            with self.subTest(proposals=proposals):
                self.setUp()
                task = await self.exercise(case, alternatives=proposals, outcome=outcome)
                self.assertEqual(len(self.commands), expected, task)
                self.assertNotEqual(task["status"], "completed")

    async def test_mixed_clauses_and_quoted_separator(self):
        value = "82 then 63"
        case = (f'Please activate Notes, Caption mein "{value}" set kar do फिर Preview खोलें', value, "82")
        task = await self.exercise(case, finish=True)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "type", "ax_set", "open"], task)
        self.assertEqual(self.commands[2]["args"]["value"], value)
        self.assertEqual(self.commands[2]["args"]["review"], "required")

    async def test_refused_review_does_not_switch_back(self):
        task = await self.exercise(CASES[0], outcome=refused(), finish=True)
        self.assertEqual(self.commands[-1]["args"]["review"], "required")
        self.assertEqual([c["kind"] for c in self.commands], ["open", "type", "ax_set"])
        self.assertEqual(task["commands_verified"], 1)
        self.assertNotEqual(task["status"], "completed")

    async def test_stop_after_rescan_prevents_replanning(self):
        original = self.s.desktop.send

        async def stop_after_rejection(raw):
            await original(raw)
            if len(self.commands) == 2:
                self.s.stopped = True

        self.s.desktop.send = stop_after_rejection
        task = await self.exercise(CASES[0])
        self.assertEqual(task["status"], "stopped")
        self.assertEqual(len(self.permits), 2)
