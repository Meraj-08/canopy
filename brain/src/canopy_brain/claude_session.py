"""One API-billed Claude Agent SDK turn. MCP stages a proposal, never executes it."""
import base64
import hashlib
import json
from pathlib import Path

from .acp_task import AcpTaskBridge, TaskRunResult
from .external_claude import resolve_acp_adapter, resolve_claude_binary
from .plan_profile import LockedProfile, checked_build, sandboxed, write_private
from .subscription import SubscriptionError
from .tool_provider_mcp import TOOL_PROPOSE_ACTION

MODEL = "claude-sonnet-5-6"
TOOL = "mcp__canopy__" + TOOL_PROPOSE_ACTION
SDK_HASH = "cae60ea6827d5f9b113c88b911388983fe96e7d565a382bf25904df78ab9d0fc"


def unavailable():
    return SubscriptionError("unavailable", "Check Claude Code 2.1.358, Node, Agent SDK 0.3.232 and your Anthropic API key, or disconnect SDK mode in Models.")


class Profile(LockedProfile):
    route_id = "claude-sdk"
    name = "Claude Code SDK"
    transient = ("home", "work", "tmp")

    def environment(self):
        return {
            "HOME": str(self.root / "home"), "TMPDIR": str(self.tmp_dir),
            "CLAUDE_CODE_TMPDIR": str(self.tmp_dir),
            "CLAUDE_CONFIG_DIR": str(self.root / "home/.claude"),
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1",
            "ENABLE_TOOL_SEARCH": "false", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "512",
            "CLAUDE_CODE_MAX_RETRIES": "0",
            "ANTHROPIC_API_KEY": self.key,
        }


class ClaudeSession(AcpTaskBridge):
    route_id = Profile.route_id
    name = Profile.name
    proposal_only = True
    resolve = staticmethod(lambda binary: resolve_claude_binary(explicit=binary))
    system = ""
    image = None

    @staticmethod
    def checked(binary):
        return checked_build(binary, size=339743312,
                             digest="3d2258f595959d3fc8034b80c91dde095774637dbaddc791b21f5013c35e1763")

    async def open_profile(self):
        return await Profile.acquire(self._profile_base)

    def command(self, binary, profile, mcp, ports):
        adapter = resolve_acp_adapter()
        if not adapter or not self.key or Path("/Library/Application Support/ClaudeCode").exists():
            raise unavailable()
        sdk = Path(adapter[0]).resolve().parents[1] / "node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs"
        node = next((p for p in ("/opt/homebrew/bin/node", "/usr/local/bin/node") if Path(p).is_file()), None)
        if not node or not sdk.is_file() or hashlib.sha256(sdk.read_bytes()).hexdigest() != SDK_HASH:
            raise unavailable()
        profile.wipe()
        profile._make(profile.tmp_dir, profile.work_dir, profile.root / "home")
        profile.key = self.key
        config = profile.tmp_dir / "mcp.json"
        server = dict(type="http", url=mcp.url, headers={"Authorization": "Bearer " + mcp.token})
        write_private(config, json.dumps({"mcpServers": {"canopy": server}}))
        self.config = dict(sdk=str(sdk), model=MODEL, server=str(config),
            command=sandboxed(binary, route_id=self.route_id, provider_home=profile.root,
                              turn_dir=profile.work_dir, loopback_ports=ports,
                              allow_network_https=self._offline_endpoint is None),
            settings={"disableAllHooks": True, "enabledPlugins": {
                f"cc-plugin-{name}@builtin": False
                for name in ("agents-md", "privacy", "plugin-authoring", "flag-gate", "flag", "verbs")
            }})
        return node, str(Path(__file__).with_suffix(".mjs"))

    def auth_method(self, offered):
        raise unavailable()

    def classify(self, code, message):
        return unavailable()

    async def _drive(self, proc, profile, mcp, prompt, model):
        def send(data):
            proc.stdin.write(json.dumps(data).encode() + b"\n")
        send(self.config)
        if await proc.stdout.readline() != b'{"ready":true}\n':
            raise unavailable()
        self._check_stopped()
        self.before_send()
        self._prompted = True
        send(dict(prompt=prompt, system=self.system, image=base64.b64encode(self.image).decode() if self.image else None))
        proc.stdin.close()
        session = None
        proposal = None
        async for line in proc.stdout:
            self._check_stopped()
            event = json.loads(line)
            kind = event.get("type")
            if not session:
                session = event.get("session_id")
                if (not session or kind != "system" or event.get("subtype") != "init"
                        or event.get("tools") != [TOOL] or event.get("model") != MODEL
                        or event.get("apiKeySource") != "ANTHROPIC_API_KEY"
                        or event.get("permissionMode") != "dontAsk"
                        or any(event.get(k) != [] for k in ("skills", "plugins", "slash_commands"))
                        or event.get("mcp_servers") != [
                            {"name": "canopy", "status": "connected", "source": "dynamic"}]):
                    raise unavailable()
                continue
            if event.get("session_id") != session or kind not in ("assistant", "user", "result"):
                raise unavailable()
            if kind == "assistant":
                message = event["message"]
                if message.get("model") != MODEL:
                    raise unavailable()
                for part in message["content"]:
                    if part["type"] in ("thinking", "text", "redacted_thinking"):
                        continue
                    if (part["type"] != "tool_use" or part.get("name") != TOOL or proposal is not None
                            or set(part["input"]) != {"action"}):
                        raise unavailable()
                    proposal = part["input"]["action"]
            if kind == "result":
                # Claude stops at maxTurns after MCP acknowledges the staged command.
                # Never request a second inference to interpret the tool result.
                models = event.get("modelUsage", {})
                if (event.get("subtype") != "error_max_turns" or event.get("stop_reason") != "tool_use"
                        or event.get("terminal_reason") != "max_turns" or event.get("permission_denials") != []
                        or event.get("safety_stops") != 0 or list(models) != [MODEL]
                        or models[MODEL].get("provider") != "firstParty"
                        or not proposal or self.staged != [proposal] or proposal.splitlines() != [proposal]):
                    raise unavailable()
                return TaskRunResult(proposal, None, mcp.audit, "proposal", event["usage"])
        raise unavailable()

    async def plan(self, key, prompt, system, image, before_send):
        self.key, self.image, self.before_send = key, image, before_send
        self.system = system + (
            "\nUse canopy_propose_action exactly once. Put ONE complete Canopy command line "
            "including its arguments in action, even for an answer. Omit target and detail. "
            "This only stages a proposal. Canopy checks permissions and execution."
        )
        self.staged = []

        def stage(action, target, detail):
            if target or detail or self.staged:
                raise ValueError("Expected one command")
            self.staged.append(action)
            return "Staged for validation"

        return await self.run_task(task_prompt=prompt, model=MODEL, on_propose_action=stage)
