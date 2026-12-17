"""JSON-RPC 2.0 MCP Server for Canopy (stdio transport).

Allows Claude Code, Codex, Cursor, and any MCP client to observe the screen, run tasks,
dispatch safety-gated commands, draw annotations, query the fast decision model, undo,
and inspect privacy/budget reports through Canopy's exact same safety & permit pipeline.
"""

from __future__ import annotations

import asyncio
import json
import sys
from typing import Any

from .commands import parse_command
from .decider import DecisionKind
from .protocol import ExecutionMode
from .server import BrainSession

MCP_TOOLS: list[dict[str, Any]] = [
    {
        "name": "canopy_observe",
        "description": "Return current mode, target app, visible AX elements (secure fields redacted), frame seq, and tasks.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "canopy_run_task",
        "description": "Run a natural-language task (English, Hindi, or Hinglish) through Canopy's instant/routine/planner pipeline.",
        "inputSchema": {
            "type": "object",
            "required": ["text"],
            "properties": {
                "text": {"type": "string"},
                "routine_param": {"type": "string"},
            },
        },
    },
    {
        "name": "canopy_act",
        "description": "Execute one or more Canopy command lines through the 2-tier safety gate and single-use permit issuer.",
        "inputSchema": {
            "type": "object",
            "required": ["commands"],
            "properties": {"commands": {"type": "string"}},
        },
    },
    {
        "name": "canopy_decide",
        "description": "Ask Canopy's fast decision engine a bounded typed question (is_for_me, is_step_done, is_risky, is_plan_stale, verify_evidence).",
        "inputSchema": {
            "type": "object",
            "required": ["kind", "context"],
            "properties": {
                "kind": {"type": "string"},
                "context": {"type": "object"},
            },
        },
    },
    {
        "name": "canopy_draw",
        "description": "Draw a visual annotation or answer card on screen (box, circle, arrow, step, card, answer, clear).",
        "inputSchema": {
            "type": "object",
            "required": ["command"],
            "properties": {"command": {"type": "string"}},
        },
    },
    {
        "name": "canopy_undo",
        "description": "Revert the last reversible desktop action from Canopy's undo stack.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "canopy_privacy_audit",
        "description": "Return the live 'What Left Your Mac' privacy redaction audit log.",
        "inputSchema": {"type": "object", "properties": {"limit": {"type": "integer"}}},
    },
    {
        "name": "canopy_budget",
        "description": "Return live token usage, estimated USD spend, and remaining session budget.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "canopy_set_mode",
        "description": "Switch session execution mode between dry-run, guide, background, and drive.",
        "inputSchema": {
            "type": "object",
            "required": ["mode"],
            "properties": {
                "mode": {"type": "string", "enum": ["dry-run", "guide", "background", "drive"]},
                "drive_consent": {"type": "boolean"},
            },
        },
    },
    {
        "name": "canopy_stop",
        "description": "Immediately trigger the kill-switch: stop active tasks and revoke all outstanding dispatch permits.",
        "inputSchema": {"type": "object", "properties": {}},
    },
]


class CanopyMCPServer:
    """In-process JSON-RPC 2.0 MCP handler."""

    def __init__(self, session: BrainSession | None = None) -> None:
        self.session = session or BrainSession()

    async def handle_request(self, req: dict[str, Any]) -> dict[str, Any]:
        req_id = req.get("id")
        method = req.get("method", "")
        params = req.get("params") or {}

        if method == "initialize":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "serverInfo": {"name": "canopy-brain", "version": "2.0.0"},
                    "capabilities": {"tools": {}},
                },
            }

        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": MCP_TOOLS}}

        if method == "tools/call":
            name = params.get("name", "")
            args = params.get("arguments") or {}
            try:
                payload = await self._dispatch_tool(name, args)
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps(payload, indent=2)}],
                        "isError": False,
                    },
                }
            except Exception as exc:  # noqa: BLE001
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps({"error": str(exc)})}],
                        "isError": True,
                    },
                }

        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }

    async def _dispatch_tool(self, name: str, args: dict[str, Any]) -> dict[str, Any]:
        if name == "canopy_observe":
            return {
                "session_id": self.session.session_id,
                "mode": self.session.mode.value,
                "target_app": self.session.target_app,
                "frame_seq": self.session.latest_frame_seq,
                "elements": [el.safe_summary() for el in self.session.elements.values()],
                "tasks": [t.to_dict() for t in self.session.tasks.values()],
            }
        if name == "canopy_run_task":
            return await self.session.run_task(
                str(args["text"]),
                routine_param=str(args.get("routine_param", "")),
            )
        if name == "canopy_act":
            results = []
            for line in str(args["commands"]).splitlines():
                cmd = parse_command(line)
                if cmd:
                    results.append(await self.session.process_command(cmd, provider_name="mcp"))
            return {"results": results}
        if name == "canopy_decide":
            kind = DecisionKind(str(args["kind"]))
            dec = await self.session.decider.decide(kind, dict(args.get("context") or {}))
            return {
                "kind": dec.kind.value,
                "answer": dec.answer,
                "confidence": dec.confidence,
                "reason": dec.reason,
                "latency_ms": dec.latency_ms,
            }
        if name == "canopy_draw":
            cmd = parse_command(str(args["command"]))
            if cmd is None or not cmd.is_draw:
                raise ValueError("canopy_draw only accepts visual annotation commands")
            return await self.session.process_command(cmd, provider_name="mcp")
        if name == "canopy_undo":
            cmd = parse_command("undo 1")
            assert cmd is not None
            return await self.session.process_command(cmd, provider_name="mcp")
        if name == "canopy_privacy_audit":
            return {"entries": self.session.privacy.audit_log(limit=int(args.get("limit", 50)))}
        if name == "canopy_budget":
            return self.session.budget.report()
        if name == "canopy_set_mode":
            self.session.set_mode(
                ExecutionMode(str(args["mode"])),
                drive_consent=args.get("drive_consent"),
            )
            return {"mode": self.session.mode.value, "drive_consent": self.session.safety.drive_consent}
        if name == "canopy_stop":
            self.session.stop_all()
            return {"stopped": True}
        raise ValueError(f"Unknown MCP tool: {name}")

    async def serve_stdio(self) -> None:
        loop = asyncio.get_running_loop()
        while True:
            line = await loop.run_in_executor(None, sys.stdin.readline)
            if not line:
                break
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            resp = await self.handle_request(req)
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()
