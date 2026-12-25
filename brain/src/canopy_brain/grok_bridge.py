"""Runs one Canopy task in the user's unmodified Grok Build CLI (grok 1.0.116)."""
from __future__ import annotations

from typing import Any

from .acp_task import AcpTaskBridge
from .grok_profile import ROUTE_ID, GrokProfile, checked_binary, sandbox_command
from .subscription import SubscriptionError
from .subscription_grok import choose_auth_method, classify_acp_error, resolve_grok_binary
from .tool_provider_mcp import ALLOWED_TOOLS, ToolProviderMCPServer


class GrokToolBridge(AcpTaskBridge):
    route_id = ROUTE_ID
    name = "Grok"
    tool_names = frozenset(ALLOWED_TOOLS) | {f"mcp__canopy__{tool}" for tool in ALLOWED_TOOLS}

    def resolve(self, binary: str | None) -> str | None:
        return resolve_grok_binary(binary)

    def checked(self, binary: str) -> bool:
        return checked_binary(binary)

    async def open_profile(self) -> GrokProfile:
        return await GrokProfile.acquire(self._profile_base)

    def command(self, binary: str, profile: GrokProfile, mcp: ToolProviderMCPServer, ports: list[int]) -> tuple[str, ...]:
        profile.prepare()
        return (*sandbox_command(binary, profile, allow_https=self._offline_endpoint is None, loopback_ports=ports),
                *profile.acp_args(base_url=self._offline_endpoint))

    def auth_method(self, offered: set[str]) -> str | None:
        if self._offline_endpoint is not None:
            return None  # The fake local provider takes a placeholder key.
        method = choose_auth_method(offered)
        if method is None:
            raise SubscriptionError("auth_required", "Sign in to Grok first.")
        return method

    def classify(self, code: int | None, message: str) -> SubscriptionError:
        return classify_acp_error(code, message)

    def mcp_servers(self, mcp: ToolProviderMCPServer) -> list[dict[str, Any]]:
        return [{"type": "http", "name": "canopy", "url": mcp.url,
                 "headers": [{"name": "Authorization", "value": f"Bearer {mcp.token}"}]}]
