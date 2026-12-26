"""Offline only. No app launch, desktop, model server or credentials."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock

import httpx

from canopy_brain import installed_trial
from canopy_brain.providers import DEFAULT_BASE_URLS

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/installed-model.py"
spec = importlib.util.spec_from_file_location("installed_model", SCRIPT)
harness = importlib.util.module_from_spec(spec)
spec.loader.exec_module(harness)
PLANNER = "ollama:qwen3:8b"
REQUEST = {"planner": PLANNER, "left": "1234ABCD", "right": "5678EF90", "confirmLocalOnly": True}
VALUE = "5678EF90-1234ABCD"


def stream(text, *, model="qwen3:8b", finish="stop"):
    chunk = {"model": model, "choices": [{"delta": {"content": text}, "finish_reason": finish}]}
    return httpx.Response(200, content=f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n")


class TrialTests(unittest.IsolatedAsyncioTestCase):
    async def test_production_stream_and_parser_with_offline_transport(self):
        for route, port in harness.PORTS.items():
            planner = f"{route}:qwen3:8b"
            with mock.patch.object(httpx.AsyncHTTPTransport, "handle_async_request",
                                   return_value=stream(f'type "{VALUE}"')) as send:
                receipt = await installed_trial.trial(REQUEST | {"planner": planner})
            self.assertEqual(receipt, {"planner": planner, "value": VALUE})
            send.assert_awaited_once()
            request = send.await_args.args[0]
            self.assertEqual(str(request.url), f"http://127.0.0.1:{port}/v1/chat/completions")
            self.assertNotIn("Authorization", request.headers)
            body = json.loads(request.content)
            self.assertEqual(body["model"], "qwen3:8b")
            self.assertTrue(body["stream"])
            self.assertIsInstance(body["messages"][-1]["content"], str)
            self.assertNotIn(VALUE, request.content.decode())

    async def test_no_network_for_unconfirmed_remote_or_bad_challenge(self):
        with mock.patch.object(httpx.AsyncHTTPTransport, "handle_async_request") as send:
            for override in ({"confirmLocalOnly": False}, {"planner": "openai:gpt-4.1"},
                             {"planner": "ollama:gpt:cloud"}, {"planner": "fake:fixed"},
                             {"left": "private text"}, {"right": REQUEST["left"]}):
                with self.subTest(override=override), self.assertRaises(ValueError):
                    await installed_trial.trial(REQUEST | override)
            send.assert_not_called()

    async def test_incomplete_mismatched_or_unsafe_stream_is_rejected(self):
        line = f'type "{VALUE}"'
        for response in (stream(line, model="other"), stream(line, finish=None),
                         stream(line + '\nopen "Mail"'), stream('open "Mail"'),
                         stream('type "wrong format"'), stream(line, finish="length")):
            with mock.patch.object(httpx.AsyncHTTPTransport, "handle_async_request", return_value=response), \
                 self.assertRaises(ValueError):
                await installed_trial.trial(REQUEST)


class HarnessTests(unittest.TestCase):
    def test_truncated_xml_plist_blocks_both_modes_without_launching(self):
        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(harness, "discover", return_value={"eligibleCount": 1}), \
             mock.patch.object(harness.subprocess, "run") as launch:
            app = Path(tmp) / "Canopy.app"
            (app / "Contents").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(b"<plist><dict>")
            for args in (["preflight"], ["run", "--planner", PLANNER, "--confirm-local-only"]):
                with self.subTest(mode=args[0]), contextlib.redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(harness.main([*args, "--app", str(app)]), 2)
                    report = json.loads(output.getvalue())
                    self.assertEqual(report["outcome"], "blocked")
                    self.assertEqual(report["bundle"]["blocker"], "invalid Info.plist")
            launch.assert_not_called()

    def test_old_wrong_external_or_unsigned_app_cannot_launch(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(harness.subprocess, "run") as verify:
            app = Path(tmp) / "Canopy.app"
            self.assertIn("blocker", harness.inspect_app(app))
            for name in (harness.BINARY, harness.MODULE, harness.PYTHON):
                path = app / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch(mode=0o700)
            plist = app / "Contents/Info.plist"
            plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "other"}))
            self.assertIn("identity", harness.inspect_app(app)["blocker"])
            plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "dev.canopy.Canopy",
                                              "CFBundleExecutable": "Canopy"}))
            self.assertIn("headless", harness.inspect_app(app)["blocker"])
            verify.assert_not_called()
            (app / harness.BINARY).write_bytes(harness.FLAG.encode())
            self.assertIn("httpx", harness.inspect_app(app)["blocker"])
            for package in ("httpx", "websockets"):
                folder = app / "Contents/Resources/python/lib/python3.12/site-packages" / package
                folder.mkdir(parents=True)
                (folder / "__init__.py").touch()
            verify.return_value.returncode = 1
            self.assertIn("signature", harness.inspect_app(app)["blocker"])
            verify.return_value.returncode = 0
            verify.return_value.stderr = b"Signature=adhoc"
            bundle = harness.inspect_app(app)
            self.assertIn("executableSHA256", bundle)
            self.assertEqual(bundle["signing"], "ad-hoc")
            self.assertEqual(verify.call_args.args[0][0], "/usr/bin/codesign")
            (app / harness.PYTHON).unlink()
            (app / harness.PYTHON).symlink_to("/bin/sh")
            self.assertIn("external", harness.inspect_app(app)["blocker"])

    def test_fixed_local_discovery_rejects_redirects_and_unlisted_models(self):
        for vendor, port in harness.PORTS.items():
            self.assertEqual(DEFAULT_BASE_URLS[vendor], f"http://127.0.0.1:{port}/v1")
        with mock.patch.object(harness.http.client, "HTTPConnection") as connect:
            response = connect.return_value.getresponse.return_value
            response.status = 302
            self.assertIn("blocker", harness.discover(11434, None))
            connect.assert_called_once_with("127.0.0.1", 11434, timeout=2)
            connect.return_value.request.assert_called_once_with("GET", "/v1/models")
            response.status = 200
            response.read.return_value = b'{"data":[{"id":"qwen3:8b"},{"id":"remote:cloud"}]}'
            self.assertEqual(harness.discover(11434, "qwen3:8b"), {"eligibleCount": 1})
            self.assertIn("blocker", harness.discover(11434, "missing"))
            self.assertIn("blocker", harness.discover(11434, "remote:cloud"))
            response.read.return_value = b'{"data":null}'
            self.assertIn("blocker", harness.discover(11434, None))

    def test_preflight_never_runs_and_run_requires_opt_in_and_readiness(self):
        with mock.patch.object(harness, "inspect_app", return_value={}), \
             mock.patch.object(harness, "discover", return_value={"eligibleCount": 1}) as discover, \
             mock.patch.object(harness, "run_trial") as launch, \
             contextlib.redirect_stdout(io.StringIO()) as output, contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(harness.main(["preflight"]), 0)
            self.assertEqual(json.loads(output.getvalue())["outcome"], "ready")
            for args in (["run"], ["run", "--planner", PLANNER],
                         ["run", "--planner", "ollama:remote:cloud", "--confirm-local-only"],
                         ["run", "--planner", "openai:paid", "--confirm-local-only"]):
                with self.assertRaises(SystemExit):
                    harness.main(args)
            discover.return_value = {"blocker": "missing"}
            self.assertEqual(harness.main(["run", "--planner", PLANNER, "--confirm-local-only"]), 2)
            launch.assert_not_called()

    def test_process_failure_timeout_and_missing_receipt_are_blocked(self):
        for result in (subprocess.CompletedProcess([], 2), subprocess.CompletedProcess([], 0),
                       subprocess.TimeoutExpired("Canopy", 75)):
            with mock.patch.object(harness, "inspect_app", return_value={}), \
                 mock.patch.object(harness, "discover", return_value={"eligibleCount": 1}), \
                 mock.patch.object(harness.subprocess, "run", side_effect=[result]), \
                 contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(harness.main(["run", "--planner", PLANNER, "--confirm-local-only"]), 2)
                self.assertEqual(json.loads(output.getvalue())["outcome"], "blocked")

    def test_isolated_run_verifies_actual_value_and_cleans_up(self):
        app = Path("/Applications/Canopy.app")
        workspaces = []

        def child(argv, **kwargs):
            self.assertEqual(argv, [str(app / harness.BINARY), harness.FLAG])
            workspace = Path(kwargs["cwd"])
            workspaces.append(workspace)
            self.assertTrue(workspace.is_dir())
            self.assertEqual(kwargs["env"], {"HOME": str(workspace), "TMPDIR": str(workspace), "PATH": "/usr/bin:/bin"})
            self.assertEqual(kwargs["timeout"], 75)
            request = json.loads(kwargs["input"])
            value = f'{request["right"]}-{request["left"]}'
            receipt = {"planner": request["planner"], "value": value} | changes
            kwargs["stdout"].write(json.dumps(receipt).encode())
            return subprocess.CompletedProcess(argv, 0)

        with mock.patch.object(harness.subprocess, "run", side_effect=child):
            changes = {}
            report = harness.run_trial(app, PLANNER)
            self.assertEqual(report["outcome"], "passed")
            self.assertNotIn("value", report)
            for changes in ({"value": "wrong"}, {"planner": "ollama:other"}):
                with self.assertRaisesRegex(RuntimeError, "mismatch"):
                    harness.run_trial(app, PLANNER)
        self.assertTrue(all(not path.exists() for path in workspaces))


if __name__ == "__main__":
    unittest.main()
