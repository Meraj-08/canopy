"""Subscription routing with synthetic provider and desktop boundaries."""
import asyncio
import io
import json
import random
import sys
import tempfile
import uuid
import unittest
from contextlib import redirect_stdout
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock, patch

from canopy_brain.cli import main
from canopy_brain import subscription_antigravity, subscription_codex, subscription_grok
from canopy_brain.egress.policy import EgressViolation
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, make_owner_proof
from canopy_brain.provider_routes import AcpSession, Billing, Capability, Identity, ModelOffer, RouteEvidence
from canopy_brain.providers import ImageRouteError, ModelRouter, PriceUnknownError, parse_provider_spec
from canopy_brain.server import BrainSession, CanopyBrainServer
from canopy_brain.subscription import SubscriptionError, bridge, open_adapter
from canopy_brain.subscription_isolation import async_provider_lock, ensure_provider_profile

PRIMARY = "codex-acp"
SECONDARY = "antigravity-acp"
SPECS = [parse_provider_spec(f"{route}:model") for route in (PRIMARY, SECONDARY)]


def adapter(route, **changes):
    evidence = RouteEvidence(
        route, (ModelOffer("model", frozenset({Capability.TEXT}), exact_model=True),),
        available=True, identity=Identity.SUBSCRIPTION, billing=Billing.INCLUDED,
        quota_available=True, no_paid_fallback=True, exact_routing=True,
        acp_session=AcpSession("session", "model", frozenset({"model"}), "model"),
    )
    mock = AsyncMock()
    mock.discover.return_value = replace(evidence, **changes)
    mock.complete.return_value = 'answer "ready"'
    return mock


class SubscriptionRuntime(unittest.IsolatedAsyncioTestCase):
    async def test_opt_in_and_privacy_precede_provider_discovery(self):
        for flags in ({}, {"subscription_allow_cloud": True, "local_only": True}):
            with self.subTest(flags=flags), patch("canopy_brain.subscription.make_adapter") as create:
                with self.assertRaises(EgressViolation):
                    await ModelRouter(SPECS, **flags).stream_plan(prompt="private")
                create.assert_not_called()
        with self.assertRaises(ValueError):
            ModelRouter([*SPECS, parse_provider_spec("openai:gpt")])
        with self.assertRaises(ValueError):
            CanopyBrainServer(providers=SPECS)
        with self.assertRaisesRegex(ValueError, "loopback"):
            CanopyBrainServer(providers=SPECS, host="0.0.0.0", owner_token="t" * 32)

    async def test_only_structured_future_seconds_survive_exhausted_quota(self):
        future = 2_000_000_000
        for quota, raw, expected in (
            (False, future, future), (None, future, None), (False, None, None),
            (False, True, None), (False, str(future), None), (False, future * 1000, None),
            (False, float("nan"), None), (False, future - 1, None), (False, -1, None),
        ):
            primary = adapter(PRIMARY, quota_available=quota, reset_at=raw)
            router = ModelRouter(SPECS[:1], subscription_allow_cloud=True)
            with self.subTest(quota=quota, raw=raw), patch(
                "canopy_brain.subscription.make_adapter", return_value=primary
            ), patch("canopy_brain.subscription.time.time", return_value=future - 1):
                with self.assertRaises(SubscriptionError) as caught:
                    await router.stream_plan(prompt="goal")
                self.assertEqual(caught.exception.code, "quota_unknown" if quota is None else "quota_exhausted")
                self.assertEqual(caught.exception.reset_at, expected)
                self.assertNotIn(str(future), str(caught.exception))
                primary.complete.assert_not_awaited()
        self.assertIsNone(SubscriptionError("quota_exhausted", "reset at 2000000000").reset_at)
        self.assertIsNone(SubscriptionError("auth_required", "Sign in", reset_at=future).reset_at)

    async def test_only_explicit_fallback_on_known_quota_exhaustion(self):
        for opt_in, quota, safe, expected in (
            (False, False, True, "quota_exhausted"),
            (True, None, True, "quota_unknown"),
            (True, False, False, "billing_unverified"),
            (True, False, True, None),
        ):
            first = adapter(PRIMARY, quota_available=quota, no_paid_fallback=safe)
            second = adapter(SECONDARY)
            router = ModelRouter(SPECS, subscription_allow_cloud=True, subscription_allow_fallback=opt_in)
            with self.subTest(expected=expected), patch(
                "canopy_brain.subscription.make_adapter", side_effect={PRIMARY: first, SECONDARY: second}.__getitem__
            ):
                if expected:
                    with self.assertRaises(SubscriptionError) as caught:
                        await router.stream_plan(prompt="goal")
                    self.assertEqual(caught.exception.code, expected)
                    second.discover.assert_not_awaited()
                else:
                    self.assertEqual((await router.stream_plan(prompt="goal"))[0], f"{SECONDARY}:model")
                    second.complete.assert_awaited_once()
                first.complete.assert_not_awaited()
                first.aclose.assert_awaited_once()
                self.assertEqual(router.budget.report()["spent_usd"], 0.0)
                self.assertEqual(router.budget.report()["cost_basis"], "included in your plan")

    async def test_agreed_plan_continues_for_twenty_prompts_until_quota_exhaustion(self):
        primary = adapter(PRIMARY, no_paid_fallback=False, provider_managed_eligible=True)
        router = ModelRouter(SPECS[:1], subscription_allow_cloud=True, subscription_provider_billing=PRIMARY)
        self.assertEqual(router.budget.report()["cost_basis"], "plan, extra charges possible")
        with patch("canopy_brain.subscription.make_adapter", return_value=primary), router.task_scope():
            for i in range(20):
                await router.stream_plan(prompt=f"step {i}")
            self.assertEqual(router.budget.report()["cost_basis"], "plan, extra charges possible")
            self.assertEqual(router.budget.provider_managed_attempts, 20)
            self.assertFalse(router.budget.price_unknown)
            primary.discover.return_value = replace(primary.discover.return_value, quota_available=False)
            with self.assertRaises(SubscriptionError) as caught:
                await router.stream_plan(prompt="over quota")
            self.assertEqual(caught.exception.code, "quota_exhausted")
        self.assertEqual(primary.complete.await_count, 20)
        self.assertTrue(all(call.kwargs["allow_provider_managed_billing"] for call in primary.complete.await_args_list))

    async def test_unknown_api_price_does_not_disable_agreed_plan(self):
        primary = adapter(PRIMARY, no_paid_fallback=False, provider_managed_eligible=True)
        router = ModelRouter(SPECS[:1], subscription_allow_cloud=True, subscription_provider_billing=PRIMARY)
        with self.assertRaises(PriceUnknownError):
            router.budget.reserve("openai", 20, 20, model="unpriced")
        with patch("canopy_brain.subscription.make_adapter", return_value=primary):
            await router.stream_plan(prompt="continue")
        primary.complete.assert_awaited_once()
        self.assertEqual(router.budget.report()["cost_basis"], "plan, extra charges possible")
        with self.assertRaises(PriceUnknownError):
            router.budget.reserve("openai", 20, 20, model="gpt-6-luna")

    async def test_managed_consent_applies_only_to_the_manual_primary(self):
        for quota in (True, False):
            primary = adapter(PRIMARY, quota_available=quota, no_paid_fallback=False,
                              provider_managed_eligible=True)
            secondary = adapter(SECONDARY, no_paid_fallback=False, provider_managed_eligible=True)
            primary.complete.side_effect = SubscriptionError("quota_exhausted", "Included quota exhausted")
            router = ModelRouter(SPECS, subscription_allow_cloud=True, subscription_allow_fallback=True,
                                 subscription_provider_billing=PRIMARY)
            with patch("canopy_brain.subscription.make_adapter", side_effect=[primary, secondary]):
                with self.assertRaises(SubscriptionError) as caught:
                    await router.stream_plan(prompt="goal")
            self.assertEqual(caught.exception.code, "billing_unverified")
            secondary.complete.assert_not_awaited()
            if quota:
                self.assertIs(primary.complete.await_args.kwargs["allow_provider_managed_billing"], True)
                self.assertEqual(router.budget.report()["provider_managed_attempts"], 1)
            else:
                primary.complete.assert_not_awaited()

    async def test_quota_fallback_is_sticky_only_within_each_task(self):
        exhausted = adapter(PRIMARY, quota_available=False)
        first = adapter(PRIMARY)
        second = adapter(SECONDARY)
        router = ModelRouter(SPECS, subscription_allow_cloud=True, subscription_allow_fallback=True)
        with patch("canopy_brain.subscription.make_adapter", side_effect=[exhausted, second, second, first]):
            with router.task_scope():
                self.assertEqual((await router.stream_plan(prompt="start"))[0], f"{SECONDARY}:model")
                self.assertEqual((await router.stream_plan(prompt="resume"))[0], f"{SECONDARY}:model")
            with router.task_scope():
                self.assertEqual((await router.stream_plan(prompt="new task"))[0], f"{PRIMARY}:model")

    async def test_text_only_subscription_rejects_image_before_submission(self):
        primary = adapter(PRIMARY)
        with patch("canopy_brain.subscription.make_adapter", return_value=primary) as create:
            router = ModelRouter(SPECS, subscription_allow_cloud=True, subscription_allow_fallback=True)
            with self.assertRaisesRegex(ImageRouteError, "image-capable"):
                await router.stream_plan(prompt="Describe this window", frame_jpeg=b"\xff\xd8fixture")
        create.assert_called_once()
        primary.complete.assert_not_awaited()
        self.assertEqual(router.budget.reserved_tokens, 0)

    async def test_observation_change_during_discovery_never_sends_prompt(self):
        first = adapter(PRIMARY)
        second = adapter(SECONDARY)
        revision = 0

        async def discover():
            nonlocal revision
            revision += 1
            return first.discover.return_value

        first.discover.side_effect = discover
        router = ModelRouter(
            SPECS, subscription_allow_cloud=True, subscription_allow_fallback=True,
            subscription_snapshot=lambda: revision,
        )
        with patch("canopy_brain.subscription.make_adapter", side_effect=[first, second]):
            with self.assertRaises(EgressViolation):
                await router.stream_plan(prompt="private")
        first.complete.assert_not_awaited()
        second.discover.assert_not_awaited()

    async def test_stop_or_takeover_during_100_discoveries_sends_nothing_and_leaves_no_process(self):
        chance = random.Random(122)
        children, prompts = [], []

        class Adapter:
            async def discover(self):
                self.child = await asyncio.create_subprocess_exec(sys.executable, "-c", "input()",
                                                                  stdin=asyncio.subprocess.PIPE)
                children.append(self.child)
                started.set()
                await asyncio.sleep(chance.uniform(0, 0.004))
                return adapter(PRIMARY).discover.return_value

            async def complete(self, **_):
                prompts.append(1)
                return 'answer "sent"'

            async def aclose(self):
                if self.child.returncode is None:
                    self.child.kill()
                await self.child.wait()

        for turn in range(100):
            revision, started = 0, asyncio.Event()
            router = ModelRouter(SPECS[:1], subscription_allow_cloud=True, subscription_snapshot=lambda: revision)
            with patch("canopy_brain.subscription.make_adapter", side_effect=lambda _: Adapter()):
                task = asyncio.create_task(router.stream_plan(prompt="private"))
                await started.wait()
                # A takeover, capture hold or window change moves the snapshot. Stop also cancels the task.
                revision += 1
                if turn % 2:
                    await asyncio.sleep(chance.uniform(0, 0.004))
                    task.cancel()
                with self.assertRaises((EgressViolation, asyncio.CancelledError)):
                    await task
        self.assertEqual(prompts, [])
        self.assertEqual(len(children), 100)
        self.assertTrue(all(child.returncode is not None for child in children))

    async def test_stop_during_cleanup_still_finishes_the_cleanup(self):
        closing, release, closed = asyncio.Event(), asyncio.Event(), []
        mock = adapter(PRIMARY)

        async def aclose():
            closing.set()
            await release.wait()
            closed.append(1)

        mock.aclose.side_effect = aclose

        async def use():
            async with open_adapter(PRIMARY):
                pass

        with patch("canopy_brain.subscription.make_adapter", return_value=mock):
            task = asyncio.create_task(use())
            await closing.wait()
            for _ in range(2):
                task.cancel()
                await asyncio.sleep(0)
            self.assertFalse(task.done())
            release.set()
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertEqual(closed, [1])

    async def test_sign_out_runs_only_the_providers_own_hook(self):
        for module in (subscription_antigravity, subscription_codex, subscription_grok):
            if not hasattr(module, "logout"):
                report, status = await bridge("logout", {
                    subscription_antigravity: SECONDARY, subscription_codex: PRIMARY, subscription_grok: "grok-acp",
                }[module], allow_cloud=True)
                self.assertEqual((report["code"], status), ("unsupported", 1))
        hook = AsyncMock()
        with patch.object(subscription_codex, "logout", hook, create=True):
            report, status = await bridge("logout", PRIMARY, allow_cloud=True)
            self.assertEqual((report["code"], report["route_id"], status), ("signed_out", PRIMARY, 0))
            self.assertNotIn("OPENAI_API_KEY", hook.await_args.kwargs["env"])
            self.assertEqual((await bridge("logout", PRIMARY, allow_cloud=False))[0]["code"], "cloud_consent_required")
            hook.assert_awaited_once()
            hook.side_effect = RuntimeError("/Users/me/.codex token")
            report, status = await bridge("logout", PRIMARY, allow_cloud=True)
            self.assertEqual((report["code"], status), ("unavailable", 1))
            self.assertNotIn("token", json.dumps(report))
        self.assertEqual((await bridge("logout", "claude-code", allow_cloud=True))[1], 1)

    async def test_a_status_check_waits_for_the_running_turn(self):
        with tempfile.TemporaryDirectory() as folder:
            profile = ensure_provider_profile(PRIMARY, base_dir=Path(folder) / "Canopy")
            active, order = 0, []

            async def use(name):
                nonlocal active
                async with async_provider_lock(profile, timeout_s=5):
                    active += 1
                    self.assertEqual(active, 1)
                    await asyncio.sleep(0.01)
                    order.append(name)
                    active -= 1

            await asyncio.gather(*(use(name) for name in ("turn", "status", "reply check")))
            self.assertEqual(sorted(order), ["reply check", "status", "turn"])

    async def test_drive_will_not_publish_a_reply_from_a_mixed_batch(self):
        for line in ('answer "Ready"\nclick #1', 'say "Ready"\nmalformed'):
            with self.subTest(line=line):
                primary = adapter(PRIMARY)
                primary.complete.return_value = line
                session = BrainSession(providers=SPECS[:1], mode=ExecutionMode.DRIVE,
                                       drive_consent=True, subscription_allow_cloud=True)
                session.active_app = "example.editor"
                session.update_elements([AXElement(1, "AXButton", "Next", (1, 2, 3, 4))])
                session.desktop = AsyncMock()
                with patch("canopy_brain.subscription.make_adapter", return_value=primary):
                    result = await session.run_task("Explain the current document")
                primary.complete.assert_awaited_once()
                session.desktop.execute.assert_not_awaited()
                self.assertEqual(result["task"]["status"], "failed")
                self.assertNotIn("Ready", result["task"]["summary"])

    async def test_switch_keeps_verified_context_and_prevents_replay(self):
        first = adapter(PRIMARY)
        second = adapter(SECONDARY)
        first.complete.side_effect = [
            "focus #1", SubscriptionError("quota_exhausted", "Included quota exhausted.")
        ]
        second.complete.return_value = "focus #1"
        session = BrainSession(
            providers=SPECS, mode=ExecutionMode.DRIVE, drive_consent=True,
            subscription_allow_cloud=True, subscription_allow_fallback=True,
        )
        session.active_app = "com.apple.TextEdit"
        session.update_elements([AXElement(1, "AXTextField", "Search", (1, 2, 3, 4))])
        session.desktop = AsyncMock()

        async def execute(command, permit):
            session.update_elements([AXElement(1, "AXTextField", "Search", (1, 2, 3, 4), focused=True)])
            return {"ok": True, "status": "verified", "evidence": "Search field focused"}

        session.desktop.execute.side_effect = execute
        with patch("canopy_brain.subscription.make_adapter", side_effect=[first, first, second]):
            result = await session.run_task("Focus the search field")
        session.desktop.execute.assert_awaited_once()
        self.assertEqual(result["task"]["commands_verified"], 1)
        self.assertIn("Repeated action", result["task"]["summary"])
        fallback = second.complete.await_args.kwargs
        self.assertEqual(fallback["user"], first.complete.await_args.kwargs["user"])
        feedback = json.loads(fallback["user"])["feedback"]
        self.assertEqual((feedback[0]["action"], feedback[0]["status"]), ("focus", "verified"))
        self.assertEqual([row["provider"] for row in session.privacy.audit_log()],
                         [f"{PRIMARY}:model", f"{PRIMARY}:model", f"{SECONDARY}:model"])

    async def test_bridge_reports_models_and_unknown_billing_separately(self):
        first = adapter(PRIMARY, quota_available=None, no_paid_fallback=False)
        with patch("canopy_brain.subscription.make_adapter", return_value=first):
            blocked, result = await bridge("models", PRIMARY, allow_cloud=False)
            self.assertEqual((blocked["code"], result), ("cloud_consent_required", 1))
            first.discover.assert_not_awaited()
            models, result = await bridge("models", PRIMARY, allow_cloud=True)
            self.assertEqual((models["schema_version"], result), (1, 0))
            self.assertEqual(models["models"], [{"id": "model", "capabilities": ["text"]}])
            status, result = await bridge("status", PRIMARY, allow_cloud=True)
            self.assertEqual((status["code"], result), ("billing_unverified", 1))
            self.assertIsNone(status["quota_available"])
            self.assertIs(status["no_paid_fallback"], False)


    async def test_wire_switch_queues_during_work_and_changes_only_at_planner_boundary(self):
        token = "t" * 32
        nonce = "fixture"
        request_id = str(uuid.uuid4())
        server = CanopyBrainServer(owner_token=token)
        received = asyncio.Queue()
        sent = asyncio.Queue()
        waiting = asyncio.Event()
        release = asyncio.Event()
        sub = adapter(SECONDARY, no_paid_fallback=False, provider_managed_eligible=True)

        class Socket:
            async def __aiter__(self):
                while (message := await received.get()) is not None:
                    yield message

            async def send(self, wire):
                sent.put_nowait(Envelope.from_json(wire))

        def submit(kind, session=None, **data):
            received.put_nowait(Envelope(kind, data, session=session).to_json())

        async def read(kind):
            event = await asyncio.wait_for(sent.get(), 2)
            self.assertEqual(event.type, kind)
            return event

        async def run_task(session, text):
            waiting.set()
            await release.wait()
            with session.router.task_scope():
                provider, _, _ = await session.router.stream_plan(prompt=text)
            self.assertIs(session.router.budget, session.budget)
            return {"task": {"status": "completed", "provider": provider}}

        with patch.object(BrainSession, "run_task", new=run_task), patch(
            "canopy_brain.subscription.make_adapter", return_value=sub
        ) as create:
            connection = asyncio.create_task(server.handle_connection(Socket()))
            try:
                submit("session.create", owner_nonce=nonce, owner_proof=make_owner_proof(token, nonce),
                       capabilities=["planner.model.switch", "task.started"])
                created = await read("session.created")
                sid = created.session
                self.assertIn("planner.model.switch", created.data["capabilities"])
                submit("input.text.append", sid, text="Continue from verified feedback")
                await read("task.started")
                await asyncio.wait_for(waiting.wait(), 2)
                submit("planner.model.switch", sid, request_id=request_id,
                       provider=f"{SECONDARY}:model", subscription_allow_cloud=True,
                       allow_provider_managed_billing=True)
                pending = await read("planner.model.switch.result")
                self.assertEqual(pending.data, {"request_id": request_id, "status": "pending"})
                create.assert_not_called()
                release.set()
                applied = await read("planner.model.switch.result")
                self.assertEqual(applied.data["status"], "applied")
                active = await read("planner.model.active")
                self.assertEqual(active.data["provider"], f"{SECONDARY}:model")
                outcome = await read("task.updated")
                self.assertEqual(outcome.data["task"]["provider"], f"{SECONDARY}:model")
                sub.complete.assert_awaited_once()
                self.assertIs(sub.complete.await_args.kwargs["allow_provider_managed_billing"], True)
                self.assertEqual(sub.complete.await_args.kwargs["user"], "Continue from verified feedback")
            finally:
                received.put_nowait(None)
                await asyncio.wait_for(connection, 2)


class SubscriptionCLI(unittest.TestCase):
    def test_paused_adapters_refuse_login_and_discovery(self):
        for route in ("grok-acp",):
            for action in ("login", "status"):
                report, status = asyncio.run(bridge(action, route, allow_cloud=True))
                self.assertEqual((status, report["code"]), (1, "tools_unverified"))
        report, status = asyncio.run(bridge("login", "antigravity-acp", allow_cloud=True))
        self.assertEqual((status, report["code"]), (1, "unsupported"))

    def test_discovery_and_dry_run_through_registered_factories(self):
        fixtures = {
            "codex-app-server": subscription_codex.CodexSubscriptionAdapter,
            "codex-acp": subscription_codex.CodexSubscriptionAdapter,

        }
        for route, adapter_class in fixtures.items():
            evidence = adapter(route, no_paid_fallback=False, provider_managed_eligible=True).discover.return_value
            if route in {"codex-app-server", "codex-acp"}:
                evidence = replace(evidence, acp_session=None)
            with self.subTest(route=route), patch.object(
                adapter_class, "discover", return_value=evidence
            ), patch.object(adapter_class, "complete", return_value='say "ready"') as complete:
                output = io.StringIO()
                with redirect_stdout(output):
                    self.assertEqual(main(["subscription", "status", "--route", route, "--allow-cloud"]), 1)
                report = json.loads(output.getvalue())
                self.assertEqual((report["route_id"], report["code"]), (route, "billing_unverified"))
                self.assertTrue(report["provider_managed_eligible"])
                output = io.StringIO()
                with redirect_stdout(output):
                    self.assertEqual(main([
                        "run", "--text", "Highlight the search bar and guide me",
                        "--provider", f"{route}:model", "--subscription-allow-cloud",
                        "--subscription-provider-billing", route,
                    ]), 0)
                self.assertTrue(json.loads(output.getvalue())["results"])
                complete.assert_awaited_once()
                self.assertIs(complete.await_args.kwargs["allow_provider_managed_billing"], True)
