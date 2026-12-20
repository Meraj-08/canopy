"""Offline tests for explicit selection with synthetic route and ACP evidence."""

import asyncio
from dataclasses import replace
from decimal import Decimal
from unittest import TestCase
from unittest.mock import AsyncMock, Mock, patch

from canopy_brain.provider_routes import (
    AcpSession,
    Billing,
    Capability,
    Identity,
    ModelOffer,
    Privacy,
    RouteEvidence,
    RouteRequest,
    TokenRates,
    Transport,
    discover_models,
    discover_routes,
    select_route,
)


RATES = TokenRates(Decimal("0.20"), Decimal("1.50"))


def fixture(route_id, *, billing=None, upstream=None):
    route = next(route for route in discover_routes() if route.id == route_id)
    billing = billing or route.billing_options[0]
    model = "lab/fixture:stable"
    rates = TokenRates(Decimal(0), Decimal(0)) if billing is Billing.FREE_API else RATES
    offer = ModelOffer(model, frozenset({Capability.TEXT}), upstream, rates, exact_model=True)
    request = RouteRequest(route_id, model, billing, allow_cloud=True, upstream=upstream)
    evidence = RouteEvidence(
        route_id, (offer,), available=True, identity=route.identity, billing=billing,
        quota_available=True, no_paid_fallback=True, exact_routing=True,
        local_only=route.privacy is Privacy.LOCAL,
        acp_session=(
            AcpSession("session", "model", frozenset({model}), model)
            if route.transport is Transport.ACP else None
        ),
    )
    return request, evidence


class ProviderRouteTests(TestCase):
    def test_all_documented_routes_have_an_offline_selection(self):
        self.assertEqual(
            {route.provider for route in discover_routes()},
            {"openai", "anthropic", "gemini", "openrouter", "deepseek", "ollama", "lmstudio", "vllm", "xai"},
        )
        for route in discover_routes():
            with self.subTest(route=route.id):
                upstream = "fixture-upstream" if route.privacy is Privacy.BROKER else None
                request, evidence = fixture(route.id, upstream=upstream)
                self.assertTrue(route.docs)
                self.assertEqual(discover_models(route.id, evidence), evidence.models)
                self.assertEqual(discover_models(route.id), ())
                self.assertEqual(discover_models("unknown", evidence), ())
                outcome = select_route(request, evidence)
                if route.id == "claude-code":
                    self.assertEqual(outcome.code, "unsupported")
                    continue
                self.assertTrue(outcome.ready)
                self.assertEqual(outcome.selection.route, route)
                self.assertEqual(outcome.selection.offer.model, request.model)
                if route.transport is Transport.ACP:
                    self.assertTrue(route.acp_command)
                    self.assertEqual(outcome.selection.acp_session_id, "session")
                elif route.transport is not Transport.CLI:
                    self.assertTrue(route.endpoint and route.discovery_path and route.inference_path and route.sdk)

    def test_unknown_routes_and_billing_fail_closed(self):
        request, evidence = fixture("anthropic-api")
        for invalid_request, code in (
            (replace(request, route_id="anthropic-subscription"), "unknown_route"),
            (replace(request, billing=Billing.INCLUDED), "unsupported_billing"),
            (replace(request, billing="metered-api"), "unsupported_billing"),
            (replace(request, allow_cloud=False), "cloud_consent_required"),
        ):
            with self.subTest(code=code):
                outcome = select_route(invalid_request, evidence)
                self.assertEqual(outcome.code, code)
                self.assertFalse(outcome.ready)

    def test_missing_or_wrong_account_evidence(self):
        request, evidence = fixture("gemini-api", billing=Billing.FREE_API)
        for observations, code in (
            ({"route_id": "openai-api"}, "route_unavailable"),
            ({"available": False}, "route_unavailable"),
            ({"identity": Identity.SUBSCRIPTION}, "identity_unverified"),
            ({"billing": None}, "billing_unverified"),
            ({"billing": Billing.METERED}, "billing_unverified"),
            ({"no_paid_fallback": False}, "billing_unverified"),
            ({"quota_available": None}, "quota_unavailable"),
            ({"quota_available": False}, "quota_unavailable"),
        ):
            with self.subTest(observations=observations):
                self.assertEqual(select_route(request, replace(evidence, **observations)).code, code)
        self.assertEqual(select_route(request).code, "route_unavailable")
        self.assertEqual(select_route(request, evidence).selection.rates.input_usd, Decimal(0))
        for rates in (None, RATES):
            priced = replace(evidence, models=(replace(evidence.models[0], rates=rates),))
            self.assertEqual(select_route(request, priced).code, "free_pricing_unverified")

    def test_exact_model_required_capability_and_current_metered_pricing(self):
        request, evidence = fixture("deepseek-api")
        offer = evidence.models[0]
        self.assertEqual(select_route(request, evidence).selection.rates, RATES)
        for new_request, new_evidence, code in (
            (replace(request, model=request.model.upper()), evidence, "model_unverified"),
            (request, replace(evidence, models=(offer, offer)), "model_unverified"),
            (request, replace(evidence, exact_routing=False), "model_pin_unverified"),
            (request, replace(evidence, models=(replace(offer, exact_model=False),)), "model_pin_unverified"),
            (replace(request, required=frozenset({Capability.IMAGE_INPUT})), evidence, "missing_capability"),
            (request, replace(evidence, models=(replace(offer, rates=None),)), "pricing_unknown"),
        ):
            with self.subTest(code=code):
                self.assertEqual(select_route(new_request, new_evidence).code, code)
        for invalid in ("NaN", "Infinity", "-0.01"):
            with self.assertRaises(ValueError):
                TokenRates(Decimal(invalid), Decimal(0))

    def test_openrouter_requires_pinned_upstream_and_disables_fallback(self):
        request, evidence = fixture("openrouter-api", upstream="fictional/region")
        self.assertEqual(select_route(replace(request, upstream=None), evidence).code, "upstream_required")
        self.assertEqual(select_route(replace(request, upstream="different"), evidence).code, "model_unverified")
        self.assertEqual(select_route(replace(request, model="openrouter/auto"), evidence).code,
                         "unsupported_model_router")
        fake_chat = Mock()
        fake_chat(**select_route(request, evidence).selection.request_fields())
        fake_chat.assert_called_once_with(
            model=request.model, provider={"only": [request.upstream], "allow_fallbacks": False},
        )

    def test_local_routes_require_verified_local_execution(self):
        for route_id in ("ollama-local", "lmstudio-local", "vllm-local"):
            with self.subTest(route=route_id):
                request, evidence = fixture(route_id)
                request = replace(request, allow_cloud=False)
                self.assertEqual(select_route(request, replace(evidence, local_only=False)).code,
                                 "local_execution_unverified")
                ready = select_route(request, replace(evidence, quota_available=None))
                self.assertTrue(ready.ready)
                self.assertIs(ready.selection.route.privacy, Privacy.LOCAL)
                self.assertEqual(ready.selection.rates.output_usd, Decimal(0))

    def test_acp_model_change_requires_exact_acknowledgment(self):
        for route_id in ("grok-acp", "antigravity-acp"):
            with self.subTest(route=route_id):
                request, evidence = fixture(route_id)
                session = replace(evidence.acp_session, current_model="other")
                evidence = replace(evidence, acp_session=session)
                plan = select_route(request, evidence)
                self.assertFalse(plan.ready)
                self.assertEqual(plan.code, "acp_model_unconfirmed")
                config = plan.acp_config
                option = {"id": "model", "type": "select", "currentValue": request.model}
                self.assertFalse(config.confirmed_by({}))
                self.assertFalse(config.confirmed_by({"configOptions": [dict(option, currentValue="other")]}))
                self.assertFalse(config.confirmed_by({"configOptions": [option, option]}))
                fake_rpc = AsyncMock(return_value={"configOptions": [option]})
                self.assertTrue(asyncio.run(config.configure(fake_rpc)))
                fake_rpc.assert_awaited_once_with(
                    "session/set_config_option",
                    {"sessionId": "session", "configId": "model", "value": request.model},
                )
                confirmed = replace(evidence, acp_session=replace(session, current_model=request.model))
                self.assertTrue(select_route(request, confirmed).ready)
                self.assertEqual(select_route(request, replace(confirmed, no_paid_fallback=False)).code,
                                 "billing_unverified")
                self.assertEqual(select_route(request, replace(confirmed, identity=Identity.API_KEY)).code,
                                 "identity_unverified")

    def test_acp_needs_a_supported_session_and_an_advertised_model(self):
        request, evidence = fixture("antigravity-acp")
        for session in (
            None,
            replace(evidence.acp_session, protocol_version=2),
            replace(evidence.acp_session, offered_models=frozenset({"different"})),
        ):
            with self.subTest(session=session):
                result = select_route(request, replace(evidence, acp_session=session))
                self.assertEqual(result.code, "acp_session_unverified")
                self.assertIsNone(result.acp_config)

    def test_selection_performs_no_network_process_or_environment_lookup(self):
        request, evidence = fixture("codex-acp")
        with (
            patch("socket.create_connection", side_effect=AssertionError("network")),
            patch("subprocess.Popen", side_effect=AssertionError("process")),
            patch("os.getenv", side_effect=AssertionError("environment")),
        ):
            self.assertTrue(select_route(request, evidence).ready)
