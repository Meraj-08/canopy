"""Synthetic goals, scripted replies and disposable observations only."""
import json
import unittest

from canopy_brain.recovery import describe
from canopy_brain.task_plan import Obstacle, Result, ResultKind, TaskPlan, proposal


if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
else:
    from test_general_act import GeneralActFixture, button, refused, sent, verified


GOAL = 'कल ३ opciones de Kyoto を比較して、最安だけを「旅」に保存。sin enviar'
BOUNDS = [["date", "कल"], ["quantity", "३"], ["source", "Kyoto"],
          ["preference", "最安だけ"], ["destination", "旅"], ["restriction", "sin enviar"]]
STEPS = [["app", "Kyoto", []], ["observation", "比較", [1]],
         ["document", "旅", []], ["text", "保存", [2, 3]]]


def encode(steps=STEPS, constraints=BOUNDS):
    return json.dumps([constraints, steps], ensure_ascii=False)


class TaskPlanTests(unittest.TestCase):
    def setUp(self):
        self.plan = TaskPlan.parse(GOAL, encode())

    def test_fork_join_and_typed_receipt_links(self):
        plan = self.plan
        receipts = []
        for node, ready, action in [(3, (1, 3), "new_document"), (1, (1,), "open"),
                                    (2, (2,), "verify"), (4, (4,), "type")]:
            self.assertEqual(plan.ready, ready)
            receipts.append(dict(action=action, evidence="private readback", evidence_source="ax_readback"))
            plan = plan.observe(node, receipts)
        self.assertEqual(plan.ready, ())
        self.assertEqual(plan.results[-1], Result(4, ResultKind.TEXT, 4))
        self.assertNotIn("private", json.dumps(plan.context()))
        self.assertNotIn("completed", plan.context())
        self.assertEqual(plan.goal, GOAL)
        self.assertEqual(json.loads(json.dumps(plan.constraints)), BOUNDS)

    def test_replan_preserves_constraints_and_progress(self):
        plan = self.plan.observe(1, [dict(action="open", evidence="frontmost")])
        self.assertEqual(plan.context(Obstacle.LOGIN)["replan"], "login")
        alternate = [STEPS[0], ["control", "opciones", [1]], *STEPS[2:]]
        revised = plan.revise(encode(alternate))
        self.assertEqual(revised.revision, 2)
        self.assertEqual(revised.results, plan.results)
        self.assertEqual(revised.ready, (2, 3))
        for payload in [encode(constraints=BOUNDS[:-1]), encode([STEPS[2]])]:
            with self.assertRaises(ValueError):
                plan.revise(payload)

    def test_rejects_bad_graph_and_untrusted_fields(self):
        for payload in ["{}", "[[],[]]", "[" * 1800, " " * 4097, encode([STEPS[0]] * 17),
                        encode(constraints=[["date", "tomorrow"]]), encode(constraints=[["approved", "旅"]]),
                        encode([["control", "screen text", []]]), encode([["completed", "旅", []]]),
                        encode([["text", "旅", [], True]]), encode([[{}, "旅", []]]),
                        *(encode([STEPS[0], ["control", "旅", edges]])
                          for edges in ([2], [3], [-1], [0], [1, 1], [True], [1.0], "1"))]:
            with self.subTest(payload=payload[:80]), self.assertRaises(ValueError):
                TaskPlan.parse(GOAL, payload)

    def test_no_claims_wrong_types_unready_nodes_or_reused_proof(self):
        row = dict(action="open", evidence="frontmost")
        for changes in [dict(evidence=""), dict(action="click"), dict(evidence_source="model_claim")]:
            self.assertIs(self.plan.observe(1, [row | changes]), self.plan)
        with self.assertRaises(ValueError):
            self.plan.observe(4, [row])
        with self.assertRaises(ValueError):
            self.plan.observe(1, [row]).observe(3, [row])

    def test_proposals_require_one_ready_matching_effect_in_this_goal(self):
        first = f'plan 1 {encode()} :: open "Maps"'
        self.assertEqual(proposal(first, GOAL, None), (self.plan, 1, 'open "Maps"'))
        self.assertEqual(proposal("node 3 :: new_document", GOAL, self.plan)[1], 3)
        for line in [first + "\nopen Mail", "node 2 :: verify label", "node 1 :: type x",
                     "node 0 :: open Maps", "node 3 :: done yes", "node 3 :: "]:
            with self.assertRaises(ValueError):
                proposal(line, GOAL, self.plan)
        with self.assertRaises(ValueError):
            proposal("node 1 :: open Maps", GOAL, None)
        with self.assertRaises(ValueError):
            proposal(first, GOAL + "!", self.plan)


class PlanLoopTests(GeneralActFixture):
    goal = 'Visit "Saffron" then leave "Jade" in view sin enviar'
    steps = [["control", "Saffron", []], ["control", "Jade", [1]]]
    bounds = [["restriction", "sin enviar"]]

    async def test_fresh_refs_after_obstacle_and_independent_review(self):
        payload = encode(self.steps, self.bounds)
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {payload} :: ax_press #1", "node 2 :: ax_press #8",
             f"plan 2 {payload} :: ax_press #9", 'done "checked"', "complete"],
            [(verified(), [button(8, "Jade", "AXTab")]),
             (refused("Moved", retryable=True), [button(9, "Jade", "AXTab")]),
             (verified(), [])], self.goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["element"] for c in self.commands], [1, 8, 9])
        self.assertEqual(self.prompts[1]["task_plan"]["ready"], [2])
        self.assertIn("task_plan", self.prompts[1]["untrusted_fields"])
        self.assertEqual(self.prompts[2]["task_plan"]["replan"], "not_sent")
        self.assertEqual(self.prompts[3]["task_plan"]["revision"], 2)
        self.assertEqual(self.prompts[3]["task_plan"]["effects"], [[1, "control", 1], [2, "control", 2]])
        self.assertNotIn("task_plan", self.prompts[-1])

    async def test_missing_dependency_never_dispatches(self):
        line = f"plan 2 {encode(self.steps, self.bounds)} :: ax_press #1"
        task = await self.run_goal([line] * 3, [], self.goal)
        self.assertEqual(task["status"], "parse_error")
        self.assertFalse(self.commands)

    async def test_login_retains_goal_and_prompts_human_handoff(self):
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(self.steps, self.bounds)} :: ax_press #1", 'say "Please sign in yourself"'],
            [(verified(), [button(2, "Iniciar sesión")])], self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["replan"], "login")
        self.assertEqual(self.prompts[1]["goal"], self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["constraints"], self.bounds)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(task["status"], "handoff", task)

    async def test_exhausted_graph_does_not_prove_goal(self):
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(self.steps[:1], self.bounds)} :: ax_press #1",
             'done "finished"', "incomplete 2", 'say "Need a new observation"'],
            [(verified(), [])], self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["ready"], [])
        self.assertEqual(self.prompts[-1]["task_plan"]["replan"], "missing_proof")
        self.assertEqual(self.prompts[-1]["goal"], self.goal)
        self.assertNotEqual(task["status"], "completed")

    async def test_streamed_dispatch_without_proof_does_not_unlock_dependents(self):
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        self.outcomes = [(sent(), [button(2, "ログイン")])]
        replies = iter([f"plan 1 {encode(self.steps, self.bounds)} :: ax_press #1", 'done "checked"'])

        async def stream(**params):
            self.prompts.append(json.loads(params["prompt"]))
            yield "local:fixture", next(replies), 1.0

        self.s.router.stream_plan_lines = stream
        task = (await self.s.run_task(self.goal))["task"]
        self.assertEqual(task["status"], "dispatched", task)
        self.assertEqual(self.prompts[1]["task_plan"]["effects"], [])
        self.assertEqual(self.prompts[1]["task_plan"]["ready"], [1])
        self.assertEqual(self.prompts[1]["task_plan"]["replan"], "login")
        self.assertEqual(len(self.commands), 1)

    def test_secure_control_presence_stays_local(self):
        plan = TaskPlan.parse(self.goal, encode(self.steps, self.bounds))
        self.s.update_elements([button(2, "", "AXTextField", secure=True)])
        for local, expected in [(False, None), (True, "login")]:
            self.s.local_only = local
            body = json.loads(describe(self.s, [], self.goal, plan=plan))
            self.assertEqual(body["task_plan"]["replan"], expected)

    async def test_login_alternate_path_keeps_prior_receipt(self):
        initial = [self.steps[0], ["observation", "Jade", [1]]]
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(initial, self.bounds)} :: ax_press #1",
             f"plan 2 {encode(self.steps, self.bounds)} :: ax_press #4", 'done "checked"', "complete"],
            [(verified(), [button(2, "Sign in"), button(4, "Jade", "AXTab")]), (verified(), [])],
            self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["replan"], "login")
        self.assertEqual(self.prompts[2]["task_plan"]["effects"], [[1, "control", 1], [2, "control", 2]])
        self.assertEqual(self.prompts[2]["goal"], self.goal)
        self.assertEqual([c["element"] for c in self.commands], [1, 4])
        self.assertEqual(task["status"], "completed", task)
