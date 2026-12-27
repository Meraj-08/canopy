"""Authenticated in-memory wire, real planner router and fake HTTP streams only."""
import asyncio
import json
from unittest import TestCase
from unittest.mock import AsyncMock, patch

import httpx

if __package__:
    from .test_edit_review import APP, ReviewFixture
else:
    from test_edit_review import APP, ReviewFixture

from canopy_brain.decider import DecisionConfig, DecisionEngine
from canopy_brain.protocol import make_owner_proof
from canopy_brain.providers import ModelRouter, ProviderSpec, SubscriptionPlannerAdapter, parse_provider_spec
from canopy_brain.subscription import SubscriptionError
from canopy_brain.recovery import run_live_plan
from canopy_brain.server import BrainSession, CanopyBrainServer, TaskRecord


def delta(text):
    payload = {"choices": [{"delta": {"content": text}}]}
    return f"data: {json.dumps(payload)}\n\n".encode()


class Body(httpx.AsyncByteStream):
    def __init__(self, chunks):
        self.chunks = chunks

    def __aiter__(self):
        return self.chunks

    async def aclose(self):
        await self.chunks.aclose()


class IncrementalFixture(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, capabilities=["task.started"])

    def provider(self, chunks):
        self.requests = []
        self.closed = asyncio.Event()

        async def body():
            try:
                async for chunk in chunks():
                    yield chunk
            finally:
                self.closed.set()

        async def respond(request):
            self.requests.append(json.loads(request.content))
            return httpx.Response(200, stream=Body(body()))

        # No key source, and no traffic can leave the mock transport.
        specs = [ProviderSpec("openai", name, "https://api.openai.com/v1")
                 for name in ("fixture", "must-not-replay")]
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {
            spec.full_name: (2.5, 10) for spec in specs
        }))
        self.session.router = ModelRouter(specs, budget=self.session.budget,
                                          transport=httpx.MockTransport(respond))

    async def start(self, chunks):
        self.provider(chunks)
        self.post("input.text.append", text="Work on the draft in the selected editor")
        await self.read("task.started")

    async def action(self, kind="focus"):
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], kind)
        self.assertEqual(action["permit"]["target_app"], APP)
        self.assertEqual(action["cmd_id"], action["permit"]["cmd_id"])
        self.assertTrue(action["action_proof"])
        return action["cmd_id"]

    def result(self, cmd_id):
        self.post("action.result", cmd_id=cmd_id, ok=True, verified=True,
                  evidence="Matched editor", dispatch_certainty="observed_effect")


class TestIncrementalExecution(IncrementalFixture):
    async def test_dispatch_before_eof_and_discard_speculation(self):
        release = asyncio.Event()
        waiting = asyncio.Event()
        suffix = asyncio.Event()
        checked = []
        decide = DecisionEngine.decide

        async def risk(engine, kind, context):
            answer = await decide(engine, kind, context)
            checked.append((context["line"], answer.answer, engine is self.session.decider))
            if answer.answer:
                suffix.set()
            return answer

        self.enterContext(patch.object(DecisionEngine, "decide", risk))

        async def chunks():
            if len(self.requests) > 1:
                yield delta('say "Check the new draft"\n')
                yield b"data: [DONE]\n\n"
                return
            yield delta("foc")
            yield delta("us #1\n")
            waiting.set()
            await release.wait()
            yield delta('type "send email"\n')
            await asyncio.Future()

        await self.start(chunks)
        cmd_id = await self.action()
        await asyncio.wait_for(waiting.wait(), 1)
        self.assertFalse(self.closed.is_set())
        release.set()
        await asyncio.wait_for(suffix.wait(), 1)
        self.assertIsNone(self.session.review)
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[dict(self.field, ref=7)])
        self.result(cmd_id)
        outcome = (await self.read("task.updated")).data
        self.assertTrue(self.closed.is_set())
        self.assertEqual(outcome["task"]["commands_verified"], 1)
        self.assertEqual(outcome["task"]["summary"], "Check the new draft")
        self.assertEqual(checked, [("focus #1", False, True), ('type "send email"', True, False)])
        self.assertEqual(len(self.requests), 2)
        prompt = json.loads(self.requests[-1]["messages"][-1]["content"])
        self.assertEqual(prompt["controls"][0]["ref"], 7)
        self.assertEqual(outcome["budget"], self.session.budget.report())

    async def test_action_timeout_closes_blocked_stream_and_never_replays(self):
        async def chunks():
            yield delta("focus #1\n")
            await asyncio.Future()

        self.session.desktop.timeout = .05
        await self.start(chunks)
        await self.action()
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["task"]["status"], "timeout")
        self.assertEqual(outcome["results"][0]["dispatch_certainty"], "possibly_sent")
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(self.closed.is_set())
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(outcome["budget"], self.session.budget.report())

    async def test_stop_cancels_provider_and_pending_command(self):
        async def chunks():
            yield delta("focus #1\n")
            await asyncio.Future()

        await self.start(chunks)
        await self.action()
        self.post("task.dismiss")
        await self.status("stopped")
        await asyncio.wait_for(self.closed.wait(), 1)
        self.assertIsNone(self.session.desktop.pending)
        self.assertEqual(len(self.requests), 1)
        self.assertGreater(self.session.budget.reserved_usd, 0)

    async def test_streamed_write_still_requires_exact_approval_and_correlated_ax(self):
        async def chunks():
            yield delta('ax_set #1 "edited"\n')
            await asyncio.Future()

        await self.start(chunks)
        request = (await self.read("confirm.request")).data
        self.assertNotIn("permit", request["command"])
        self.assertIsNone(self.session.desktop.pending)
        self.approve(request["review_id"])
        cmd_id = await self.action("ax_set")
        self.post("ax.elements", cmd_id="foreign", active_app=APP, elements=[self.field])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.result(cmd_id)
        await self.status("unverified")
        self.assertTrue(self.closed.is_set())
        self.assertEqual(len(self.requests), 1)

    async def test_partial_output_then_malformed_event_never_falls_back(self):
        async def chunks():
            yield delta("focus #1")
            yield b"data: {broken\n\n"

        await self.start(chunks)
        await self.status("failed")
        self.assertTrue(self.closed.is_set())
        self.assertEqual(len(self.requests), 1)
        self.assertGreater(self.session.budget.reserved_usd, 0)

    async def test_timeout_closes_partial_line_without_input(self):
        async def chunks():
            yield delta("focus #1")
            await asyncio.Future()

        self.provider(chunks)
        # Let the fixture's initial AX observation reach the session.
        await asyncio.sleep(0)
        outcome = await run_live_plan(self.session, TaskRecord("fixture", "test"), "test", {}, deadline=.05)
        self.assertEqual(outcome["task"]["status"], "timeout")
        self.assertTrue(self.closed.is_set())
        self.assertTrue(self.outgoing.empty())
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(outcome["budget"]["pending_reservations"], 1)
        self.assertEqual([entry["provider"] for entry in self.session.privacy.audit_log()], ["openai:fixture"])

    async def test_batch_only_provider_validates_entire_plan(self):
        self.session.router.stream_plan = AsyncMock(return_value=("local:test", ["focus #1", "bad"], 1))
        self.post("input.text.append", text="Find the draft in this window")
        await self.read("task.started")
        await self.status("parse_error")
        self.assertEqual(self.session.router.stream_plan.await_count, 3)

    async def start_switch(self, replies, *, invalidate=False):
        calls = []
        router = self.session.router
        owners = []
        specs = [parse_provider_spec(f"{vendor}:model") for vendor in ("codex-acp", "antigravity-acp")]

        async def switch():
            owners.append(asyncio.current_task())
            if not router.has_subscription:
                router.select_subscription(specs)
                if invalidate:
                    self.session.invalidate_observation()

        async def plan(adapter, *, before_prompt, **kwargs):
            before_prompt()
            calls.append(adapter.spec.vendor)
            if adapter.spec == specs[0]:
                raise SubscriptionError("quota_exhausted", "Unavailable")
            return replies.pop(0)

        router.before_planner_turn = switch
        self.enterContext(patch.object(SubscriptionPlannerAdapter, "plan", plan))
        self.post("input.text.append", text="Work on the draft in the editor")
        await self.read("task.started")
        return calls, owners

    async def test_switch_before_first_line_validates_full_subscription_batch(self):
        calls, _ = await self.start_switch(["focus #1\nfocus #1\nnot_a_command"] * 3)
        await self.status("parse_error")
        self.assertEqual(calls, ["codex-acp"] + ["antigravity-acp"] * 3)

    async def test_switch_preserves_quota_fallback_on_next_observation(self):
        calls, owners = await self.start_switch(["focus #1", 'say "Ready"'])
        cmd_id = await self.action()
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[self.field])
        self.result(cmd_id)
        await self.status("handoff")
        self.assertEqual(calls, ["codex-acp", "antigravity-acp", "antigravity-acp"])
        self.assertEqual(len(owners), 2)
        self.assertIs(owners[0], owners[1])

    async def test_switch_rechecks_observation_before_prompt(self):
        calls, _ = await self.start_switch(["focus #1"], invalidate=True)
        await self.status("failed")
        self.assertEqual(calls, [])

    async def test_lowercase_app_normalized_before_authorization(self):
        async def chunks():
            yield delta('open "safari"\n')
            await asyncio.Future()

        await self.start(chunks)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["args"]["target"], "Safari")
        self.post("task.dismiss")
        await self.status("stopped")

    def action_then_reply(self, line):
        async def chunks():
            if len(self.requests) == 1:
                yield delta(line + "\n")
                await asyncio.Future()  # Actions still start before EOF.
            else:
                yield delta('say "Ready"\n')
                yield b"data: [DONE]\n\n"
        return chunks

    async def assert_scope_transition(self, line, kind, evidence, window, *, expected="handoff"):
        tab = dict(self.field, role="AXTab", label="Appearance", value="false")
        self.post("ax.elements", active_app=APP, window_id=41, scope_id="1"*36, elements=[tab], screen_authorized=True,
                  sharing={"openai": {"text": True}})
        await self.start(self.action_then_reply(line))
        cmd_id = await self.action(kind)
        self.post("ax.elements", active_app=APP, window_id=window, scope_id="2"*36,
                  elements=[dict(tab, ref=2, value="true")], cmd_id=cmd_id)
        self.post("action.result", cmd_id=cmd_id, ok=True, verified=True, evidence=evidence,
                  dispatch_certainty="observed_effect")
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["task"]["status"], expected)
        self.assertEqual(outcome["task"]["commands_verified"], int(expected == "handoff"))
        self.assertEqual(len(self.requests), 2 if expected == "handoff" else 1)

    async def test_minimize_can_reveal_a_new_same_app_window(self):
        await self.assert_scope_transition('minimize "com.apple.TextEdit"', "minimize", "AX minimized state matched", 42)

    async def test_tab_selection_may_rotate_scope(self):
        await self.assert_scope_transition("ax_press #1", "ax_press", "AX tab selected", 41)

    async def test_tab_selection_cannot_change_window(self):
        await self.assert_scope_transition("ax_press #1", "ax_press", "AX tab selected", 42, expected="stale")

    async def test_minimize_cannot_change_window_without_native_proof(self):
        await self.assert_scope_transition('minimize "TextEdit"', "minimize", "Unknown", 42, expected="stale")

    async def test_producer_advances_during_check_but_neither_line_bypasses_risk(self):
        started, second = asyncio.Event(), asyncio.Event()
        decide = DecisionEngine.decide

        async def risk(engine, kind, context):
            if context["line"] == "focus #1":
                started.set()
                await second.wait()
                return await decide(engine, kind, {"line": "send email"})
            second.set()
            return await decide(engine, kind, context)

        async def chunks():
            yield delta("focus #1\n")
            await started.wait()
            yield delta("press cmd+a\n")
            await asyncio.Future()

        self.enterContext(patch.object(DecisionEngine, "decide", risk))
        await self.start(chunks)
        await self.status("blocked")
        self.assertTrue(second.is_set())
        self.assertTrue(self.closed.is_set())

    async def test_target_changed_while_risk_pending(self):
        async def chunks():
            yield delta("focus #1\n")
            await asyncio.Future()

        decide = self.session.decider.decide

        async def risk(*args):
            self.session.bound_window_id = 42
            return await decide(*args)

        self.session.decider.decide = risk
        await self.start(chunks)
        await self.status("stale")
        self.assertTrue(self.closed.is_set())

    async def test_correlated_result_from_different_window_cannot_seed_next_turn(self):
        async def chunks():
            if len(self.requests) > 1:
                yield delta('say "Wrong window"\n')
                return
            yield delta("focus #1\n")
            await asyncio.Future()

        scope = "11111111-1111-1111-1111-111111111111"
        self.post("ax.elements", active_app=APP, window_id=41, scope_id=scope, elements=[self.field])
        await self.start(chunks)
        cmd_id = await self.action()
        self.post("ax.elements", active_app=APP, window_id=42, scope_id=scope,
                  elements=[self.field], cmd_id=cmd_id)
        self.result(cmd_id)
        await self.status("stale")
        self.assertEqual(len(self.requests), 1)
        self.assertTrue(self.closed.is_set())

    async def check_ax_refresh(self, first, window, expected):
        self.post("ax.elements", active_app=APP, window_id=41, scope_id="1"*36, elements=[self.field])
        await self.start(self.action_then_reply(first))
        inspect = first.startswith("wait")
        cmd_id = await self.action("inspect" if inspect else "focus")
        self.post("ax.elements", active_app=APP, window_id=window, scope_id="1"*36, elements=[self.field],
                  media_requirement="ax_sufficient", cmd_id=cmd_id)
        self.post("action.result", cmd_id=cmd_id, ok=inspect, verified=inspect, retryable=not inspect,
                  dispatch_certainty="not_sent", evidence="Selected window inspected" if inspect else "")
        await self.status(expected)
        self.assertEqual(len(self.requests), 2 if expected == "handoff" else 1)

    async def test_wait_accepts_current_ax_window_identity(self):
        await self.check_ax_refresh("wait 50", 41, "handoff")

    async def test_retryable_rejection_accepts_current_ax_window_identity(self):
        await self.check_ax_refresh("focus #1", 41, "handoff")

    async def test_wait_refuses_missing_ax_window_identity(self):
        await self.check_ax_refresh("wait 50", None, "unverified")

    async def test_stop_during_risk_cancels_both_tasks(self):
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def risk(*args):
            try:
                started.set()
                await asyncio.Future()
            finally:
                cancelled.set()

        async def chunks():
            yield delta("focus #1\n")
            await asyncio.Future()

        self.session.decider.decide = risk
        await self.start(chunks)
        await asyncio.wait_for(started.wait(), 1)
        self.post("task.dismiss")
        await self.status("stopped")
        await asyncio.wait_for(cancelled.wait(), 1)
        await asyncio.wait_for(self.closed.wait(), 1)
        self.assertIsNone(self.session.desktop.pending)

    async def test_stream_error_after_dispatch_cannot_replay_or_replan(self):
        release = asyncio.Event()

        async def chunks():
            yield delta("focus #1\n")
            await release.wait()
            yield b"data: {broken\n\n"

        await self.start(chunks)
        cmd_id = await self.action()
        release.set()
        await asyncio.wait_for(self.closed.wait(), 1)
        self.post("ax.elements", cmd_id=cmd_id, active_app=APP, elements=[self.field])
        self.result(cmd_id)
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["task"]["status"], "failed")
        self.assertEqual(outcome["task"]["commands_dispatched"], 1)
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(outcome["budget"]["pending_reservations"], 1)

    async def test_direct_stop_wakes_blocked_reader_before_first_line(self):
        waiting = asyncio.Event()

        async def chunks():
            yield delta("fo")
            waiting.set()
            await asyncio.Future()

        self.provider(chunks)
        work = asyncio.create_task(self.session.run_task("Find the draft in this window"))
        await asyncio.wait_for(waiting.wait(), 1)
        self.session.stop_all()
        outcome = await asyncio.wait_for(work, 1)
        self.assertEqual(outcome["task"]["status"], "stopped")
        self.assertFalse(self.session.planner_producers)
        self.assertTrue(self.closed.is_set())
        self.assertTrue(self.outgoing.empty())


    async def test_failure_during_edit_review_never_issues_permit(self):
        release = asyncio.Event()

        async def chunks():
            yield delta('type "edited"\n')
            await release.wait()
            yield b"data: {broken\n\n"

        await self.start(chunks)
        request = (await self.read("confirm.request")).data
        release.set()
        await asyncio.wait_for(self.closed.wait(), 1)
        with patch.object(self.session.permits, "issue", wraps=self.session.permits.issue) as grants:
            self.approve(request["review_id"])
            await self.status("failed")
            grants.assert_not_called()
        self.assertEqual(len(self.requests), 1)


class DecisionFixture(IncrementalFixture):
    owner_token = "fixture-" * 5
    options = dict(IncrementalFixture.options, decider_allow_plan_age=True)

    async def setup_votes(self, *, stale=False, stall=False, barrier=False, suffix=False, line="focus #1",
                          batch=False):
        self.votes = {}
        self.age_started = asyncio.Event()
        self.risk_started = asyncio.Event()
        self.age_closed = asyncio.Event()
        self.release_age = asyncio.Event()

        async def respond(request):
            payload = json.loads(request.content)
            schema = payload["response_format"]["json_schema"]
            name = schema["name"]
            self.assertNotIn(name, self.votes)
            self.votes[name] = json.loads(payload["messages"][1]["content"])
            if name == "is_plan_stale":
                self.assertEqual(schema["schema"]["properties"]["answer"], {"type": "boolean"})
                self.age_started.set()
                try:
                    if barrier:
                        await self.risk_started.wait()
                    if stall:
                        await self.release_age.wait()
                finally:
                    self.age_closed.set()
                answer = stale
            else:
                self.assertEqual(name, "is_risky")
                self.risk_started.set()
                if barrier:
                    await self.age_started.wait()
                answer = "routine"
            content = json.dumps(dict(answer=answer, confidence=.99))
            return httpx.Response(200, json=dict(
                model="fixture", usage=dict(prompt_tokens=15, completion_tokens=5, total_tokens=20),
                choices=[dict(finish_reason="stop", message=dict(role="assistant", content=content))]))

        async def chunks():
            yield delta(line + "\n")
            if suffix:
                yield delta("focus #2\n")
            if line.startswith('say "'):
                yield b"data: [DONE]\n\n"
            else:
                await asyncio.Future()

        self.session.decider.transport = httpx.MockTransport(respond)
        if batch:
            self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", [line], 1))
            self.post("input.text.append", text="Work on the draft in the selected editor")
            await self.read("task.started")
        else:
            await self.start(chunks)

    def assert_no_decision_cost(self):
        self.assertEqual(self.votes, {})
        self.assertFalse(self.age_started.is_set())
        self.assertFalse(any(r.role == "decider" for r in self.session.budget.reservations))
        self.assertIsNone(self.session.desktop.pending)


class TestPlanAgeDisabled(DecisionFixture):
    server_options = dict(decider_backend=DecisionConfig("structured:vllm:fixture", allow_text=True))

    async def test_client_cannot_opt_in_and_risk_still_dispatches_before_eof(self):
        await self.setup_votes()
        await self.action()
        self.assertFalse(self.closed.is_set())
        self.assertEqual(set(self.votes), {"is_risky"})
        self.post("task.dismiss")
        await self.status("stopped")


class TestReviewDisabled(DecisionFixture):
    options = dict(DecisionFixture.options, confirmations=False)
    server_options = dict(decider_backend=DecisionConfig(
        "structured:vllm:fixture", allow_text=True, allow_plan_age=True, timeout_s=.4))

    async def test_mandatory_edit_cannot_spend_when_review_disabled(self):
        await self.setup_votes(line='type "draft"', stale=True)
        await self.status("confirm_required")
        self.assert_no_decision_cost()

    async def test_batch_edit_cannot_spend_when_review_disabled(self):
        await self.setup_votes(line='ax_set #1 "draft"', stale=True, batch=True)
        await self.status("confirm_required")
        self.assert_no_decision_cost()


class TestPlanAge(DecisionFixture):
    server_options = dict(decider_backend=DecisionConfig(
        "structured:vllm:fixture", allow_text=True, allow_plan_age=True, timeout_s=.4))

    async def test_parallel_yes_no_and_choice_release_first_action_before_eof(self):
        await self.setup_votes(barrier=True)
        await self.action()
        self.assertFalse(self.closed.is_set())
        self.assertEqual(self.votes["is_risky"], {"action": "focus", "element_label": "Draft"})
        age = self.votes["is_plan_stale"]
        self.assertEqual(set(age), {"plan_age_ms"})
        self.assertIs(type(age["plan_age_ms"]), int)
        self.assertLessEqual(0, age["plan_age_ms"])
        self.assertLessEqual(age["plan_age_ms"], 90_000)
        self.assertEqual([r.status for r in self.session.budget.reservations if r.role == "decider"],
                         ["settled", "settled"])
        self.post("task.dismiss")
        await self.status("stopped")

    async def test_yes_veto_cannot_replan_or_send_second_decision_for_suffix(self):
        await self.setup_votes(stale=True, suffix=True)
        await self.status("stale")
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(set(self.votes), {"is_risky", "is_plan_stale"})
        self.assertEqual(sum(r.role == "decider" for r in self.session.budget.reservations), 2)

    async def test_eligible_batch_head_still_requires_age_vote(self):
        await self.setup_votes(stale=True, barrier=True, batch=True)
        await self.status("stale")
        self.assertEqual(set(self.votes), {"is_risky", "is_plan_stale"})
        self.assertEqual(sum(r.role == "decider" for r in self.session.budget.reservations), 2)

    async def test_denied_action_spends_no_decision_budget(self):
        await self.setup_votes(line='select #1 "Large"', stale=True)
        await self.status("denied")
        self.assert_no_decision_cost()

    async def test_manual_only_control_spends_no_decision_budget(self):
        button = dict(self.field, role="AXButton", label="Delete", focused=False)
        self.post("ax.elements", active_app=APP, elements=[button])
        await self.setup_votes(line="click #1", stale=True)
        await self.status("blocked")
        self.assert_no_decision_cost()

    async def test_unreviewable_editor_cannot_request_age_vote(self):
        self.post("ax.elements", active_app=APP, elements=[dict(self.field, role="AXButton")])
        await self.setup_votes(line='ax_set #1 "draft"', stale=True)
        await self.status("blocked")
        self.assertNotIn("is_plan_stale", self.votes)
        self.assertEqual(sum(r.role == "decider" for r in self.session.budget.reservations),
                         int("is_risky" in self.votes))

    async def test_no_vote_cannot_replace_edit_review(self):
        await self.setup_votes(line='ax_set #1 "private draft"')
        request = (await self.read("confirm.request")).data
        self.assertIn("is_plan_stale", self.votes)
        self.assertNotIn("private draft", repr(self.votes))
        self.approve(request["review_id"], approved=False)
        await self.status("declined")

    async def test_target_rechecked_after_negative_vote(self):
        await self.setup_votes(stall=True)
        await asyncio.wait_for(self.age_started.wait(), 1)
        self.session.bound_window_id = 999
        self.release_age.set()
        await self.status("stale")

    async def test_stop_cancels_both_model_and_pending_age_check(self):
        await self.setup_votes(stall=True)
        await asyncio.wait_for(self.age_started.wait(), 1)
        self.post("task.dismiss")
        await self.status("stopped")
        await asyncio.wait_for(self.age_closed.wait(), 1)
        await asyncio.wait_for(self.closed.wait(), 1)
        self.assertTrue(any(r.role == "decider" and r.status == "failed_pending"
                            for r in self.session.budget.reservations))

    async def test_malformed_decision_fails_closed(self):
        await self.setup_votes(stale="false")
        await self.status("stale")
        self.assertTrue(self.closed.is_set())
        self.assertEqual(len(self.requests), 1)
        self.assertTrue(any(r.role == "decider" and r.status == "failed_pending"
                            for r in self.session.budget.reservations))

    async def test_timeout_fails_closed(self):
        await self.setup_votes(stall=True)
        await self.status("stale")
        self.assertTrue(self.age_closed.is_set())
        self.assertTrue(self.closed.is_set())

    async def test_shared_budget_blocks_extra_call(self):
        reserve = self.session.budget.reserve
        def limit(*args, **kwargs):
            reservation = reserve(*args, **kwargs)
            if reservation.role == "decider":
                self.session.budget.max_tokens = 1
            return reservation
        with patch.object(type(self.session.budget), "reserve", side_effect=limit):
            await self.setup_votes()
            await self.status("stale")
        self.assertEqual(set(self.votes), {"is_risky"})

    async def test_no_model_questions_for_written_reply(self):
        await self.setup_votes(line='say "Please check the editor"')
        await self.status("handoff")
        self.assertEqual(self.votes, {})


class TestLegacyStream(ReviewFixture):
    options = dict(mode="drive", drive_consent=True)

    async def test_batch_fallback_also_requires_correlated_observation(self):
        self.session.router.stream_plan = AsyncMock(return_value=("local:batch", ["focus #1"], 1))
        await self.assert_untagged_rejected()

    async def test_streamed_action_requires_correlated_observation_without_task_events(self):
        async def lines(**params):
            yield "test:fixture", "focus #1", 1
            await asyncio.Future()

        self.session.router.stream_plan_lines = lines
        await self.assert_untagged_rejected()

    async def assert_untagged_rejected(self):
        self.post("input.text.append", text="Find the draft field")
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app=APP, elements=[self.field])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Claimed")
        await self.status("unverified")


class TestVerifiedFollowup(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, capabilities=["task.started"])
    scope = "11111111-1111-1111-1111-111111111111"

    async def request_scroll(self, text, scope):
        self.post("ax.elements", active_app=APP, elements=[self.field], scope_id=scope)
        self.post("input.text.append", text=text)
        await self.read("task.started")

    async def verify_scroll(self, text, dy):
        await self.request_scroll(text, self.scope)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "scroll")
        self.assertEqual(action["args"]["dy"], dy)
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"],
                  scope_id=self.scope)
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="AX scroll changed", dispatch_certainty="observed_effect")
        await self.status("completed")
        await self.read("budget.update")

    async def test_repeat_only_within_verified_scope(self):
        await self.verify_scroll("scroll down a bit", -210)
        await self.verify_scroll("again", -210)
        await self.verify_scroll("a little more", -105)
        await self.request_scroll("again", "22222222-2222-2222-2222-222222222222")
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["route"], "instant")
        self.assertEqual(outcome["task"]["status"], "response")
        self.assertIn("scroll", outcome["task"]["summary"].lower())
        self.assertEqual(outcome["task"]["commands_dispatched"], 0)
        self.assertEqual(outcome["budget"]["calls"], 0)

    async def test_cached_window_id_cannot_authorize_repeat(self):
        self.post("ax.elements", active_app=APP, elements=[self.field], window_id=41)
        self.post("input.text.append", text="scroll down")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"], window_id=41)
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="AX scroll changed", dispatch_certainty="observed_effect")
        await self.status("completed")
        self.assertIsNotNone(self.session.scroll_memory.receipt)
        await self.read("budget.update")
        await self.request_scroll("again", None)
        await self.status("response")
        self.assertEqual(self.session.bound_window_id, 41)
        self.assertIsNone(self.session.observed_window_id)

    async def test_unobserved_scroll_cannot_seed_followup(self):
        await self.request_scroll("scroll up a bit", self.scope)
        action = (await self.read("action.execute")).data
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Claimed")
        await self.status("unverified")
        await self.read("budget.update")
        await self.request_scroll("again", self.scope)
        await self.status("response")


class TestDecisionSession(TestCase):
    def test_session_options_cannot_enable_model_and_server_settings_are_bound(self):
        baseline, _ = CanopyBrainServer()._create({"decider_backend": "structured:vllm:test"}, None)
        self.assertEqual(baseline.decider.backend, "local")
        config = DecisionConfig("structured:vllm:test", allow_text=True)
        token = "x" * 32
        server = CanopyBrainServer(decider_backend=config, owner_token=token)
        session, reply = server._create({"owner_nonce": "test", "owner_proof": make_owner_proof(token, "test")},
                                         AsyncMock())
        self.assertEqual(reply["route_digest"], session.route_digest())
        self.assertEqual(session.decider.config, config)
        self.assertIs(session.decider.budget, session.budget)
        self.assertIs(session.decider.privacy, session.privacy)
        self.assertIs(session.decider.egress, session.egress)
        self.assertNotEqual(session.route_digest(), baseline.route_digest())
        for invalid in (None, "short", " " * 32):
            with self.assertRaises(ValueError):
                CanopyBrainServer(decider_backend=config, owner_token=invalid)
        cloud = DecisionConfig("openai:gpt-6-luna", allow_text=True, allow_paid=True)
        with self.assertRaises(ValueError):
            BrainSession(decider_backend=cloud, local_only=True)
