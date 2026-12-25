"""Tests for safe MCP connect and disconnect using isolated temporary folders only."""

from __future__ import annotations

import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from canopy_brain import mcp_connect
from canopy_brain.mcp_connect import AGENTS, AGENTS_BY_ID, ConnectError, apply_plan, plan_agent, run_connect_cli


LAUNCHER = Path(__file__).resolve().parents[2] / "scripts" / "claude-mcp.py"


class TestMCPConnect(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.python_exec = "/opt/fixture/bin/python3"

    def _run(self, action: str, *, agents=None, dry_run=False, yes=True, input_fn=None):
        buf = io.StringIO()
        code = run_connect_cli(
            action=action,
            selected_agents=agents,
            home=self.home,
            python_exec=self.python_exec,
            launcher=LAUNCHER,
            dry_run=dry_run,
            yes=yes,
            input_fn=input_fn or (lambda _: "n"),
            stream=buf,
        )
        return code, buf.getvalue()

    def test_connect_and_disconnect_all_six_agents_preserve_other_entries(self):
        # Seed existing configs with unrelated entries and comments.
        claude = self.home / ".claude.json"
        claude.write_text(json.dumps({"theme": "dark", "mcpServers": {"other": {"command": "foo"}}}, indent=2) + "\n")
        codex = self.home / ".codex/config.toml"
        codex.parent.mkdir(parents=True)
        codex.write_text(
            '# User comment\nmodel = "o3"\n\n[mcp_servers.other]\ncommand = "bar"\nargs = ["--flag"]\n'
        )
        cursor = self.home / ".cursor/mcp.json"
        cursor.parent.mkdir(parents=True)
        cursor.write_text(json.dumps({"mcpServers": {"other": {"command": "baz"}}}, indent=2) + "\n")
        opencode = self.home / ".config/opencode/opencode.json"
        opencode.parent.mkdir(parents=True)
        opencode.write_text(json.dumps({"$schema": "https://opencode.ai/config.json", "mcp": {
            "other": {"type": "local", "command": ["echo"], "enabled": True}
        }}, indent=2) + "\n")
        antigravity = self.home / ".gemini/config/mcp_config.json"
        antigravity.parent.mkdir(parents=True)
        antigravity.write_text(json.dumps({"mcpServers": {"other": {"command": "qux"}}}, indent=2) + "\n")
        copilot = self.home / ".copilot/mcp-config.json"
        copilot.parent.mkdir(parents=True)
        copilot.write_text(json.dumps({"mcpServers": {"other": {"type": "local", "command": "gh", "tools": ["*"]}}}, indent=2) + "\n")

        # Never leak ambient tokens into any config.
        secret = "s" * 64
        with patch.dict(os.environ, {"CANOPY_MCP_TOKEN": secret}):
            code, out = self._run("connect")
        self.assertEqual(code, 0, out)
        # Exact diff printed for every agent.
        self.assertIn("@@", out)
        for spec in AGENTS:
            path = self.home / spec.rel_path
            self.assertTrue(path.exists())
            text = path.read_text()
            self.assertNotIn(secret, text)
            backups = list(path.parent.glob(f"{path.name}.bak.*"))
            self.assertEqual(len(backups), 1, f"Expected 1 backup for {spec.id}")

        # Verify each schema preserved other entries.
        self.assertEqual(json.loads(claude.read_text())["theme"], "dark")
        self.assertIn("other", json.loads(claude.read_text())["mcpServers"])
        self.assertEqual(json.loads(claude.read_text())["mcpServers"]["canopy"], {
            "type": "stdio", "command": self.python_exec, "args": ["-I", str(LAUNCHER.resolve()), "--host", "claude-code"],
        })
        codex_text = codex.read_text()
        self.assertIn("# User comment", codex_text)
        codex_parsed = tomllib.loads(codex_text)
        self.assertEqual(codex_parsed["model"], "o3")
        self.assertEqual(codex_parsed["mcp_servers"]["other"], {"command": "bar", "args": ["--flag"]})
        self.assertEqual(codex_parsed["mcp_servers"]["canopy"], {
            "command": self.python_exec, "args": ["-I", str(LAUNCHER.resolve()), "--host", "codex"],
        })
        self.assertIn("other", json.loads(cursor.read_text())["mcpServers"])
        self.assertEqual(json.loads(cursor.read_text())["mcpServers"]["canopy"]["args"][-2:], ["--host", "cursor"])
        self.assertEqual(json.loads(opencode.read_text())["mcp"]["canopy"], {
            "type": "local", "command": [self.python_exec, "-I", str(LAUNCHER.resolve()), "--host", "opencode"], "enabled": True,
        })
        self.assertIn("other", json.loads(antigravity.read_text())["mcpServers"])
        self.assertEqual(json.loads(antigravity.read_text())["mcpServers"]["canopy"]["args"][-2:], ["--host", "antigravity"])
        self.assertEqual(json.loads(copilot.read_text())["mcpServers"]["canopy"], {
            "type": "local", "command": self.python_exec, "args": ["-I", str(LAUNCHER.resolve()), "--host", "copilot"], "tools": ["*"],
        })

        # Safe to run twice: no changes and no extra backups.
        code, second_out = self._run("connect")
        self.assertEqual(code, 0)
        self.assertIn("already configured (no change)", second_out)
        for spec in AGENTS:
            path = self.home / spec.rel_path
            self.assertEqual(len(list(path.parent.glob(f"{path.name}.bak.*"))), 1)

        # Disconnect removes only canopy and preserves everything else.
        code, disc_out = self._run("disconnect")
        self.assertEqual(code, 0, disc_out)
        self.assertIn("@@", disc_out)
        self.assertNotIn("canopy", json.loads(claude.read_text())["mcpServers"])
        self.assertIn("other", json.loads(claude.read_text())["mcpServers"])
        codex_after = tomllib.loads(codex.read_text())
        self.assertNotIn("canopy", codex_after["mcp_servers"])
        self.assertEqual(codex_after["mcp_servers"]["other"], {"command": "bar", "args": ["--flag"]})
        self.assertIn("# User comment", codex.read_text())
        self.assertNotIn("canopy", json.loads(opencode.read_text())["mcp"])
        self.assertIn("other", json.loads(opencode.read_text())["mcp"])
        self.assertNotIn("canopy", json.loads(cursor.read_text())["mcpServers"])
        self.assertNotIn("canopy", json.loads(antigravity.read_text())["mcpServers"])
        self.assertNotIn("canopy", json.loads(copilot.read_text())["mcpServers"])
        for spec in AGENTS:
            path = self.home / spec.rel_path
            self.assertEqual(len(list(path.parent.glob(f"{path.name}.bak.*"))), 2)

        # Disconnect twice is a no-op.
        code, disc_twice = self._run("disconnect")
        self.assertEqual(code, 0)
        self.assertIn("not configured (no change)", disc_twice)

    def test_opencode_servers_schema_and_dry_run_never_writes(self):
        opencode = self.home / ".config/opencode/opencode.json"
        opencode.parent.mkdir(parents=True)
        opencode.write_text(json.dumps({"mcp": {"servers": {"other": {"type": "local", "command": ["x"]}}}}))
        code, out = self._run("connect", agents=["opencode"], dry_run=True, yes=False)
        self.assertEqual(code, 0)
        self.assertIn("Dry run only", out)
        self.assertIn('"canopy"', out)
        self.assertNotIn("canopy", json.loads(opencode.read_text())["mcp"]["servers"])
        self.assertEqual(list(opencode.parent.glob("*.bak.*")), [])

        code, _ = self._run("connect", agents=["opencode"], yes=True)
        self.assertEqual(code, 0)
        data = json.loads(opencode.read_text())
        self.assertIn("other", data["mcp"]["servers"])
        self.assertIn("canopy", data["mcp"]["servers"])
        self.assertNotIn("canopy", data["mcp"])

    def test_refuses_malformed_configs_and_symlinks(self):
        cursor = self.home / ".cursor/mcp.json"
        cursor.parent.mkdir(parents=True)
        cursor.write_text("{not json")
        with self.assertRaises(ConnectError):
            plan_agent(AGENTS_BY_ID["cursor"], home=self.home, action="connect", python_exec=self.python_exec, launcher=LAUNCHER)

        codex = self.home / ".codex/config.toml"
        codex.parent.mkdir(parents=True)
        codex.write_text("[mcp_servers\nbroken = true\n")
        with self.assertRaises(ConnectError):
            plan_agent(AGENTS_BY_ID["codex"], home=self.home, action="connect", python_exec=self.python_exec, launcher=LAUNCHER)

        target = self.home / "real.json"
        target.write_text("{}")
        claude = self.home / ".claude.json"
        claude.symlink_to(target)
        with self.assertRaises(ConnectError):
            plan_agent(AGENTS_BY_ID["claude-code"], home=self.home, action="connect", python_exec=self.python_exec, launcher=LAUNCHER)

    def test_non_interactive_without_yes_does_not_write(self):
        with patch.object(sys.stdin, "isatty", return_value=False):
            code, out = self._run("connect", agents=["cursor"], yes=False)
        self.assertEqual(code, 2)
        self.assertIn("Pass --yes", out)
        self.assertFalse((self.home / ".cursor/mcp.json").exists())

        with patch.object(sys.stdin, "isatty", return_value=True):
            code, out = self._run("connect", agents=["cursor"], yes=False, input_fn=lambda _: "n")
        self.assertEqual(code, 0)
        self.assertIn("Cancelled", out)
        self.assertFalse((self.home / ".cursor/mcp.json").exists())

    def test_cli_connect_and_disconnect_with_temp_home(self):
        env = dict(os.environ)
        env["PYTHONPATH"] = str(Path(__file__).resolve().parents[2] / "brain" / "src")
        dry = subprocess.run(
            [sys.executable, "-m", "canopy_brain.cli", "connect", "--agent", "cursor", "--home", str(self.home), "--dry-run"],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertIn("Dry run only", dry.stdout)
        self.assertFalse((self.home / ".cursor/mcp.json").exists())

        conn = subprocess.run(
            [sys.executable, "-m", "canopy_brain.cli", "connect", "--agent", "cursor", "--home", str(self.home), "--yes"],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(conn.returncode, 0, conn.stderr)
        self.assertTrue((self.home / ".cursor/mcp.json").exists())

        disc = subprocess.run(
            [sys.executable, "-m", "canopy_brain.cli", "disconnect", "--agent", "cursor", "--home", str(self.home), "--yes"],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(disc.returncode, 0, disc.stderr)
        self.assertNotIn("canopy", json.loads((self.home / ".cursor/mcp.json").read_text())["mcpServers"])

    def test_detects_concurrent_config_modification_before_write(self):
        cursor = self.home / ".cursor/mcp.json"
        cursor.parent.mkdir(parents=True)
        cursor.write_text("{}\n")
        plan = plan_agent(AGENTS_BY_ID["cursor"], home=self.home, action="connect", python_exec=self.python_exec, launcher=LAUNCHER)
        cursor.write_text('{"other": true}\n')
        with self.assertRaises(ConnectError):
            apply_plan(plan)

    def _run_partial_failure(self, *, yes=True, input_fn=None):
        """Connect three agents and capture stderr; the caller makes the second one fail."""
        for rel in (".claude.json", ".cursor/mcp.json"):
            path = self.home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("{}\n")
        err = io.StringIO()
        with patch("sys.stderr", err):
            code, out = self._run(
                "connect", agents=["claude-code", "cursor", "copilot"], yes=yes, input_fn=input_fn
            )
        self.assertEqual(code, 1)
        claude = self.home / ".claude.json"
        self.assertIn("canopy", json.loads(claude.read_text())["mcpServers"])
        backup = next(self.home.glob(".claude.json.bak.*"))
        self.assertIn(f"Updated Claude Code: {claude} (backup: {backup})", out)
        cursor = self.home / ".cursor/mcp.json"
        errors = err.getvalue()
        self.assertIn(f"Cursor ({cursor}) failed", errors)
        self.assertIn(f"Not attempted: {self.home / '.copilot/mcp-config.json'}", errors)
        self.assertIn("already applied", errors)
        self.assertNotIn("Nothing was changed", out + errors)
        self.assertFalse((self.home / ".copilot/mcp-config.json").exists())
        return cursor

    def test_reports_applied_changes_when_later_config_changes_during_prompt(self):
        def edit_then_confirm(_):
            (self.home / ".cursor/mcp.json").write_text('{"other": true}\n')
            return "y"

        with patch("sys.stdin.isatty", return_value=True):
            cursor = self._run_partial_failure(yes=False, input_fn=edit_then_confirm)
        self.assertEqual(json.loads(cursor.read_text()), {"other": True})

    def test_reports_applied_changes_when_later_write_raises_oserror(self):
        real_write = mcp_connect._atomic_write

        def write(path, content, mode):
            if path.parent.name == ".cursor":
                raise PermissionError("read-only directory")
            real_write(path, content, mode)

        with patch.object(mcp_connect, "_atomic_write", write):
            cursor = self._run_partial_failure()
        self.assertEqual(cursor.read_text(), "{}\n")

    def test_codex_preserves_comments_for_neighboring_tables_and_eof(self):
        codex = self.home / ".codex/config.toml"
        codex.parent.mkdir(parents=True)
        codex.write_text(
            '[mcp_servers.canopy]\n'
            'command = "/old/python3"\n'
            'args = ["-I", "/old/launcher.py"]\n'
            '\n'
            '# Notes for the other server\n'
            '[mcp_servers.other]\n'
            'command = "bar"\n'
        )
        code, out = self._run("connect", agents=["codex"], yes=True)
        self.assertEqual(code, 0, out)
        updated = codex.read_text()
        self.assertIn("# Notes for the other server", updated)
        parsed = tomllib.loads(updated)
        self.assertEqual(parsed["mcp_servers"]["other"], {"command": "bar"})
        self.assertEqual(parsed["mcp_servers"]["canopy"]["args"][-2:], ["--host", "codex"])

        # Add a trailing comment after the Canopy section too and verify disconnect keeps both.
        codex.write_text(updated + "# Trailing note\n")
        code, disc_out = self._run("disconnect", agents=["codex"], yes=True)
        self.assertEqual(code, 0, disc_out)
        final_text = codex.read_text()
        self.assertIn("# Notes for the other server", final_text)
        self.assertIn("# Trailing note", final_text)
        self.assertNotIn("canopy", tomllib.loads(final_text)["mcp_servers"])
