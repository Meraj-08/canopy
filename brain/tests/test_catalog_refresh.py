"""Offline contracts for exact model IDs, provider prices and saved routes."""
import unittest
from unittest.mock import Mock

from canopy_brain.egress.catalog import MODEL_CATALOG, UNAVAILABLE, recommend_stack
from canopy_brain.providers import (
    BudgetGuard, ModelRouter, ModelUnavailableError, PriceUnknownError, parse_provider_spec,
)


class CatalogTests(unittest.IsolatedAsyncioTestCase):
    def test_recommendations_have_verified_rates_and_sources(self):
        catalog = {entry.spec: entry for entry in MODEL_CATALOG}
        self.assertEqual(len(catalog), len(MODEL_CATALOG))
        for entry in catalog.values():
            self.assertTrue(entry.source.startswith("https://"))
            self.assertEqual(entry.checked, "2026-12-24" if entry.vendor == "deepseek" else "2026-12-22")
        for options in ({}, {"privacy_mode": "strict_local"}, {"budget_tier": "high"}):
            stack = recommend_stack(**options)
            self.assertEqual(stack["live"], "disabled")
            for spec in stack["planner_chain"].split(","):
                self.assertNotIn(spec, UNAVAILABLE)
                self.assertIsNotNone(catalog[spec].input_usd_per_1m)
                self.assertIsNotNone(catalog[spec].output_usd_per_1m)

    async def test_retired_ids_never_use_fallback(self):
        for spec in ("openai:gpt-5", "anthropic:claude-sonnet-4-20250514", "gemini:gemini-2.5-flash"):
            router = ModelRouter([parse_provider_spec(spec), parse_provider_spec("ollama:local")])
            self.assertTrue(router.primary_unavailable)
            with self.assertRaisesRegex(ModelUnavailableError, "Choose a new model"):
                await router.stream_plan(prompt="test")
            self.assertEqual(router.budget.reservations, [])
            self.assertEqual(router.specs[0].full_name, spec)

    async def test_privacy_and_cooldown_only_skip_available_primaries(self):
        async def local_reply(**kwargs):
            yield 'answer "local"'

        for skip in ("local_only", "open_circuit"):
            for primary in ("openai:gpt-5", "openai:gpt-6.2-sol"):
                with self.subTest(skip=skip, primary=primary):
                    router = ModelRouter([parse_provider_spec(primary), parse_provider_spec("ollama:local")],
                                         local_only=skip == "local_only")
                    if skip == "open_circuit":
                        router._circuits[primary].open_until = float("inf")
                    router.adapters[0].stream_lines = Mock()
                    fallback = router.adapters[1].stream_lines = Mock(side_effect=local_reply)
                    if primary == "openai:gpt-5":
                        with self.assertRaisesRegex(ModelUnavailableError, "Choose a new model"):
                            await router.stream_plan(prompt="test")
                        fallback.assert_not_called()
                        self.assertEqual(router.budget.reservations, [])
                    else:
                        provider, lines, _ = await router.stream_plan(prompt="test")
                        self.assertEqual((provider, lines), ("ollama:local", ['answer "local"']))
                        fallback.assert_called_once()
                    router.adapters[0].stream_lines.assert_not_called()

    async def test_unpriced_fallback_is_not_a_spend_limit(self):
        router = ModelRouter([parse_provider_spec("ollama:qwen2.5-vl"), parse_provider_spec("openai:new")])
        self.assertFalse(router.primary_unavailable)
        self.assertFalse(router.primary_price_unknown)
        self.assertEqual(router.specs[0].model, "qwen2.5-vl")
        router.adapters[0].stream_lines = Mock(side_effect=RuntimeError("offline"))
        router.adapters[1].stream_lines = Mock()
        with self.assertRaises(PriceUnknownError) as error:
            await router.stream_plan(prompt="test")
        self.assertEqual(error.exception.code, "price_unknown")
        router.adapters[1].stream_lines.assert_not_called()

    def test_full_request_tiers_use_total_before_subtracting_cached_input(self):
        for vendor, model, threshold, short, long in (
            ("anthropic", "claude-haiku-5-5", 100_000, (0.10, 0.50, 0.01, 0.125), (0.50, 2.50, 0.05, 0.625)),
            ("openai", "gpt-6.2-sol", 272_000, (2, 10, 0.10, 2.50), (4, 15, 0.20, 5)),
        ):
            for tokens, (base, output, read, write) in ((threshold, short), (threshold + 1, long)):
                budget = BudgetGuard(max_usd=5)
                res = budget.reserve(vendor, tokens, 5, model=model)
                self.assertAlmostEqual(res.reserved_usd * 1e6, tokens * write + 5 * output)
                budget.settle(res, tokens, 5, 20, 10)
                self.assertAlmostEqual(res.actual_usd * 1e6, (tokens - 30) * base + 5 * output + 20 * read + 10 * write)

    def test_realtime_cannot_reserve_media_at_text_rates(self):
        for vendor in ("openai", "openai-realtime"):
            with self.assertRaises(PriceUnknownError):
                BudgetGuard().reserve(vendor, 10, 10, model="gpt-realtime-2.1", role="realtime")

    def test_decisions_output_is_free_only_for_decisions(self):
        for role, output in (("decider", 0), ("planner", 0.5)):
            budget = BudgetGuard()
            res = budget.reserve("openai", 100, 20, model="gpt-6-luna", role=role)
            budget.settle(res, 100, 20, 40, 10)
            self.assertAlmostEqual(res.actual_usd * 1e6, 5 + 0.4 + 1.25 + 20 * output)
