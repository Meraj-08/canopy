"""Offline wire fixtures and safety boundaries. No network, real keys or desktop."""

import asyncio
import io
import json
import os
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import AsyncMock, patch

import httpx

from canopy_brain.cli import main
from canopy_brain.decider import DecisionConfig, DecisionEngine, DecisionKind as K, RiskChoice
from canopy_brain.egress import EgressPolicy
from canopy_brain.live import LiveSession, LiveState
from canopy_brain.providers import BudgetGuard

if __package__:
    from . import test_000_no_real_keys  # noqa: F401
else:
    import test_000_no_real_keys  # noqa: F401

CLOUD = DecisionConfig("openai:gpt-6-luna", allow_text=True, allow_paid=True)
STRUCTURED = DecisionConfig("structured:vllm:fixture/model", allow_text=True)
SPEECH = {"transcript": "Canopy open Notes"}
CLAIM = {"expect": "Notes", "actual": "Canopy opened Notes"}
# Share is now caught locally by Tier-1 risk rules, so use an ambiguous label to exercise Tier-2.
ACTION = {"line": "click #1", "element_label": "Export"}


def decisions(answer):
    return dict(model="gpt-6-luna", answers=[answer],
                usage=dict(input_tokens=42, output_tokens=0, total_tokens=42,
                           input_tokens_details=dict(cached_tokens=0, cache_write_tokens=0),
                           output_tokens_details=dict(reasoning_tokens=0)))


def predicate(name="verify_evidence", p=0.98):
    return decisions(dict(type="predicate", name=name, probability=p))


def choice(value="sensitive"):
    return decisions(dict(type="choice", name="is_risky", choice=value, confidence=0.93,
                          probabilities=[dict(value=v, probability=0.96 if v == value else 0.02)
                                         for v in ("routine", "sensitive", "uncertain")]))


def structured(content, **extra):
    message = dict(role="assistant", content=content, **extra)
    return dict(model="fixture/model", choices=[dict(finish_reason="stop", message=message)],
                usage=dict(prompt_tokens=70, completion_tokens=12, total_tokens=82))


class Decisions(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"OPENAI_API_KEY": "dummy-fixture"}, clear=True))
        self.requests = []
        self.response = predicate()
        self.budget = BudgetGuard()
        self.policy = EgressPolicy()

    def respond(self, request):
        self.requests.append(request)
        return httpx.Response(200, json=self.response)

    def engine(self, config=CLOUD, handler=None, sharing=lambda: True):
        return DecisionEngine(config, budget=self.budget, egress=self.policy, sharing=sharing,
                              transport=httpx.MockTransport(handler or self.respond))

    async def test_local_default_and_strong_local_results_do_not_send(self):
        with patch("canopy_brain.decision_adapters.os.getenv", side_effect=AssertionError):
            self.assertTrue((await self.engine(DecisionConfig()).decide(K.IS_FOR_ME, SPEECH)).answer)
            for kind, context, expected in (
                (K.IS_FOR_ME, {"transcript": "hey mom, open Notes"}, False),
                (K.IS_FOR_ME, {"transcript": "रुको"}, True),
                (K.IS_FOR_ME, {"transcript": b"Canopy"}, False),
                (K.IS_RISKY, {"line": "click #1", "element_label": "Delete"}, True),
                (K.IS_RISKY, {"line": ""}, True),
                (K.IS_PLAN_STALE, {"plan_revision": 1, "current_revision": 2}, True),
                (K.IS_PLAN_STALE, {"plan_frame_seq": "1"}, True),
                (K.IS_STEP_DONE, {"ok": "false", "evidence": "sent"}, False),
                (K.IS_STEP_DONE, {"ok": True}, False),
                (K.IS_STEP_DONE, {"ok": True, "expected": "saved", "observed_text": "error"}, False),
                (K.VERIFY_EVIDENCE, {"expect": "", "actual": "ok"}, False),
                (K.VERIFY_EVIDENCE, {"expect": "saved", "actual": "error"}, False),
            ):
                with self.subTest(kind=kind, context=context):
                    decision = await self.engine().decide(kind, context)
                    self.assertIs(decision.answer, expected)
                    self.assertEqual(decision.backend, "local")
        self.assertEqual(self.requests, [])
        self.assertEqual(self.budget.reservations, [])

    async def test_ga_predicate_sends_only_its_fields_and_veto(self):
        self.response = predicate(p=0.03)
        engine = self.engine()
        decision = await engine.decide(K.VERIFY_EVIDENCE, dict(**CLAIM, audio=b"raw", frame=b"jpeg",
                                                        api_key="fixture", route="other", extra="private"))
        self.assertFalse(decision.answer)
        self.assertEqual(decision.backend, CLOUD.backend)
        [request] = self.requests
        self.assertEqual((request.method, str(request.url)), ("POST", "https://api.openai.com/v1/decisions"))
        self.assertEqual(request.headers["Authorization"], "Bearer dummy-fixture")
        payload = json.loads(request.content)
        self.assertEqual(set(payload), {"model", "input", "questions"})
        self.assertEqual(payload["model"], "gpt-6-luna")
        self.assertEqual(json.loads(payload["input"]), {"expected": CLAIM["expect"], "observed": CLAIM["actual"]})
        [question] = payload["questions"]
        self.assertEqual(question, dict(type="predicate", name="verify_evidence",
                                        instructions="Does the observation establish the expected state, "
                                                     "without negation or contradiction?"))
        [reservation] = self.budget.reservations
        self.assertEqual((reservation.role, reservation.status, self.budget.input_tokens), ("decider", "settled", 42))
        [audit] = engine.privacy.audit_log()
        self.assertFalse(audit["frame_included"])
        self.assertNotIn("Notes", repr(audit))

    async def test_ga_pick_one_escalation_and_argument_omission(self):
        for value in RiskChoice:
            self.response = choice(value)
            decision = await self.engine().decide(K.IS_RISKY, dict(line='type "private draft"', element_label="Editor"))
            self.assertIs(decision.choice, value)
            self.assertIs(decision.answer, value != RiskChoice.ROUTINE)
            self.assertEqual(decision.backend, CLOUD.backend)
        payload = json.loads(self.requests[0].content)
        self.assertEqual(json.loads(payload["input"]), {"action": "type", "element_label": "Editor"})
        [q] = payload["questions"]
        self.assertEqual((q["type"], q["name"]), ("choice", "is_risky"))
        self.assertEqual([o["value"] for o in q["choices"]], list(RiskChoice))
        self.assertTrue(all(o["description"] for o in q["choices"]))

    async def test_plan_age_consent_bounds_and_hard_local_veto(self):
        enabled = DecisionConfig(CLOUD.backend, True, True, allow_plan_age=True)
        age = dict(plan_revision=4, current_revision=4, plan_age_ms=125)
        self.response = predicate("is_plan_stale", .01)
        self.assertTrue((await self.engine().decide(K.IS_PLAN_STALE, age)).answer)
        for override in (dict(current_revision=5), dict(plan_age_ms=-1), dict(plan_age_ms=90_001),
                         dict(plan_age_ms=True), dict(plan_age_ms=None)):
            self.assertTrue((await self.engine(enabled).decide(K.IS_PLAN_STALE, age | override)).answer)
        self.assertEqual(self.requests, [])
        result = await self.engine(enabled).decide(K.IS_PLAN_STALE, age | {"extra": "private"})
        self.assertFalse(result.answer)
        [request] = self.requests
        body = json.loads(request.content)
        self.assertEqual(json.loads(body["input"]), {"plan_age_ms": 125})
        self.assertEqual(body["questions"][0]["type"], "predicate")

    async def test_stale_projection_and_evidence_veto(self):
        self.response = predicate("is_plan_stale")
        decision = await self.engine().decide(K.IS_PLAN_STALE, dict(plan_app="Private", current_app="Private",
            plan_material_revision=123, current_material_revision=123, plan_frame_seq=1, current_frame_seq=6))
        self.assertTrue(decision.answer)
        self.assertEqual(decision.backend, CLOUD.backend)
        self.assertEqual(json.loads(json.loads(self.requests[0].content)["input"]),
                         dict(frame_drift=5, material_checked=True))
        for kind, context in ((K.IS_STEP_DONE, dict(ok=True, evidence="new document focused")),
                              (K.VERIFY_EVIDENCE, dict(expect="Saved", actual="Saved with errors"))):
            self.response = predicate(kind.value, 0.01)
            result = await self.engine().decide(kind, context)
            self.assertFalse(result.answer)
            self.assertEqual(result.backend, CLOUD.backend)

    async def test_structured_loopback_json_schema_no_credentials(self):
        self.policy.local_only_mode = True
        with patch("canopy_brain.decision_adapters.os.getenv", side_effect=AssertionError):
            for kind, context, answer in ((K.IS_RISKY, ACTION, "sensitive"), (K.VERIFY_EVIDENCE, CLAIM, False)):
                self.response = structured(json.dumps(dict(answer=answer, confidence=0.92)))
                decision = await self.engine(STRUCTURED).decide(kind, context)
                self.assertEqual(decision.backend, STRUCTURED.backend)
                self.assertEqual(decision.answer, kind == K.IS_RISKY)
                request = self.requests[-1]
                self.assertEqual(str(request.url), "http://127.0.0.1:8000/v1/chat/completions")
                self.assertNotIn("Authorization", request.headers)
                body = json.loads(request.content)
                self.assertFalse(body["stream"])
                self.assertEqual(body["response_format"]["type"], "json_schema")
                schema = body["response_format"]["json_schema"]["schema"]
                self.assertFalse(schema["additionalProperties"])
                self.assertEqual(schema["required"], ["answer", "confidence"])
                expected = {"type": "boolean"} if kind == K.VERIFY_EVIDENCE else {"type": "string", "enum": list(RiskChoice)}
                self.assertEqual(schema["properties"]["answer"], expected)
        self.assertEqual(self.budget.spent_usd, 0)
        self.assertEqual(self.budget.calls, 2)

    async def test_invalid_responses_cannot_authorize(self):
        invalid_choice = choice("routine")
        invalid_choice["answers"][0]["probabilities"].pop()
        for config, kind, context, response in (
            (CLOUD, K.IS_RISKY, ACTION, invalid_choice),
            (CLOUD, K.IS_RISKY, ACTION, choice("approve")),
            (CLOUD, K.IS_RISKY, ACTION, predicate("is_risky", 0.0)),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, predicate("wrong")),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, predicate(p=True)),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, predicate(p=1.01)),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, predicate(p=0.55)),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, decisions(dict(type="refusal", name="verify_evidence"))),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, dict(predicate(), usage={"input_tokens": True, "output_tokens": 0})),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, dict(predicate(), model="other")),
            (CLOUD, K.VERIFY_EVIDENCE, CLAIM, dict(predicate(), answers=predicate()["answers"] * 2)),
            (STRUCTURED, K.VERIFY_EVIDENCE, CLAIM, structured('{"answer":"true","confidence":1}')),
            (STRUCTURED, K.VERIFY_EVIDENCE, CLAIM, structured('{"answer":true,"confidence":NaN}')),
            (STRUCTURED, K.VERIFY_EVIDENCE, CLAIM, structured('{"answer":true,"confidence":1,"text":"go"}')),
            (STRUCTURED, K.VERIFY_EVIDENCE, CLAIM, structured('{"answer":false,"answer":true,"confidence":1}')),
            (STRUCTURED, K.VERIFY_EVIDENCE, CLAIM, structured('{"answer":true,"confidence":1}', tool_calls=[{}])),
            (STRUCTURED, K.IS_RISKY, ACTION, structured('{"answer":"approved","confidence":1}')),
        ):
            with self.subTest(response=response):
                self.response = response
                result = await self.engine(config).decide(kind, context)
                self.assertEqual(result.backend, "local")
                self.assertIs(result.answer, kind == K.IS_RISKY)

    async def test_private_or_unbounded_input_and_policy_block_before_credentials(self):
        with patch("canopy_brain.decision_adapters.os.getenv", side_effect=AssertionError):
            for text in ("password abc", "api_key=fixture", "sk-" + "a"*30, "OTP 123456", "a"*1100):
                result = await self.engine().decide(K.VERIFY_EVIDENCE, dict(expect="Notes", actual="Canopy opened Notes " + text))
                self.assertFalse(result.answer)
                self.assertNotIn(text, repr(result))
            self.policy.local_only_mode = True
            self.assertTrue((await self.engine().decide(K.IS_RISKY, ACTION)).answer)
        self.policy.local_only_mode = False
        del os.environ["OPENAI_API_KEY"]
        self.assertFalse((await self.engine().decide(K.VERIFY_EVIDENCE, CLAIM)).answer)
        self.assertEqual(self.requests, [])
        self.assertFalse(self.budget.reservations)

    async def test_budget_denial_and_uncertain_costs(self):
        for budget in (BudgetGuard(max_usd=0), BudgetGuard(max_tokens=50)):
            self.budget = budget
            decision = await self.engine().decide(K.IS_RISKY, ACTION)
            self.assertTrue(decision.answer)
            self.assertEqual(decision.reason, "decision_budget_exhausted")
        self.assertFalse(self.requests)
        self.budget = BudgetGuard()
        for response in (httpx.Response(302, headers={"Location": "https://other.invalid/"}),
                         httpx.Response(500), httpx.Response(200, content=b"x"*17000)):
            def bad(request):
                self.requests.append(request)
                return response
            self.assertTrue((await self.engine(handler=bad).decide(K.IS_RISKY, ACTION)).answer)
        self.assertEqual(len(self.requests), 3)
        self.assertEqual(self.budget.failed_attempts, 3)
        self.assertGreater(self.budget.reserved_usd, 0)

    async def test_deadline_and_stop_cancel_transport_without_retry(self):
        started = asyncio.Event()
        stopped = asyncio.Event()

        async def stall(request):
            started.set()
            try:
                await asyncio.Event().wait()
            finally:
                stopped.set()

        short = DecisionConfig(CLOUD.backend, True, True, 0.02)
        result = await self.engine(short, stall).decide(K.IS_RISKY, ACTION)
        self.assertTrue(result.answer)
        self.assertEqual(result.reason, "decision_timeout")
        self.assertTrue(stopped.is_set())
        started.clear()
        stopped.clear()
        task = asyncio.create_task(self.engine(handler=stall).decide(K.VERIFY_EVIDENCE, CLAIM))
        await asyncio.wait_for(started.wait(), 1)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertTrue(stopped.is_set())
        self.assertEqual(self.budget.failed_attempts, 2)
        self.assertTrue(all(r.status == "failed_pending" for r in self.budget.reservations))

    def slow_live(self, started, release):
        """Speech is judged on this Mac, so only a slowed local answer can arrive late."""
        engine = self.engine()
        decide = engine.decide

        async def slow(*args):
            result = await decide(*args)
            started.set()
            await release.wait()
            return result

        engine.decide = slow
        live = LiveSession(decider=engine)
        live.start()
        return live

    async def test_partial_supersedes_delayed_final_even_below_start_threshold(self):
        for original in ("open Notes", "Canopy find my travel plans"):
            started, release = asyncio.Event(), asyncio.Event()
            live = self.slow_live(started, release)
            task = asyncio.create_task(live.on_partial_transcript(original, is_final=True))
            await asyncio.wait_for(started.wait(), 1)
            await live.on_partial_transcript("open Safari")
            release.set()
            await task
            self.assertEqual(live.state, LiveState.LISTENING)
            self.assertFalse(any(e.kind == "early_action" or "handoff_to_planner" in e.data for e in live.events))

    async def test_late_positive_cannot_resume_stopped_live_session(self):
        started, release = asyncio.Event(), asyncio.Event()
        live = self.slow_live(started, release)
        task = asyncio.create_task(live.on_partial_transcript("open Notes", is_final=True))
        await asyncio.wait_for(started.wait(), 1)
        await live.on_partial_transcript("Stop", is_final=True)
        release.set()
        await task
        self.assertEqual(live.state, LiveState.STOPPED)
        self.assertEqual(self.requests, [])
        self.assertTrue(all(event.kind == "state" for event in live.events))

    async def test_speech_is_never_sent_to_a_checker(self):
        for config in (CLOUD, STRUCTURED):
            live = LiveSession(decider=self.engine(config))
            live.start()
            for text, final in (("Canopy find my", False), ("Canopy find my travel plans", True),
                                ("what is the weather today?", True), ("open Notes", True)):
                await live.on_partial_transcript(text, is_final=final)
            decision = await self.engine(config).decide(K.IS_FOR_ME, SPEECH)
            self.assertEqual((decision.answer, decision.backend), (True, "local"))
        self.assertEqual(self.requests, [])
        self.assertEqual(self.budget.reservations, [])

    async def test_choice_is_asked_again_right_before_sending(self):
        on, recorded = [True], []

        async def record(committed):
            recorded.append(committed)
            on[0] = False  # Turned off while the app counts the cost.

        self.budget.record_spend = record
        for sharing in (lambda: on[0], lambda: on[0], None):  # Then already off, then no choice at all.
            decision = await self.engine(sharing=sharing).decide(K.IS_RISKY, ACTION)
            self.assertEqual((decision.answer, decision.reason, decision.backend), (True, "sharing_off", "local"))
            self.assertEqual(len(recorded), 1)
        self.assertEqual(self.requests, [])
        self.assertEqual({r.status for r in self.budget.reservations}, {"released"})
        self.assertEqual((self.budget.reserved_usd, self.budget.calls), (0, 0))
        # A model on this Mac does not need a company choice.
        self.response = structured('{"answer":"routine","confidence":0.9}')
        await self.engine(STRUCTURED, sharing=lambda: False).decide(K.IS_RISKY, ACTION)
        self.assertEqual(len(self.requests), 1)

    async def test_typing_into_credential_labeled_field_escalates_locally(self):
        for label in ("Password", "पासवर्ड", "OTP", "ओटीपी", "UPI PIN"):
            with self.subTest(label=label):
                decision = await self.engine().decide(
                    K.IS_RISKY, {"line": "type 'hello'", "element_label": label}
                )
                self.assertTrue(decision.answer)
                self.assertEqual((decision.backend, decision.reason), ("local", "high_risk_pattern_detected"))
        self.assertEqual(self.requests, [])

    async def test_legacy_high_risk_terms_still_trigger_locally(self):
        for term in (
            "delete", "erase", "rm -rf /tmp/x", "send email", "send message",
            "transfer", "pay", "purchase", "wire", "submit order", "drop table",
        ):
            with self.subTest(term=term):
                click = await self.engine().decide(K.IS_RISKY, {"line": "click #1", "element_label": term})
                self.assertTrue(click.answer)
                self.assertEqual((click.backend, click.reason), ("local", "high_risk_pattern_detected"))
                typed = await self.engine().decide(K.IS_RISKY, {"line": f"type '{term}'", "element_label": "Draft"})
                self.assertTrue(typed.answer)
                self.assertEqual((typed.backend, typed.reason), ("local", "high_risk_pattern_detected"))
        self.assertEqual(self.requests, [])

    async def test_transport_cannot_suppress_caller_cancellation(self):
        started = asyncio.Event()

        async def stubborn(request):
            started.set()
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                return self.respond(request)

        task = asyncio.create_task(self.engine(handler=stubborn).decide(K.VERIFY_EVIDENCE, CLAIM))
        await asyncio.wait_for(started.wait(), 1)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertEqual(self.budget.failed_attempts, 1)


class DecisionCLI(unittest.TestCase):
    def test_explicit_route_digest(self):
        self.assertEqual(DecisionConfig().route_digest("base"), "base")
        self.assertNotEqual(CLOUD.route_digest("base"), STRUCTURED.route_digest("base"))
        self.assertNotEqual(CLOUD.route_digest("base"), CLOUD.route_digest("changed"))
        with self.assertRaises(ValueError):
            DecisionConfig(CLOUD.backend, allow_text=1, allow_paid=True)

    def test_plan_age_needs_separate_server_opt_in(self):
        with self.assertRaises(ValueError):
            DecisionConfig(allow_plan_age=True)
        opted = DecisionConfig(STRUCTURED.backend, allow_text=True, allow_plan_age=True)
        self.assertNotEqual(opted.route_digest("base"), STRUCTURED.route_digest("base"))
        with (patch.dict(os.environ, {"CANOPY_OWNER_TOKEN": "t"*32}, clear=True),
              patch("canopy_brain.cli.CanopyBrainServer") as server, redirect_stdout(io.StringIO())):
            server.return_value.serve_forever = AsyncMock()
            self.assertEqual(main(["serve", "--decider", STRUCTURED.backend, "--decider-allow-text",
                                   "--decider-allow-plan-age"]), 0)
            self.assertEqual(server.call_args.kwargs["decider_backend"], opted)

    def test_denied_config_before_run_or_serve(self):
        for cmd in (["serve"], ["run", "--text", "fixture"]):
            for args in (["--decider", CLOUD.backend], ["--decider", CLOUD.backend, "--decider-allow-text"],
                         ["--decider", CLOUD.backend, "--decider-allow-text", "--decider-allow-paid", "--local-only"],
                         ["--decider", "structured:vllm:http://invalid", "--decider-allow-text"],
                         ["--decider", STRUCTURED.backend], ["--decider-allow-paid"],
                         ["--decider-timeout", "nan"], ["--decider-timeout", "0"], ["--decider-timeout", "31"]):
                with (self.subTest(cmd=cmd, args=args), patch("canopy_brain.cli.BrainSession") as session,
                      patch("canopy_brain.cli.CanopyBrainServer") as server, redirect_stderr(io.StringIO())):
                    with self.assertRaises(SystemExit) as err:
                        main(cmd + args)
                    self.assertEqual(err.exception.code, 2)
                    session.assert_not_called()
                    server.assert_not_called()

    def test_opted_in_listener_requires_loopback_and_strong_owner(self):
        for config in (STRUCTURED, CLOUD):
            args = ["serve", "--decider", config.backend, "--decider-allow-text"]
            if config.allow_paid:
                args.append("--decider-allow-paid")
            for host, token in (("0.0.0.0", "t"*32), ("localhost", ""), ("127.0.0.1", "x"*31),
                                ("::1", "t"*16 + " " + "t"*16)):
                with (self.subTest(host=host, backend=config.backend),
                      patch.dict(os.environ, {"CANOPY_OWNER_TOKEN": token}, clear=True),
                      patch("canopy_brain.cli.CanopyBrainServer") as server, redirect_stderr(io.StringIO())):
                    with self.assertRaises(SystemExit) as err:
                        main([*args, "--host", host])
                    self.assertEqual(err.exception.code, 2)
                    server.assert_not_called()

    def test_config_passed_to_session_and_server(self):
        with (patch.dict(os.environ, {"CANOPY_OWNER_TOKEN": "t"*32}, clear=True),
              patch("canopy_brain.cli.BrainSession") as session, patch("canopy_brain.cli.CanopyBrainServer") as server,
              redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO())):
            session.return_value.run_task = AsyncMock(return_value={})
            server.return_value.serve_forever = AsyncMock()
            self.assertEqual(main(["run", "--text", "fixture"]), 0)
            self.assertEqual(session.call_args.kwargs["decider_backend"], DecisionConfig())
            self.assertEqual(main(["run", "--text", "fixture", "--decider", STRUCTURED.backend,
                                   "--decider-allow-text", "--local-only"]), 0)
            self.assertEqual(session.call_args.kwargs["decider_backend"], STRUCTURED)
            self.assertEqual(main(["serve", "--decider", CLOUD.backend, "--decider-allow-text",
                                   "--decider-allow-paid", "--decider-timeout", "3"]), 0)
            self.assertEqual(server.call_args.kwargs["decider_backend"], DecisionConfig(CLOUD.backend, True, True, 3))
