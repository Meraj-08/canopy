"""Offline contracts for exact model IDs, provider prices and saved routes."""
import unittest

from canopy_brain.egress.catalog import MODEL_CATALOG, UNAVAILABLE, recommend_stack


class CatalogTests(unittest.IsolatedAsyncioTestCase):
    def test_recommendations_have_verified_rates_and_sources(self):
        catalog = {entry.spec: entry for entry in MODEL_CATALOG}
        self.assertEqual(len(catalog), len(MODEL_CATALOG))
        for entry in catalog.values():
            self.assertTrue(entry.source.startswith("https://"))
            self.assertEqual(entry.checked, "2026-12-22")
        for options in ({}, {"privacy_mode": "strict_local"}, {"budget_tier": "high"}):
            stack = recommend_stack(**options)
            self.assertEqual(stack["live"], "disabled")
            for spec in stack["planner_chain"].split(","):
                self.assertNotIn(spec, UNAVAILABLE)
                self.assertIsNotNone(catalog[spec].input_usd_per_1m)
                self.assertIsNotNone(catalog[spec].output_usd_per_1m)
