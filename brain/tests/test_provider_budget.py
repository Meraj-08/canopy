"""Offline boundary checks for CLI, server and per-session spending limits."""

import io
import json
import math
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from canopy_brain.cli import main
from canopy_brain.protocol import Envelope
from canopy_brain.providers import BudgetExceededError, BudgetGuard, PriceUnknownError
from canopy_brain.server import CanopyBrainServer


class ProviderBudgetTests(unittest.TestCase):
    def test_budget_update_matches_protocol_v2_required_fields(self):
        # Sources/CanopyBrainClient/ProtocolV2.swift, BudgetReport and CodingKeys.
        for budget, basis in (
            (BudgetGuard(max_usd=0), "estimate"),
            (BudgetGuard(subscription_plan=True), "included in your plan"),
            (BudgetGuard(price_unknown=True), "unknown"),
            (BudgetGuard(subscription_plan=True, provider_managed_attempts=1), "plan, extra charges possible"),
            (BudgetGuard(price_unknown=True, spent_usd=0.07), "unknown"),
        ):
            with self.subTest(basis=basis):
                message = json.loads(Envelope("budget.update", budget.report()).to_json())
                self.assertEqual(message["type"], "budget.update")
                data = message["data"]
                for key in ("calls", "input_tokens", "output_tokens"):
                    self.assertIs(type(data[key]), int)
                    self.assertTrue(0 <= data[key] < 2**63)
                for key in ("spent_usd", "max_usd", "remaining_usd"):
                    self.assertIn(type(data[key]), (float, int))
                    self.assertTrue(math.isfinite(data[key]))
                self.assertEqual(data["spent_usd"], budget.spent_usd)
                self.assertEqual(data["cost_basis"], basis)
                self.assertAlmostEqual(data["remaining_usd"], budget.max_usd - budget.spent_usd)

    def test_unknown_cost_blocks_paid_calls_even_with_remaining_headroom(self):
        for budget in (BudgetGuard(price_unknown=True), BudgetGuard(price_unknown=True, provider_managed_attempts=1)):
            self.assertGreater(budget.report()["remaining_usd"], 0)
            with self.assertRaises(PriceUnknownError):
                budget.reserve("openai", 20, 20, model="gpt-6.2-sol")
            self.assertEqual(budget.reservations, [])
            self.assertEqual(budget.reserve("ollama", 20, 20, model="local").reserved_usd, 0)

    def test_cli_labels_spend_limits_as_estimates(self) -> None:
        for command in ("run", "serve"):
            output = io.StringIO()
            with self.subTest(command=command), redirect_stdout(output):
                with self.assertRaises(SystemExit) as error:
                    main([command, "--help"])
                self.assertEqual(error.exception.code, 0)
                help_text = " ".join(output.getvalue().split())
                self.assertIn("Estimated USD budget", help_text)
                if command == "run":
                    self.assertIn("may incur charges", help_text)

    def test_report_distinguishes_estimates_from_verified_billing(self) -> None:
        budget = BudgetGuard()
        reservation = budget.reserve("openai", 100, 100, model="gpt-6.2-sol")
        budget.mark_pending(reservation)

        report = budget.report()
        self.assertEqual(report["cost_basis"], "estimate")
        self.assertIs(report["billing_verified"], False)
        self.assertIs(report["quota_verified"], False)
        self.assertIn("pending reservations", report["cost_scope"])
        self.assertIn("invoices", report["cost_exclusions"])
        self.assertEqual(report["spent_usd"], 0)
        self.assertGreater(report["reserved_usd"], 0)

    def test_invalid_limits_fail_before_a_run_or_listener_starts(self) -> None:
        for args in (["run", "--text", "fixture"], ["serve"]):
            for value in ("nan", "inf", "-inf", "-0.1"):
                stderr = io.StringIO()
                with (
                    self.subTest(args=args, value=value),
                    patch("canopy_brain.cli.BrainSession") as session,
                    patch("canopy_brain.cli.CanopyBrainServer") as server,
                    redirect_stderr(stderr),
                ):
                    with self.assertRaises(SystemExit) as error:
                        main([*args, f"--max-cost={value}"])
                    self.assertEqual(error.exception.code, 2)
                    self.assertIn("finite and nonnegative", stderr.getvalue())
                    session.assert_not_called()
                    server.assert_not_called()

    def test_invalid_limits_rejected_by_direct_callers(self) -> None:
        for value in (float("nan"), float("inf"), float("-inf"), -1, True, "2", 10**400):
            with self.subTest(max_usd=value):
                with self.assertRaises(ValueError):
                    BudgetGuard(max_usd=value)
                with self.assertRaises(ValueError):
                    CanopyBrainServer(max_cost_usd=value)
                with self.assertRaises(ValueError):
                    CanopyBrainServer()._create({"max_spend_usd": value}, websocket=None)
        for value in (-1, 1.5, True):
            with self.subTest(max_tokens=value), self.assertRaises(ValueError):
                BudgetGuard(max_tokens=value)

    def test_client_cannot_raise_a_server_limit_even_when_zero(self) -> None:
        for cap, requested, effective in [(0, 1, 0), (1, 2, 1), (2, 1, 1)]:
            with self.subTest(cap=cap, requested=requested):
                server = CanopyBrainServer(max_cost_usd=cap)
                session, reply = server._create({"max_spend_usd": requested}, websocket=None)
                self.assertEqual(reply["max_spend_usd"], effective)
                self.assertEqual(session.budget.max_usd, effective)
                if effective == 0:
                    with self.assertRaises(BudgetExceededError):
                        session.budget.reserve("openai", 100, 100, model="gpt-6.2-sol")
                    self.assertEqual(session.budget.reserved_usd, 0)
