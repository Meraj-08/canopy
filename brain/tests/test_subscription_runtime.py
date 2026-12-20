"""Subscription routing with synthetic provider and desktop boundaries."""
import json
import unittest
from dataclasses import replace
from unittest.mock import AsyncMock, patch

from canopy_brain.egress.policy import EgressViolation
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.provider_routes import AcpSession, Billing, Capability, Identity, ModelOffer, RouteEvidence
from canopy_brain.providers import ModelRouter, parse_provider_spec
from canopy_brain.server import BrainSession, CanopyBrainServer
from canopy_brain.subscription import SubscriptionError, bridge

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
                self.assertEqual(router.budget.report()["spent_usd"], 0)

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
