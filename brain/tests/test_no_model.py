"""Disconnected operation must never invent a planner or attempt inference."""
import io
import unittest
from contextlib import redirect_stderr
from unittest.mock import patch

from canopy_brain.cli import main
from canopy_brain.doctor_readiness import build_actionable_fixes
from canopy_brain.egress.catalog import MODEL_CATALOG
from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import ModelRouter, ProviderSpec, compute_route_digest, parse_provider_spec
from canopy_brain.server import BrainSession, CanopyBrainServer


class DisconnectedCLI(unittest.TestCase):
    def start_server(self, *args):
        stderr = io.StringIO()
        with (redirect_stderr(stderr),
              patch.object(CanopyBrainServer, "serve_forever", autospec=True) as serve):
            self.assertEqual(main(["serve", *args]), 0)
        serve.assert_awaited_once()
        self.assertEqual(serve.call_args.args[0].providers, [])
        self.assertIn("no_model", stderr.getvalue())

        return serve.call_args.args[0]

    def test_serve_without_provider_still_listens(self):
        self.start_server()
        self.start_server("--provider", "")

    def test_legacy_placeholder_accepts_only_matching_saved_route(self):
        server = self.start_server("--provider", "fake:demo")
        digest = compute_route_digest([ProviderSpec("fake", "demo")], local_only=False, max_usd=2)
        session, hello = server._create({"expected_route_digest": digest}, websocket=None)
        self.assertEqual(hello["route_digest"], digest)
        self.assertEqual(hello["provider_error"], "no_model")
        self.assertFalse(session.router.adapters)
        with self.assertRaises(PermissionError):
            server._create({"expected_route_digest": digest, "local_only": True}, websocket=None)
        with self.assertRaises(ValueError):
            parse_provider_spec("fake:demo")

    def test_doctor_offers_connection(self):
        fixes = build_actionable_fixes({"planner_recipient": "no_model"}, {})
        self.assertTrue(any(f["id"] == "no_model" and "Settings > Models" in f["fix"] for f in fixes))


class DisconnectedTests(unittest.IsolatedAsyncioTestCase):
    async def test_missing_model_blocks_before_planning(self):
        session, hello = CanopyBrainServer()._create({}, websocket=None)
        self.assertEqual(hello["providers"], [])
        self.assertEqual(hello["provider_error"], "no_model")
        for mode in ExecutionMode:
            session.mode = mode
            with patch("canopy_brain.server.run_live_plan") as live, patch.object(session.router, "stream_plan") as plan:
                out = await session.run_task("Describe this window")
                self.assertEqual(out["task"]["status"], "blocked")
                self.assertEqual(out["provider_error"], "no_model")
                self.assertEqual(out["budget"]["calls"], 0)
                self.assertEqual(out["results"], [])
                live.assert_not_called()
                plan.assert_not_called()

    async def test_direct_commands_keep_local_route(self):
        session = BrainSession(providers=[], mode=ExecutionMode.DRY_RUN)
        for text in ("type hello", "press cmd+a", "scroll down", "open Calculator"):
            with self.subTest(text=text):
                out = await session.run_task(text)
                self.assertEqual(out["route"], "instant")
                self.assertTrue(out["results"])
                self.assertEqual(session.budget.calls, 0)

    def test_no_scripted_provider_in_catalog_cli_or_factory(self):
        self.assertNotIn("fake", {entry.vendor for entry in MODEL_CATALOG})
        with self.assertRaises(ValueError):
            ModelRouter([ProviderSpec("fake", "directory")])
        for args in (["demo"], ["serve", "--provider", "ollama:local, Fake:demo"]):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                main(args)
            self.assertEqual(exc.exception.code, 2)
