"""Synthetic goals, scripted replies and disposable observations only."""
import asyncio
from dataclasses import replace
import json
import unittest
from unittest.mock import patch

import httpx

from canopy_brain import capability_registry as registry
from canopy_brain.capability_registry import validate_plan
from canopy_brain.task_preparation import VerifiedPreparation
from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.providers import (InterruptedPlannerReply, ModelRouter, ProviderSpec,
                                    _MAX_OUTPUT_CHARS, _MAX_OUTPUT_TOKENS, parse_provider_spec)
from canopy_brain.recovery import _LiveTurn, describe
from canopy_brain.task_plan import (MAX_CONSTRAINTS, MAX_PLAN_BYTES, MAX_STEPS, Obstacle, Result,
                                   ResultKind, TaskPlan, proposal)


if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
    from .test_provider_streaming import Body, DONE, delta, event
else:
    from test_general_act import GeneralActFixture, button, refused, sent, verified
    from test_provider_streaming import Body, DONE, delta, event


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
            plan = plan.observe(node, receipts, plan.steps[node - 1].objective)
        self.assertEqual(plan.ready, ())
        self.assertEqual(plan.results[-1], Result(4, ResultKind.TEXT, 4, action="type"))
        self.assertNotIn("private", json.dumps(plan.context()))
        self.assertNotIn("completed", plan.context())
        self.assertEqual(plan.goal, GOAL)
        self.assertEqual(json.loads(json.dumps(plan.constraints)), BOUNDS)

    def test_replan_preserves_constraints_and_progress(self):
        plan = self.plan.observe(1, [dict(action="open", evidence="frontmost", activated="Kyoto")])
        self.assertEqual(plan.context(Obstacle.LOGIN)["replan"], "login")
        alternate = [STEPS[0], ["control", "opciones", [1]], *STEPS[2:]]
        revised = plan.revise(encode(alternate))
        self.assertEqual(revised.plan_revision, 2)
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
        row = dict(action="open", evidence="frontmost", activated="Kyoto")
        for changes in [dict(evidence=""), dict(action="click"), dict(evidence_source="model_claim")]:
            self.assertIs(self.plan.observe(1, [row | changes]), self.plan)
        with self.assertRaises(ValueError):
            self.plan.observe(4, [row])
        with self.assertRaises(ValueError):
            self.plan.observe(1, [row]).observe(3, [row])

    def test_sent_node_is_frozen_and_does_not_unlock_children(self):
        plan = self.plan.mark_sent(1).revise(encode())
        self.assertEqual(plan.sent, (1,))
        self.assertEqual(plan.ready, (3,))
        self.assertEqual(proposal("1", None, GOAL, plan, "open"), (plan, None))
        with self.assertRaises(ValueError):
            plan.revise(encode([STEPS[2]]))

    def test_wrong_press_or_partial_effect_is_not_an_objective(self):
        goal = "Press Pine three times then select Elm"
        for objective, label in [("Pine", "Elm"), ("Press Pine three times", "Pine")]:
            plan = TaskPlan.parse(goal, encode([["control", objective, []], ["control", "Elm", [1]]], []))
            row = dict(action="ax_press", evidence="AX tab selected", control_in_goal=label)
            attempted = plan.observe(1, [row])
            self.assertEqual(attempted.ready, ())
            self.assertEqual(attempted.results, ())

    def test_verified_subexcerpt_freezes_attempt_without_unlocking_dependants(self):
        goal = "Click Save, then open Notes"
        steps = [["control", "Save", []], ["app", "Notes", [1]]]
        plan = TaskPlan.parse(goal, encode(steps, []))
        row = dict(action="click", evidence="AX button pressed", control_in_goal="Save")
        plan = replace(plan, obstacle=Obstacle.REJECTED)
        attempted = plan.observe(1, [row], verified_clause="Click Save")
        self.assertIsNone(attempted.obstacle)
        self.assertEqual(attempted.sent, (1,))
        self.assertEqual(attempted.results, ())
        self.assertEqual(attempted.revise(encode(steps, [])).ready, ())
        with self.assertRaises(ValueError):
            attempted.revise(encode([["app", "Notes", []]], []))


class PlanLoopTests(GeneralActFixture):
    goal = 'Visit "Saffron" then leave "Jade" in view sin enviar'
    steps = [["control", "Saffron", []], ["control", "Jade", [1]]]
    bounds = [["restriction", "sin enviar"]]

    def maximum_plan(self):
        def compact(steps, constraints):
            return json.dumps([constraints, steps], ensure_ascii=False, separators=(",", ":"))

        bounds = [["date", "कल"]]
        steps = [
            ["app", "TextEdit", []],
            ["observation", "比較", [1]],
            ["document", "旅", []],
            ["text", "保存", [2, 3]],
            *(["app", "旅", [i]] for i in range(4, MAX_STEPS - 1)),
            ["text", "保存", [MAX_STEPS - 1]],
        ]
        self.assertEqual(len(steps), MAX_STEPS)
        padding = "x" * (MAX_PLAN_BYTES - len(compact(steps, bounds).encode()))
        steps[-1][1] += padding
        goal = "Open TextEdit then " + GOAL.replace("保存", steps[-1][1])
        payload = compact(steps, bounds)
        self.assertEqual(len(payload.encode()), MAX_PLAN_BYTES)
        return goal, payload

    def test_maximum_multilingual_plan_leaves_room_for_command(self):
        goal, payload = self.maximum_plan()
        command = 'open "TextEdit"'
        line = f"plan 1 {payload} :: {command}"
        self.assertLess(len(line), _MAX_OUTPUT_CHARS)
        self.assertLess(len(line.encode()), _MAX_OUTPUT_TOKENS)
        turn = _LiveTurn(self.s, 0, goal)
        self.assertEqual(turn.parse(line), parse_command(command))
        self.assertEqual(len(turn.plan.steps), MAX_STEPS)
        # All MAX_CONSTRAINTS multilingual bounds still fit cleanly within MAX_PLAN_BYTES.
        self.assertEqual(len(TaskPlan.parse(goal, encode(STEPS, BOUNDS)).constraints), MAX_CONSTRAINTS)
        for too_large in (payload + " ", encode([STEPS[0]] * (MAX_STEPS + 1), []),
                          encode([STEPS[0]], BOUNDS + [["condition", "比較"]])):
            with self.assertRaises(ValueError):
                TaskPlan.parse(goal, too_large)

    async def stream_plan(self, *packets, body=Body, structured=True):
        goal, payload = self.maximum_plan()
        if structured:
            prefix = f"plan 1 {payload} :: "
            packets = (delta(prefix[:90]), delta(prefix[90:]), *packets)
        replies = iter([body(*packets), Body(delta('say "Check"'), DONE)])
        requests = []

        def respond(request):
            requests.append(json.loads(request.content))
            return httpx.Response(200, stream=next(replies), headers={"Content-Type": "text/event-stream"})

        spec = ProviderSpec("openai", "fixture", "https://api.openai.com/v1")
        with patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {spec.full_name: (2.5, 10)}):
            self.s.router = ModelRouter([spec], budget=self.s.budget, transport=httpx.MockTransport(respond))
            task = (await self.s.run_task(goal))["task"]
        self.assertEqual(requests[0]["max_tokens"], _MAX_OUTPUT_TOKENS)
        return task, requests

    def route_replies(self):
        payload = encode([["app", "Notes", []], ["app", "TextEdit", [1]]], [])
        yield f"plan 1 {payload} :: open Notes\nnode 2 :: open Safari"
        yield "node 2 :: open TextEdit\n"
        yield 'say "Check"'

    async def check_route(self, *, interrupted=False):
        observed = []
        self.s.observe_task_plan = lambda task, plan, count: observed.append((task, plan))
        self.outcomes = [(verified("Foreground app verified"), [], app)
                         for app in ("com.apple.Notes", "com.apple.TextEdit")]
        task = (await self.s.run_task("Open Notes then open TextEdit then compare their contents"))["task"]
        self.assertEqual(task["status"], "failed" if interrupted else "handoff", task)
        targets = ["Notes"] if interrupted else ["Notes", "TextEdit"]
        self.assertEqual([c["args"]["target"] for c in self.commands], targets)
        record, plan = observed[-1]
        ids = [c["cmd_id"] for c in self.commands]
        self.assertEqual(len(set(ids)), len(targets))
        self.assertEqual([r.cmd_id for r in plan.results], ids)
        self.assertEqual([r["action"] for r in record.verified_prefix], ["open"] * len(targets))

    def local_stream(self, *, interrupt_node=False):
        calls = []
        replies = self.route_replies()

        def respond(request):
            calls.append(request.url.port)
            if len(calls) == 1:
                return httpx.Response(503)
            line = next(replies)
            if interrupt_node and line.startswith("node "):
                body = Body(delta(line), delta("open Safari\n"), httpx.ReadError("lost stream"))
            else:
                body = Body(delta(line[:3]), delta(line[3:]), DONE)
            return httpx.Response(200, stream=body)

        specs = [parse_provider_spec(route) for route in ("ollama:fixture", "lmstudio:backup")]
        self.s.router = ModelRouter(specs, budget=self.s.budget, transport=httpx.MockTransport(respond))
        return calls

    async def test_local_stream_after_pre_output_fallback(self):
        calls = self.local_stream()
        await self.check_route()
        self.assertEqual(calls, [11434, 1234, 11434, 11434])

    async def test_interrupted_node_keeps_first_receipt_without_fallback(self):
        calls = self.local_stream(interrupt_node=True)
        await self.check_route(interrupted=True)
        self.assertEqual(calls, [11434, 1234, 11434])

    async def test_subscription_batch_keeps_verified_prefix(self):
        if __package__:
            from .test_subscription_runtime import PRIMARY, SPECS, adapter
        else:
            from test_subscription_runtime import PRIMARY, SPECS, adapter

        host = adapter(PRIMARY)
        host.complete.side_effect = self.route_replies()
        self.s.router = ModelRouter(SPECS, budget=self.s.budget, subscription_allow_cloud=True)
        with patch("canopy_brain.subscription.make_adapter", return_value=host) as create:
            await self.check_route()
        self.assertEqual([c.args[0] for c in create.call_args_list], [PRIMARY] * 3)

    async def test_maximum_plan_through_streaming_router(self):
        self.outcomes = [(verified("Foreground app verified"), [], "com.apple.TextEdit")]
        task, requests = await self.stream_plan(delta('open "Text'), delta('Edit"'), DONE)
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open"])
        prompt = json.loads(requests[1]["messages"][-1]["content"])
        self.assertEqual(len(prompt["task_plan"]["steps"]), MAX_STEPS)

    async def test_token_cutoff_does_not_dispatch_valid_looking_tail(self):
        task, requests = await self.stream_plan(
            delta("open TextEdit"), event({"choices": [{"finish_reason": "length"}]}))
        self.assertEqual(task["status"], "failed", task)
        self.assertEqual(len(requests), 1)
        self.assertFalse(self.commands or self.permits)

    async def test_stop_during_structured_reply_discards_late_completion(self):
        late = asyncio.Event()
        stop = self.s.stop_all

        class LateCompletion(Body):
            async def __aiter__(self):
                async for packet in super().__aiter__():
                    yield packet
                asyncio.get_running_loop().call_soon(stop)
                try:
                    await asyncio.Event().wait()
                except asyncio.CancelledError:
                    late.set()
                    yield DONE

        with patch.object(self.s.permits, "issue", wraps=self.s.permits.issue) as issue:
            task, requests = await asyncio.wait_for(
                self.stream_plan(delta("open TextEdit\n"), body=LateCompletion), 2)
        self.assertTrue(late.is_set())
        self.assertEqual(task["status"], "stopped", task)
        self.assertEqual(len(requests), 1)
        issue.assert_not_called()
        self.assertFalse(self.commands or self.s.planner_producers)

    async def test_plain_head_dispatches_while_stream_is_open(self):
        self.outcomes = [(verified("Foreground app verified"), [], "com.apple.TextEdit")]
        task, requests = await asyncio.wait_for(
            self.stream_plan(delta("open TextEdit\n"), asyncio.Event(), structured=False), 2)
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual(len(requests), 2)
        self.assertEqual([c["kind"] for c in self.commands], ["open"])

    async def test_structured_lookahead_cannot_hide_token_cutoff(self):
        self.outcomes = [(verified("Foreground app verified"), [], "com.apple.TextEdit")]
        with patch.object(self.s.permits, "issue", wraps=self.s.permits.issue) as issue:
            task, requests = await self.stream_plan(
                delta("open TextEdit\nnode 2 :: ax_press #9\n"),
                event({"choices": [{"finish_reason": "length"}]}))
        issue.assert_not_called()
        self.assertFalse(self.commands or self.permits)
        self.assertEqual(task["status"], "failed", task)
        self.assertEqual(len(requests), 1)

    async def test_character_overflow_does_not_dispatch_partial_line(self):
        task, requests = await self.stream_plan(delta("open TextEdit"), delta(" " * _MAX_OUTPUT_CHARS))
        self.assertEqual(task["status"], "failed", task)
        self.assertEqual(len(requests), 1)
        self.assertFalse(self.commands or self.permits)

    async def test_retry_clears_refusal_with_or_without_node(self):
        for prefix in ("node 2 :: ", ""):
            for outcome in (sent(), verified()):
                with self.subTest(prefix=prefix, verified=outcome["verified"]):
                    self.setUp()
                    self.s.update_elements([button(1, "Saffron", "AXTab")])
                    task = await self.run_goal(
                        [f"plan 1 {encode(self.steps, self.bounds)} :: ax_press #1",
                         "node 2 :: ax_press #8", prefix + "ax_press #9", 'say "Check"'],
                        [(verified(), [button(8, "Jade", "AXTab")]),
                         (refused("Moved", retryable=True), [button(9, "Jade", "AXTab")]),
                         (outcome, [])], self.goal)
                    self.assertEqual(self.prompts[2]["task_plan"]["replan"], "not_sent")
                    self.assertIsNone(self.prompts[3]["task_plan"]["replan"])
                    self.assertEqual(len(self.commands), 3, task)
                    if prefix and not outcome["verified"]:
                        self.assertEqual(self.prompts[3]["task_plan"]["sent"], [2])

    async def test_plan_notifications_bracket_dispatch_and_clear_plain_actions(self):
        calls = []

        def observe(task, plan, count):
            calls.append((task, plan, count, len(self.commands), len(task.verified_prefix)))

        self.s.observe_task_plan = observe
        payload = encode([["app", "Notes", []], ["text", "Thursday", [1]]], [])
        task = await self.run_goal(
            [f"plan 1 {payload} :: open Notes", "ax_press #3", 'say "Check the result"'],
            [(verified("Foreground app verified"), [button(3, "Jade", "AXTab")], "com.apple.Notes"),
             (verified(), [])], 'open Notes then type "Thursday"')
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual([(count, dispatched) for _, _, count, dispatched, _ in calls],
                         [(0, 0), (1, 1), (1, 1), (2, 2)])
        self.assertTrue(all(row[0] is calls[0][0] for row in calls))
        self.assertEqual(calls[1][-1], 1)
        before, after, plain, cleared = [row[1] for row in calls]
        self.assertIs(before.steps, after.steps)
        self.assertEqual(after.results[0].cmd_id, self.commands[0]["cmd_id"])
        self.assertIsNone(plain)
        self.assertIsNone(cleared)

    async def test_plan_after_plain_command_uses_full_receipt_count(self):
        calls = []
        self.s.observe_task_plan = lambda task, plan, count: calls.append((plan, count))
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        payload = encode([["control", "Jade", []]], self.bounds)
        await self.run_goal(
            ["ax_press #1", f"plan 1 {payload} :: ax_press #2", 'say "Check the result"'],
            [(verified(), [button(2, "Jade", "AXTab")]), (verified(), [])], self.goal)
        self.assertEqual([(len(plan.results), count) for plan, count in calls], [(0, 1), (1, 2)])
        self.assertEqual(calls[-1][0].results[0].receipt, 2)

    async def test_optional_receiver_does_not_change_dispatch(self):
        self.s.observe_task_plan = None
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(self.steps, self.bounds)} :: ax_press #1", 'say "Check the result"'],
            [(verified(), [])], self.goal)
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(self.prompts[1]["task_plan"]["effects"], [[1, "control", 1]])

    async def test_verified_projection_prepares_only_prior_parameter_checks(self):
        payload = encode([["app", "Notes", []], ["app", "TextEdit", [1]]], [])
        with patch.object(registry, "validate_parameters", wraps=registry.validate_parameters) as check:
            task = await self.run_goal(
                [f"plan 1 {payload} :: open Notes", "node 2 :: open TextEdit", 'say "Check"'],
                [(verified("Foreground app verified"), [], app)
                 for app in ("com.apple.Notes", "com.apple.TextEdit")],
                "Check Notes then look at TextEdit")
        self.assertEqual(task["commands_verified"], 2)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "open"])
        self.assertEqual([c.args[1]["target"] for c in check.call_args_list], ["Notes", "TextEdit"])
        self.assertEqual(len(self.prompts), 3)
        self.assertEqual(self.prompts[1]["task_plan"]["registry_actions"], [[1, "open"]])
        self.assertEqual(self.prompts[2]["task_plan"]["registry_actions"], [[1, "open"], [2, "open"]])

    async def test_registry_uses_actual_id_and_drops_projection_after_plain_action(self):
        goal = "Check TextEdit and look for Jade"
        payload = encode([["app", "TextEdit", []], ["control", "Jade", [1]]], [])
        captured = []
        project = TaskPlan.project

        def record(plan, bindings, **options):
            projection = project(plan, bindings, **options)
            captured.append(projection)
            return projection

        with patch.object(TaskPlan, "project", record):
            task = await self.run_goal(
                [f"plan 1 {payload} :: open TextEdit", "ax_press #3", 'say "Check the result"'],
                [(verified("Foreground app verified"), [button(3, "Jade", "AXTab")], "com.apple.TextEdit"),
                 (verified(), [])], goal)
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual(len(captured), 1)
        step, = captured[0]
        self.assertEqual(step.cmd_id, self.commands[0]["cmd_id"])
        self.assertEqual((step.plan_revision, step.receipt), (1, 1))
        prompt = self.prompts[1]["task_plan"]
        self.assertEqual(prompt["registry_actions"], [[1, "open"]])
        self.assertNotIn(step.cmd_id, json.dumps(prompt))
        self.assertNotIn("parameters", prompt)
        self.assertNotIn("registry_actions", self.prompts[2]["task_plan"])

    async def test_fresh_refs_after_obstacle_and_independent_review(self):
        calls = []
        self.s.observe_task_plan = lambda task, plan, count: calls.append((plan, count))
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
        self.assertEqual([(p.plan_revision, count) for p, count in calls],
                         [(1, 0), (1, 1), (1, 1), (1, 1), (2, 1), (2, 2)])
        self.assertIs(calls[1][0], calls[2][0])
        self.assertEqual(calls[3][0].obstacle, Obstacle.REJECTED)
        self.assertEqual(self.prompts[1]["task_plan"]["ready"], [2])
        self.assertIn("task_plan", self.prompts[1]["untrusted_fields"])
        self.assertEqual(self.prompts[2]["task_plan"]["replan"], "not_sent")
        self.assertEqual(self.prompts[3]["task_plan"]["plan_revision"], 2)
        self.assertEqual(self.prompts[3]["task_plan"]["effects"], [[1, "control", 1], [2, "control", 2]])
        self.assertNotIn("task_plan", self.prompts[-1])

    async def test_invalid_advice_keeps_command_and_existing_checks(self):
        line = f"plan 2 {encode(self.steps, self.bounds)} :: ax_press #1"
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal([line, 'say "check"'], [(verified(), [])], self.goal)
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(len(self.commands), 1)
        self.assertNotIn("task_plan", self.prompts[1])

    def test_unmatched_metadata_and_batch_suffix_do_not_replace_command(self):
        for command in ['mail read Work Inbox "failed PR"', "canvas draw 80 100 100 125 230 240"]:
            turn = _LiveTurn(self.s, 0, self.goal)
            unsupported = encode([[command.split()[0], "Jade", []]], self.bounds)
            self.assertEqual(turn.parse(f"plan 1 {unsupported} :: {command}"), parse_command(command))
            self.assertIsNone(turn.plan)
            head = turn.batch_head([f"plan 1 {encode(self.steps, self.bounds)} :: {command}",
                                    "node 2 :: ax_press #9"])
            self.assertEqual(head, parse_command(command))
            self.assertIsNone(turn.node)

    def test_prefix_boundaries_and_scoped_rejection(self):
        goal = 'Type "A :: B" then open Notes'
        payload = encode([["text", "A :: B", []]], [])
        turn = _LiveTurn(self.s, 0, goal)
        line = f'plan 1 {payload} :: advance 1 type "A :: B"'
        self.assertEqual(turn.parse(line), parse_command('type "A :: B"'))
        self.assertEqual((turn.advance, turn.node), (1, 1))
        for bad in ['plan 1 [] type "A :: B"', 'node 1 type "A :: B"', 'plan 1 [ :: type "A"']:
            with self.assertRaises(CommandParseError):
                turn.parse(bad)
        turn.scoped = object()
        for prefixed in [line, 'node 1 :: type "A"']:
            with self.assertRaises(InterruptedPlannerReply):
                turn.parse(prefixed)

    async def test_sent_node_cannot_be_rewritten_to_replay_input(self):
        calls = []
        self.s.observe_task_plan = lambda task, plan, count: calls.append((plan, count))
        steps = [["control", "Next", []], ["control", "Archive", [1]]]
        initial = f"plan 1 {encode(steps, [])} :: ax_press #1"
        replay = f"plan 1 {encode([['control', 'Archive', []]], [])} :: ax_press #1"
        task = await self.run_goal([initial, replay, 'done "checked"'], [(sent(), [button()])],
                                   "Go to Next then inspect Archive")
        self.assertEqual(task["status"], "dispatched", task)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual([(bool(plan.sent), count) for plan, count in calls], [(False, 0), (True, 0)])
        self.assertEqual(self.prompts[-1]["task_plan"]["sent"], [1])
        self.assertEqual(self.prompts[-1]["task_plan"]["steps"], steps)

    async def test_optional_sign_in_still_allows_explicit_handoff(self):
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(self.steps, self.bounds)} :: ax_press #1", 'say "Please check this page"'],
            [(verified(), [button(2, "Iniciar sesión")])], self.goal)
        self.assertIsNone(self.prompts[1]["task_plan"]["replan"])
        self.assertEqual(task["status"], "handoff", task)

    async def test_secure_field_retains_goal_and_blocks_written_reply(self):
        self.s.local_only = True
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(self.steps, self.bounds)} :: ax_press #1", 'say "Please sign in yourself"'],
            [(verified(), [button(2, "", "AXTextField", secure=True)])], self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["replan"], "login")
        self.assertEqual(self.prompts[1]["goal"], self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["constraints"], self.bounds)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(task["status"], "blocked", task)
        self.assertEqual(task["summary"], "Pip withheld private text.")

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
        self.assertEqual(self.prompts[1]["task_plan"]["ready"], [])
        self.assertEqual(self.prompts[1]["task_plan"]["sent"], [1])
        self.assertIsNone(self.prompts[1]["task_plan"]["replan"])
        self.assertEqual(len(self.commands), 1)

    def test_optional_sign_in_does_not_trigger_or_override_replanning(self):
        plan = TaskPlan.parse(self.goal, encode(self.steps, self.bounds))
        self.s.update_elements([button(1, "Sign in"), button(2, "Search")])
        for local in (True, False):
            self.s.local_only = local
            for obstacle in (None, Obstacle.REVIEW, Obstacle.REJECTED):
                current = replace(plan, obstacle=obstacle)
                body = json.loads(describe(self.s, [], self.goal, plan=current))
                self.assertEqual(body["task_plan"]["replan"], obstacle)

    def test_secure_control_presence_stays_local(self):
        plan = TaskPlan.parse(self.goal, encode(self.steps, self.bounds))
        self.s.update_elements([button(2, "", "AXTextField", secure=True)])
        for local, expected in [(False, None), (True, "login")]:
            self.s.local_only = local
            body = json.loads(describe(self.s, [], self.goal, plan=plan))
            self.assertEqual(body["task_plan"]["replan"], expected)

    async def test_login_alternate_path_keeps_prior_receipt(self):
        self.s.local_only = True
        initial = [self.steps[0], ["observation", "Jade", [1]]]
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        task = await self.run_goal(
            [f"plan 1 {encode(initial, self.bounds)} :: ax_press #1",
             f"plan 2 {encode(self.steps, self.bounds)} :: ax_press #4", 'done "checked"', "complete"],
            [(verified(), [button(2, "", "AXTextField", secure=True), button(4, "Jade", "AXTab")]), (verified(), [])],
            self.goal)
        self.assertEqual(self.prompts[1]["task_plan"]["replan"], "login")
        self.assertEqual(self.prompts[2]["task_plan"]["effects"], [[1, "control", 1], [2, "control", 2]])
        self.assertEqual(self.prompts[2]["goal"], self.goal)
        self.assertEqual([c["element"] for c in self.commands], [1, 4])
        self.assertEqual(task["status"], "completed", task)

    async def test_stale_and_refused_revisions_never_replace_active_plan(self):
        calls = []
        self.s.observe_task_plan = lambda task, plan, count: calls.append((plan, count))
        initial = encode(self.steps, self.bounds)
        revised = encode([self.steps[0], ["control", "leave", [1]]], self.bounds)
        self.s.update_elements([button(1, "Saffron", "AXTab")])
        self.outcomes = [(verified(), [button(2, "Jade", "AXTab")]),
                         (refused("Moved", retryable=True), [button(4, "Jade", "AXTab")])]
        replies = iter([f"plan 1 {initial} :: ax_press #1", f"plan 2 {revised} :: ax_press #2",
                        f"plan 2 {revised} :: ax_press #3", 'say "Check current tab"'])

        async def plan(**params):
            self.prompts.append(json.loads(params["prompt"]))
            if len(self.prompts) == 2:
                self.s.update_elements([button(3, "Jade", "AXTab")])
            return "local:fixture", [next(replies)], 1.0

        self.s.router.stream_plan = plan
        task = (await self.s.run_task(self.goal))["task"]
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual([c["element"] for c in self.commands], [1, 3])
        self.assertEqual([(p.plan_revision, count) for p, count in calls],
                         [(1, 0), (1, 1), (2, 1), (1, 1)])
        self.assertEqual(calls[-1][0].obstacle, Obstacle.REJECTED)
        for prompt in self.prompts[1:]:
            self.assertEqual(prompt["task_plan"]["steps"], self.steps)
            self.assertEqual(prompt["task_plan"]["plan_revision"], 1)
        self.assertEqual(self.prompts[-1]["task_plan"]["replan"], "not_sent")


class RegistryProjectionTests(unittest.TestCase):
    def setUp(self):
        self.goal = "Open TextEdit, new document, type Sample, then open Finder, inspect and maximize"
        self.nodes = [["app", "TextEdit", []], ["document", "new document", [1]],
                      ["text", "Sample", [2]], ["app", "Finder", [3]],
                      ["observation", "inspect", [4]], ["window", "maximize", [5]]]
        self.plan = TaskPlan.parse(self.goal, encode(self.nodes, []))
        lines = ["open TextEdit", "new_document", 'type "Sample"', "open Finder",
                 "inspect Finder", "maximize Finder"]
        self.bindings = [(i, key, parse_command(line)) for i, (key, line)
                         in enumerate(zip("abcdef", lines), 1)]

    def observed(self, revision=None):
        plan, rows = self.plan, []
        for n, key, command in self.bindings:
            if n == revision:
                plan = plan.revise(encode(self.nodes, []))
            rows.append(dict(action=command.kind.value, evidence="synthetic readback",
                             evidence_source="ax_readback"))
            plan = plan.observe(n, rows, self.nodes[n - 1][1], cmd_id=key)
            yield plan, [(n, key, command)]

    def test_prepared_and_cold_traces_match_and_revision_rechecks_prefix(self):
        for revision, expected in [(None, 6), (4, 9)]:
            trace = list(self.observed(revision))
            cold = [plan.project(self.bindings[:n]) for n, (plan, _) in enumerate(trace, 1)]
            preparation, prefix = VerifiedPreparation(), ()
            with patch.object(registry, "validate_parameters", wraps=registry.validate_parameters) as check:
                for (plan, binding), full in zip(trace, cold):
                    prefix = plan.project(binding, prefix=prefix, preparation=preparation)
                    self.assertIsNotNone(prefix)
                    self.assertEqual(prefix, full)
                self.assertEqual(check.call_count, expected)

    def test_terminal_projection_leaves_no_prepared_contracts(self):
        prep = VerifiedPreparation()
        prefix = ()
        for plan, binding in self.observed():
            prefix = plan.project(binding, prefix=prefix, preparation=prep)
        self.assertEqual(len(prefix), 6)
        self.assertFalse(prep._prefix)
        self.assertFalse(prep._contracts)

    def test_final_open_rejects_replaced_prefix_target(self):
        # A second open has no active-app prerequisite that could mask a stale hit.
        self.nodes = [["app", "TextEdit", []], ["app", "Finder", [1]]]
        self.plan = TaskPlan.parse(self.goal, encode(self.nodes, []))
        self.bindings = [self.bindings[0], (2, "b", parse_command("open Finder"))]
        (first, one), (last, two) = self.observed()
        prep = VerifiedPreparation()
        prefix = first.project(one, preparation=prep)
        self.assertIsNotNone(last.project(two, prefix=prefix))
        invalid = replace(prefix[0], parameters=(("target", "unknown app"),))
        self.assertIsNone(last.project(two, prefix=(invalid,), preparation=prep))

    def test_preparation_cannot_validate_changed_inputs_or_bypass_composition(self):
        (first, one), (second, two), *_ = self.observed()
        prep = VerifiedPreparation()
        prefix = first.project(one, preparation=prep)
        invalid = replace(prefix[0], parameters=(("target", "unknown app"),))
        self.assertIsNone(second.project(two, prefix=(invalid,), preparation=prep))
        prefix = first.project(one, preparation=prep)
        changed = replace(second, results=(replace(second.results[0]), second.results[1]))
        with patch.object(registry, "validate_parameters", wraps=registry.validate_parameters) as check:
            self.assertIsNotNone(changed.project(two, prefix=prefix, preparation=prep))
            self.assertEqual(check.call_count, 2)
        prefix = first.project([(1, "a", parse_command("open Finder"))], preparation=prep)
        # Even an exact prefix hit must check new_document against the active app.
        self.assertIsNone(second.project(two, prefix=prefix, preparation=prep))
        self.assertIsNone(second.project(two, prefix=(replace(prefix[0], receipt=2),), preparation=prep))
        self.assertIsNone(first.mark_sent(2).project(two, prefix=prefix, preparation=prep))

    def test_six_step_projection_preserves_actual_receipt_and_revision(self):
        self.bindings[2][2].args["expect"] = "new_document"
        plan = self.plan
        receipts = []
        prefix = ()
        for n, key, command in self.bindings:
            if n == 4:
                plan = plan.revise(encode(self.nodes, []))
            tentative = plan.project(self.bindings)
            self.assertIsNone(tentative[n - 1].receipt)
            self.assertEqual(len(plan.results), n - 1)
            receipts.append(dict(action=command.kind.value, evidence=f"private readback {key}",
                                 evidence_source="ax_readback"))
            plan = plan.observe(n, receipts, self.nodes[n - 1][1], cmd_id=key)
            self.assertIsNone(plan.project([], prefix=tentative[:n]))
            prefix = plan.project([(n, key, command)], prefix=prefix)
            self.assertEqual(len(prefix), n)
        projection = plan.project(self.bindings)
        self.assertEqual(projection, prefix)
        self.assertEqual([s.cmd_id for s in projection], list("abcdef"))
        self.assertEqual([s.plan_revision for s in projection], [1, 1, 1, 2, 2, 2])
        self.assertEqual([s.receipt for s in projection], list(range(1, 7)))
        self.assertEqual([s.depends_on for s in projection], [(), ("a",), ("b",), ("c",), ("d",), ("e",)])
        self.assertEqual(len(validate_plan([s.as_step() for s in projection])), 6)
        self.assertEqual(projection[2].as_step()["parameters"], {"text": "Sample"})
        self.assertEqual(self.bindings[2][2].args["expect"], "new_document")
        self.assertNotIn("private readback", json.dumps(plan.context()))
        self.assertNotIn("Sample", repr(projection))
        self.assertIsNone(plan.project([*self.bindings[:-1], (6, "different", self.bindings[-1][2])]))

    def test_concrete_edits_preserve_literals_through_registry(self):
        for text in ("milk\neggs", "a\rb", "a\tb", "क्\u200cष", "क्\u200dष", "👩‍💻"):
            literal = text.replace("\n", r"\n")
            for verb, key in (("type", "text"), ("ax_set #42", "value")):
                with self.subTest(text=text, verb=verb):
                    command = parse_command(f'{verb} "{literal}"')
                    trace = self.bindings[:2] + [(3, "c", command)]
                    projection = self.plan.project(trace)
                    steps = [step.as_step() for step in projection]
                    self.assertEqual(steps[-1]["parameters"][key], text)
                    self.assertEqual(len(validate_plan(steps)), 3)
                    command.args[key] = "bad\u202e"
                    self.assertIsNone(self.plan.project(trace))
                    self.assertEqual(projection[-1].as_step()["parameters"][key], text)
        self.assertFalse(self.plan.results)

    def test_type_projection_checks_json_text_and_utf8_byte_limit(self):
        trace = self.bindings[:3]
        command = trace[-1][2]
        boundary = "旅a" * 1024
        command.args["text"] = boundary
        projection = self.plan.project(trace)
        self.assertEqual(projection[-1].as_step()["parameters"]["text"], boundary)

        for text in (json.loads(r'"\ud800"'), json.loads(r'"\udfff"'), boundary + "a"):
            with self.subTest(text=text):
                command.args["text"] = text
                self.assertIsNone(self.plan.project(trace))
        self.assertFalse(self.plan.results)

    def test_projection_rejects_missing_or_changed_dependencies(self):
        nodes = self.nodes[:2] + [["text", "Sample", [1]]]
        plan = TaskPlan.parse(self.goal, encode(nodes, []))
        self.assertIsNone(plan.project(self.bindings[:3]))
        plan = self.plan
        receipts = []
        for n, key, command in self.bindings[:3]:
            receipts.append(dict(action=command.kind.value, evidence="observed", evidence_source="ax_readback"))
            plan = plan.observe(n, receipts, self.nodes[n - 1][1], cmd_id=key)
        prefix = plan.project(self.bindings[:3])
        changed = (*prefix[:2], replace(prefix[2], depends_on=("a", "b")))
        self.assertIsNone(plan.project([], prefix=changed))

    def test_finder_activation_invalidates_textedit_focus(self):
        plan = TaskPlan.parse(self.goal, encode(self.nodes[:4] + [["text", "Sample", [2, 4]]], []))
        self.assertIsNone(plan.project(self.bindings[:4] + [(5, "e", parse_command('type "Sample"'))]))
        self.assertFalse(plan.results)

    def test_no_guessing_or_replaying_uncertain_work(self):
        first, second = self.bindings[:2]
        missing = parse_command("open TextEdit")
        missing.args.clear()
        for trace in [[second], [first, first], [first, (2, "a", second[2])], [(1, "", first[2])],
                      [(1, "a", missing)], [(1, "a", parse_command("open Unknown"))],
                      [(1, "a", parse_command("focus #2"))]]:
            self.assertIsNone(self.plan.project(trace))
        self.assertIsNone(self.plan.mark_sent(1).project(self.bindings))
        self.assertEqual(self.plan.mark_sent(1).ready, ())

    def test_unregistered_control_and_missing_element_ref_fall_back(self):
        nodes = [self.nodes[0], ["observation", "inspect", [1]], ["control", "Sample", [2]]]
        plan = TaskPlan.parse(self.goal, encode(nodes, []))
        prefix = [self.bindings[0], (2, "b", parse_command("inspect TextEdit"))]
        focus = parse_command("focus #42")
        bound = plan.project(prefix + [(3, "c", focus)])
        self.assertEqual(bound[-1].as_step()["parameters"], {"element_ref": 42})
        for command in [parse_command("ax_press #42"), replace(focus, element_ref=None)]:
            self.assertIsNone(plan.project(prefix + [(3, "c", command)]))

    def test_rejection_expires_on_progress_but_review_survives_sent_input(self):
        rejected = replace(self.plan, obstacle=Obstacle.REJECTED)
        self.assertIsNone(rejected.mark_sent(1).obstacle)
        self.assertIsNone(rejected.after_progress().obstacle)
        review = replace(self.plan, obstacle=Obstacle.REVIEW)
        self.assertEqual(review.mark_sent(1).obstacle, Obstacle.REVIEW)
