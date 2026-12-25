"""OpenAI Codex subscription adapter over the official ``codex app-server`` protocol.

Live launches require the tested binary, OS, sandbox and verified local settings.
OpenAI-side tools cannot be inspected. Account setup uses device codes only.
- Subscription identity verification via ``account/read`` (requires
  ``account.type == "chatgpt"``; rejects ``apiKey`` and strips ambient API-key
  environment variables so metered API fallback cannot occur silently).
- Live quota and overage-safety verification via ``account/rateLimits/read``
  (requires available quota and explicit provider billing consent when costs are unknown).
- Dynamic model discovery via paginated ``model/list`` with ``inputModalities``.
- Isolated, planner-only inference via ephemeral ``thread/start`` + ``turn/start``
  in a fresh ``0o700`` temporary directory with ``sandbox="read-only"``,
  per-server disablement, ``web_search="disabled"``, exact model pin verification,
  and immediate abort on any tool item or approval/tool server request.

Official references verified:
- https://developers.openai.com/codex/app-server
- https://developers.openai.com/codex/auth
- https://developers.openai.com/codex/cli/reference
- https://developers.openai.com/codex/noninteractive
- https://github.com/openai/codex/tree/main/codex-rs/app-server
- https://github.com/agentclientprotocol/codex-acp/blob/main/docs/authentication.md
- https://github.com/agentclientprotocol/codex-acp/blob/main/docs/auth-status.md
- https://learn.chatgpt.com/docs/pricing?codex-pricing-plans=individual

Never reads ``auth.json`` or OS keychains, never extracts tokens, never uses
unofficial OAuth, and never silently falls back to metered API billing.
"""

from __future__ import annotations

import asyncio
import json
import math
import os
import platform
import signal
import sys
import tempfile
import time
import webbrowser
from contextlib import suppress
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Protocol
from urllib.parse import urlparse

from . import codex_inventory
from .plan_proxy import PlanProxy
from .provider_routes import Billing, Capability, Identity, ModelOffer, RouteEvidence

from .codex_profile import Profile, checked_binary, profile_is_private
from .subscription import (
    SubscriptionError, finish_cleanup, image_mime_type, plan_isolation_verified, tools_unverified, within,
)


ROUTE_ID = "codex-acp"
SUPPORTED_ROUTE_IDS: tuple[str, ...] = (
    "codex-acp",
    "codex-app-server",
    "codex-subscription",
)

OFFICIAL_DOCS: tuple[str, ...] = (
    "https://developers.openai.com/codex/app-server",
    "https://developers.openai.com/codex/auth",
    "https://developers.openai.com/codex/cli/reference",
    "https://developers.openai.com/codex/noninteractive",
    "https://github.com/openai/codex/tree/main/codex-rs/app-server",
    "https://github.com/agentclientprotocol/codex-acp/blob/main/docs/authentication.md",
    "https://github.com/agentclientprotocol/codex-acp/blob/main/docs/auth-status.md",
    "https://learn.chatgpt.com/docs/pricing?codex-pricing-plans=individual",
)

CLIENT_INFO: dict[str, str] = {
    "name": "canopy",
    "title": "Canopy",
    "version": "2.0.0",
}

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
_MAX_STREAM_LINE_BYTES = 8 * 1024 * 1024
_MAX_MODEL_PAGES = 20

_ALLOWED_AUTH_HOSTS: frozenset[str] = frozenset({
    "auth.openai.com",
    "chatgpt.com",
    "chat.openai.com",
    "openai.com",
})

_FORBIDDEN_ENV_KEYS: frozenset[str] = frozenset({
    "OPENAI_API_KEY",
    "CODEX_API_KEY",
    "OPENAI_BASE_URL",
    "OPENAI_API_BASE",
    "OPENAI_ORG_ID",
    "OPENAI_ORGANIZATION",
    "OPENAI_PROJECT",
    "OPENAI_PROJECT_ID",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "OPENROUTER_API_KEY",
})

_PRESERVED_ENV_KEYS: tuple[str, ...] = (
    "HOME",
    "USER",
    "LOGNAME",
    "TMPDIR",
    "TEMP",
    "TMP",
    "LANG",
    "TERM",
    "TZ",
    "CODEX_HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_CACHE_HOME",
    "XDG_STATE_HOME",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "REQUESTS_CA_BUNDLE",
    "NODE_EXTRA_CA_CERTS",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "no_proxy",
)

_KNOWN_USER_BIN_DIRS: tuple[str, ...] = (
    ".local/bin",
    ".npm-global/bin",
    ".npm/bin",
    ".bun/bin",
    ".volta/bin",
    ".cargo/bin",
)
_KNOWN_SYSTEM_BIN_DIRS: tuple[str, ...] = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/opt/local/bin",
    "/usr/bin",
    "/bin",
)

# ThreadItem types that imply tool execution, file edits, shell commands,
# network browsing, or sub-agent work — all forbidden in planner-only mode.
FORBIDDEN_CODEX_ITEM_TYPES: frozenset[str] = frozenset({
    "commandExecution",
    "fileChange",
    "mcpToolCall",
    "dynamicToolCall",
    "webSearch",
    "collabAgentToolCall",
    "imageGeneration",
    "imageView",
    "subAgentActivity",
})


@dataclass(frozen=True, slots=True)
class CodexQuotaAssessment:
    """Normalized quota and overage-safety reading from ``account/rateLimits/read``."""

    quota_available: bool | None
    no_paid_fallback: bool
    plan_type: str | None = None
    primary_used_percent: float | None = None
    secondary_used_percent: float | None = None
    rate_limit_reached: bool = False
    reset_at: int | None = None


@dataclass(frozen=True, slots=True)
class CodexLoginResult:
    """Result of an interactive ChatGPT browser or device-code login flow."""

    route_id: str
    mode: str
    login_id: str | None
    auth_url: str | None = None
    user_code: str | None = None
    completed: bool = True


class CodexRpcError(RuntimeError):
    """Internal JSON-RPC error returned by ``codex app-server``."""

    def __init__(self, code: int, message: str, data: Any = None) -> None:
        super().__init__(f"codex rpc error {code}")
        self.code = code
        self.raw_message = message
        self.data = data


class CodexTransport(Protocol):
    """Line-oriented bidirectional transport to a ``codex app-server`` process."""

    async def send_line(self, line: str) -> None: ...

    async def recv_line(self) -> str | None: ...

    async def aclose(self) -> None: ...


BrowserOpener = Callable[[str], Awaitable[None]]
DeviceCodeCallback = Callable[[str, str], Awaitable[None]]
TransportFactory = Callable[[str, dict[str, str], str], Awaitable[CodexTransport]]


def resolve_codex_binary(
    *,
    env: Mapping[str, str] | None = None,
    home: Path | None = None,
    extra_dirs: Sequence[str | Path] = (),
) -> str | None:
    """Locate the installed ``codex`` binary across PATH and macOS GUI install dirs."""
    effective_env = os.environ if env is None else env
    home_dir = Path.home() if home is None else Path(home)

    search_dirs: list[Path] = []
    seen: set[str] = set()

    def _add(raw: str | Path) -> None:
        text = str(raw).strip()
        if not text or text in seen:
            return
        seen.add(text)
        search_dirs.append(Path(text))

    for item in extra_dirs:
        _add(item)
    for part in effective_env.get("PATH", "").split(os.pathsep):
        _add(part)
    for rel in _KNOWN_USER_BIN_DIRS:
        _add(home_dir / rel)
    for sys_dir in _KNOWN_SYSTEM_BIN_DIRS:
        _add(sys_dir)

    for directory in search_dirs:
        candidate = directory / "codex"
        try:
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
        except OSError:
            continue
    return None


def build_isolated_env(
    binary_path: str,
    *,
    base_env: Mapping[str, str] | None = None,
    codex_home: str | Path | None = None,
    home: Path | None = None,
) -> dict[str, str]:
    """Build a minimal child env with API-key billing overrides stripped."""
    source = os.environ if base_env is None else base_env
    home_dir = Path.home() if home is None else Path(home)
    env: dict[str, str] = {}

    for key in _PRESERVED_ENV_KEYS:
        value = source.get(key)
        if value is not None:
            env[key] = value
    for key, value in source.items():
        if key.startswith("LC_") and key not in _FORBIDDEN_ENV_KEYS:
            env[key] = value

    # Explicitly guarantee no ambient API key / gateway env var survives.
    for forbidden in _FORBIDDEN_ENV_KEYS:
        env.pop(forbidden, None)

    if codex_home is not None:
        env["CODEX_HOME"] = os.path.realpath(str(codex_home))
    if "HOME" in env:
        env["HOME"] = os.path.realpath(env["HOME"])

    path_parts: list[str] = []
    seen: set[str] = set()

    def _add_path(item: str | Path) -> None:
        text = str(item).strip()
        if not text or text in seen:
            return
        seen.add(text)
        path_parts.append(text)

    if binary_path:
        _add_path(Path(binary_path).parent)
    for rel in _KNOWN_USER_BIN_DIRS:
        _add_path(home_dir / rel)
    for sys_dir in _KNOWN_SYSTEM_BIN_DIRS:
        _add_path(sys_dir)
    for part in source.get("PATH", "").split(os.pathsep):
        _add_path(part)

    env["PATH"] = os.pathsep.join(path_parts)
    return env


def validate_auth_url(url: str) -> str:
    """Ensure a login URL uses HTTPS on an official OpenAI / ChatGPT host."""
    cleaned = url.strip()
    parsed = urlparse(cleaned)
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https" or not host:
        raise SubscriptionError("auth_failed", "Provider returned an invalid sign-in URL.")
    allowed = host in _ALLOWED_AUTH_HOSTS or any(
        host.endswith(f".{domain}") for domain in ("openai.com", "chatgpt.com")
    )
    if not allowed:
        raise SubscriptionError("auth_failed", "Provider returned an untrusted sign-in host.")
    return cleaned


async def default_open_browser(url: str) -> None:
    """Open a validated HTTPS authentication URL in the user's default browser."""
    safe_url = validate_auth_url(url)
    if sys.platform == "darwin":
        proc = await asyncio.create_subprocess_exec(
            "open",
            safe_url,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL,
        )
        rc = await proc.wait()
        if rc != 0:
            raise SubscriptionError("auth_failed", "Could not open the browser for Codex sign-in.")
        return
    opened = await asyncio.to_thread(webbrowser.open, safe_url)
    if not opened:
        raise SubscriptionError("auth_failed", "Could not open the browser for Codex sign-in.")


def _parse_used_percent(window: Any) -> float | None:
    if not isinstance(window, Mapping):
        return None
    raw = window.get("usedPercent")
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        return None
    val = float(raw)
    if not math.isfinite(val) or val < 0.0 or val > 100.0:
        return None
    return val


def evaluate_rate_limits(payload: Any) -> CodexQuotaAssessment:
    """Assess included quota availability and no-paid-fallback from ``account/rateLimits/read``."""
    if not isinstance(payload, Mapping):
        return CodexQuotaAssessment(quota_available=None, no_paid_fallback=False)

    buckets: list[Mapping[str, Any]] = []
    primary_bucket = payload.get("rateLimits")
    if isinstance(primary_bucket, Mapping):
        buckets.append(primary_bucket)
    by_id = payload.get("rateLimitsByLimitId")
    if isinstance(by_id, Mapping):
        codex_bucket = by_id.get("codex")
        if isinstance(codex_bucket, Mapping) and codex_bucket is not primary_bucket:
            buckets.append(codex_bucket)

    if not buckets:
        return CodexQuotaAssessment(quota_available=None, no_paid_fallback=False)

    plan_type: str | None = None
    primary_pct: float | None = None
    secondary_pct: float | None = None
    reached = False
    spend_blocked = False
    saw_valid_window = False
    resets: list[int] = []

    for bucket in buckets:
        if plan_type is None and isinstance(bucket.get("planType"), str):
            stripped = bucket["planType"].strip()
            if stripped:
                plan_type = stripped

        reached_type = bucket.get("rateLimitReachedType")
        if isinstance(reached_type, str) and reached_type.strip():
            reached = True
        if bucket.get("spendControlReached") is True:
            reached = True
            spend_blocked = True

        p_pct = _parse_used_percent(bucket.get("primary"))
        s_pct = _parse_used_percent(bucket.get("secondary"))
        for window, percent in (("primary", p_pct), ("secondary", s_pct)):
            if percent is not None and percent >= 100:
                timestamp = bucket[window].get("resetsAt")
                if type(timestamp) is int and 0 < timestamp < 253402300800:
                    resets.append(timestamp)
        if p_pct is not None:
            saw_valid_window = True
            if primary_pct is None or p_pct > primary_pct:
                primary_pct = p_pct
            if p_pct >= 100.0:
                reached = True
        if s_pct is not None:
            saw_valid_window = True
            if secondary_pct is None or s_pct > secondary_pct:
                secondary_pct = s_pct
            if s_pct >= 100.0:
                reached = True

    if reached:
        quota_available: bool | None = False
    elif saw_valid_window:
        quota_available = True
    else:
        quota_available = None

    # App Server publishes credit balances, while automatic reload is a separate
    # setting. A zero balance cannot establish that a request stays within plan.
    no_paid_fallback = False
    return CodexQuotaAssessment(
        quota_available=quota_available,
        no_paid_fallback=no_paid_fallback,
        plan_type=plan_type,
        primary_used_percent=primary_pct,
        secondary_used_percent=secondary_pct,
        rate_limit_reached=reached,
        # A window reset cannot establish when a separate spend block clears.
        reset_at=None if spend_blocked else max(resets, default=None),
    )


def parse_model_offers(entries: Sequence[Any]) -> tuple[ModelOffer, ...]:
    """Normalize ``model/list`` items into verified ``ModelOffer`` entries."""
    offers: list[ModelOffer] = []
    seen: set[str] = set()
    for entry in entries:
        if not isinstance(entry, Mapping):
            continue
        if entry.get("hidden") is True:
            continue
        raw_id = entry.get("model") or entry.get("id")
        if not isinstance(raw_id, str):
            continue
        model_id = raw_id.strip()
        if not model_id or model_id in seen:
            continue
        seen.add(model_id)

        modalities = entry.get("inputModalities")
        caps: set[Capability] = {Capability.STREAMING}
        if isinstance(modalities, list) and modalities:
            lowered = {str(m).strip().lower() for m in modalities if isinstance(m, str)}
            if "text" in lowered:
                caps.add(Capability.TEXT)
            if "image" in lowered:
                caps.add(Capability.IMAGE_INPUT)
        else:
            # Codex text models always support text input even on builds that omit inputModalities.
            caps.add(Capability.TEXT)

        offers.append(
            ModelOffer(
                model=model_id,
                capabilities=frozenset(caps),
                exact_model=True,
            )
        )
    return tuple(offers)


def classify_codex_error(
    *,
    message: str = "",
    codex_error_info: Any = None,
    additional_details: str = "",
    rpc_code: int | None = None,
) -> SubscriptionError:
    """Map Codex RPC / turn errors to sanitized, provider-independent ``SubscriptionError``."""
    info_text = ""
    if isinstance(codex_error_info, str):
        info_text = codex_error_info
    elif codex_error_info is not None:
        try:
            info_text = json.dumps(codex_error_info, sort_keys=True)
        except TypeError:
            info_text = str(codex_error_info)

    combined = f"{info_text} {message} {additional_details}".lower()

    if any(
        marker in combined
        for marker in (
            "unauthorized",
            "token_revoked",
            "401",
            "not logged in",
            "login required",
            "authentication",
            "invalid_grant",
            "re-authenticate",
        )
    ):
        return SubscriptionError(
            "auth_required",
            "Sign in with your ChatGPT subscription in Codex.",
        )

    if any(
        marker in combined
        for marker in (
            "usagelimitexceeded",
            "usage_limit",
            "usage limit",
            "rate_limit",
            "rate limit",
            "ratelimit",
            "too many requests",
            "429",
            "quota",
            "credits_depleted",
            "spend_control",
            "spendcontrol",
            "limit reached",
        )
    ):
        return SubscriptionError(
            "quota_exhausted",
            "Codex included subscription quota is exhausted.",
        )

    if any(
        marker in combined
        for marker in (
            "payment_required",
            "402",
            "billing",
            "overage",
            "add credits",
            "extra credits",
        )
    ):
        return SubscriptionError(
            "billing_unverified",
            "Codex reported a billing or overage requirement.",
        )

    if any(
        marker in combined
        for marker in (
            "model_not_found",
            "unknown model",
            "unsupported model",
            "invalid model",
        )
    ):
        return SubscriptionError(
            "model_unverified",
            "The requested Codex model is unavailable on this account.",
        )

    if rpc_code == -32601:
        return SubscriptionError(
            "unavailable",
            "Installed Codex CLI does not support the required app-server method.",
        )

    return SubscriptionError(
        "inference_failed",
        "Codex could not complete the planner request.",
    )


def _build_planner_developer_instructions(system: str) -> str:
    boundary = (
        "PLANNER-ONLY ISOLATION BOUNDARY: Output Canopy planner commands as plain text only. "
        "Do not run shell commands, do not read or edit files, do not browse the web, and do not "
        "invoke MCP or tool calls."
    )
    cleaned = system.strip()
    if not cleaned:
        return boundary
    return f"{cleaned}\n\n{boundary}"


_DISABLED_FEATURES = (
    "sleep_tool", "goals", "apps", "plugins", "remote_plugin", "hooks", "browser_use", "browser_use_external",
    "browser_use_full_cdp_access", "in_app_browser", "computer_use", "image_generation",
    "shell_tool", "shell_snapshot", "unified_exec", "view_image", "multi_agent", "memories",
    "skill_mcp_dependency_install", "skill_search", "code_mode_host", "tool_suggest",
    "web_search_cached", "web_search_request", "standalone_web_search", "enable_mcp_apps",
    "codex_apps_mcp_2026_07_28", "in_app_local_automation", "workspace_dependencies",
)


# Exact 0.164.0 config/read values outside the per-thread feature overrides.
_EXPECTED_FEATURES = {
    **dict.fromkeys(_DISABLED_FEATURES, False),
    "multi_agent_v2": {"enabled": False, "disable_native_tools": True},
    "network_proxy": None,
    "api_key_cyber_access_programs": True,
    "api_key_model_discovery": True,
    "auth_elicitation": True,
    "background_paginated_rollout_migration": False,
    "mcp_2026_07_28": False,
    "mentions_v2": True,
    "remote_control": False,
    "windows_sandbox_service": False,
}
_EXPECTED_SETTINGS = {
    "apps": None, "tools": {"web_search": None}, "plugins": {}, "notify": None, "hooks": None,
    "browser_use": None, "computer_use": None, "web_search": "disabled",
    "cli_auth_credentials_store": "file", "experimental_use_unified_exec_tool": None,
    "include_apps_instructions": False, "skills": {"bundled": {"enabled": False}, "include_instructions": False},
    "allow_login_shell": False, "include_permissions_instructions": False,
    "include_collaboration_mode_instructions": False,
}

# Repeat the sandbox and local endpoint checks before changing either pin.
_SANDBOX_MACOS = "27.3"
_CODEX_VERSION = "0.164.0"
_SANDBOX = """
(version 1)
(deny default)
(import "dyld-support.sb")
(allow process-exec (literal (param "PROGRAM")))
(allow file-read* file-map-executable
    (literal (param "PROGRAM")) (subpath "/System/Library") (subpath "/usr/lib"))
(allow file-read* (subpath "/private/var/db/dyld") (literal "/dev/random")
    (literal "/dev/urandom") (literal "/dev/null"))
(allow file-read* file-write* (subpath (param "PRIVATE")))
(allow sysctl-read)
(allow file-read-metadata (path-ancestors (param "PRIVATE")))
(allow file-read-metadata (subpath "/private/etc") (subpath "/Library") (literal "/etc") (literal "/tmp") (literal "/var") (literal "/usr") (literal "/bin") (literal "/usr/bin") (literal "/private/tmp") (literal "/private/var") (literal "/dev"))
(deny user-preference-read user-preference-write)
(allow user-preference-read (preference-domain "com.openai.codex"))
(allow mach-lookup (global-name "com.apple.cfprefsd.daemon")
                   (global-name "com.apple.cfprefsd.agent"))
(allow ipc-posix-shm-read* (ipc-posix-name-prefix "apple.cfprefs."))
"""


def _sandbox_command(binary: str, private: str, *, proxy_port: int | None = None) -> tuple[str, ...]:
    if (sys.platform != "darwin" or platform.mac_ver()[0] != _SANDBOX_MACOS
            or not os.access("/usr/bin/sandbox-exec", os.X_OK)):
        raise tools_unverified(ROUTE_ID)
    profile = _SANDBOX
    if proxy_port is not None:
        if type(proxy_port) is not int or not 1024 <= proxy_port <= 65535:
            raise tools_unverified(ROUTE_ID)
        profile += f'(allow network-outbound (remote tcp "localhost:{proxy_port}"))\n'
    program = str(Path(binary).resolve())
    return ("/usr/bin/sandbox-exec", "-D", f"PROGRAM={program}", "-D",
            f"PRIVATE={Path(private).resolve()}", "-p", profile, program)


def _thread_config(servers: frozenset[str]) -> dict[str, Any]:
    # An empty table merges with inherited configuration. Disable each exact
    # key in the thread itself, never interpolate a server name into TOML.
    return {
        "features": dict.fromkeys(_DISABLED_FEATURES, False),
        "mcp_servers": {name: {"enabled": False} for name in servers},
        "web_search": "disabled",
    }


def _planner_thread(cwd, model, system, servers):
    return {
        "cwd": cwd,
        "model": model,
        "modelProvider": "openai",
        "ephemeral": True,
        "approvalPolicy": "on-request",
        "approvalsReviewer": "user",
        "sandbox": "read-only",
        "experimentalRawEvents": True, "environments": [], "allowProviderModelFallback": False,
        "developerInstructions": _build_planner_developer_instructions(system),
        "config": _thread_config(servers),
    }


def _planner_turn(thread_id, model, input_items):
    return {
        "threadId": thread_id,
        "model": model,
        "approvalPolicy": "on-request",
        "approvalsReviewer": "user",
        "sandboxPolicy": {"type": "readOnly"},
        "input": input_items,
    }


def _real_home(base_env: Mapping[str, str] | None = None) -> str:
    raw = (base_env or {}).get("HOME") or os.environ.get("HOME") or str(Path.home())
    return os.path.realpath(raw)


def _kill_process_group(proc: asyncio.subprocess.Process) -> None:
    if proc.returncode is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
        if pgid == proc.pid:
            os.killpg(pgid, signal.SIGKILL)
            return
    except (ProcessLookupError, PermissionError, OSError):
        pass
    try:
        proc.kill()
    except ProcessLookupError:
        pass


class SubprocessCodexTransport:
    """Async subprocess stdio transport for ``codex app-server --listen stdio://``."""

    def __init__(
        self,
        proc: asyncio.subprocess.Process,
        proxy: PlanProxy | None = None,
        *,
        sandboxed: bool = True,
    ) -> None:
        self._proxy = proxy
        self._proc = proc
        self.sandboxed = sandboxed
        self._closed = False
        self._stderr_drain: asyncio.Task[None] | None = None
        if proc.stderr is not None:
            self._stderr_drain = asyncio.create_task(self._drain_stderr(proc.stderr))

    @staticmethod
    async def _drain_stderr(stream: asyncio.StreamReader) -> None:
        try:
            while await stream.read(4096):
                pass
        except asyncio.CancelledError:
            raise
        except Exception:
            return

    @classmethod
    async def spawn(
        cls,
        binary_path: str,
        env: dict[str, str],
        cwd: str,
        *,
        proxy: PlanProxy | None = None,
        sandboxed: bool = True,
    ) -> SubprocessCodexTransport:
        if sandboxed:
            if proxy is not None and not proxy.active:
                raise tools_unverified(ROUTE_ID)
            command = _sandbox_command(binary_path, cwd, proxy_port=proxy.port if proxy else None)
            if proxy is not None:
                env = {**env, "HTTPS_PROXY": proxy.url}
        else:
            if proxy is not None:
                raise tools_unverified(ROUTE_ID)
            command = (str(Path(binary_path).resolve()),)
        args = [
            "app-server",
            "--listen",
            "stdio://",
            "--strict-config",
            "-c",
            'model_provider="openai"',
            "-c", "features.multi_agent_v2={enabled=false,disable_native_tools=true}",
            "-c", "tools.experimental_request_user_input.enabled=false",
            "-c", "skills.bundled.enabled=false",
            "-c", "skills.include_instructions=false",
            "-c", "include_permissions_instructions=false",
            "-c", "include_collaboration_mode_instructions=false",
            "-c", "history.persistence=\"none\"",
            "-c", 'web_search="disabled"',
            "-c", 'cli_auth_credentials_store="file"',
            "-c", "allow_login_shell=false",
            "-c", "include_apps_instructions=false",
        ]
        for feature in _DISABLED_FEATURES:
            args.extend(("-c", f"features.{feature}=false"))
        try:
            launch = proxy.spawn if proxy is not None else asyncio.create_subprocess_exec
            proc = await launch(
                *command,
                *args,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=cwd,
                env=env,
                start_new_session=True,
                limit=_MAX_STREAM_LINE_BYTES,
            )
        except OSError as exc:
            raise SubscriptionError(
                "unavailable",
                "Could not start the Codex app-server executable.",
            ) from exc
        return cls(proc, proxy, sandboxed=sandboxed)

    def kill(self) -> None:
        if isinstance(self._proxy, PlanProxy):
            self._proxy.abort()
        _kill_process_group(self._proc)

    async def send_line(self, line: str) -> None:
        if self._proxy is not None and not self._proxy.active:
            raise tools_unverified(ROUTE_ID)
        if self._closed or self._proc.stdin is None:
            raise SubscriptionError("unavailable", "Codex app-server connection is closed.")
        payload = (line.rstrip("\r\n") + "\n").encode("utf-8")
        try:
            self._proc.stdin.write(payload)
            await self._proc.stdin.drain()
        except (BrokenPipeError, ConnectionResetError, OSError) as exc:
            raise SubscriptionError("unavailable", "Codex app-server connection closed.") from exc

    async def recv_line(self) -> str | None:
        if self._proc.stdout is None:
            return None
        try:
            raw = await self._proc.stdout.readline()
        except ValueError as exc:
            raise SubscriptionError(
                "unavailable",
                "Codex app-server emitted an oversized protocol frame.",
            ) from exc
        if not raw:
            if self._proxy and self._proxy.refused:
                raise SubscriptionError("host_refused", f"Canopy stopped Codex at {sorted(self._proxy.refused)[0]}.")
            return None
        return raw.decode("utf-8", errors="replace").rstrip("\r\n")

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        try:
            # A stopped proxy means kill() or a refused host: no more time for Codex.
            if self._proxy is None or self._proxy.active:
                await self._finish_process()
        finally:
            if self._proxy is not None:
                await self._proxy.aclose()  # Kills Codex if it is still running.
            self._close_stdin()
        if self._stderr_drain is not None:
            self._stderr_drain.cancel()
            await asyncio.wait({self._stderr_drain})  # Unlike awaiting it, this never hides a Stop.

    def _close_stdin(self) -> None:
        if self._proc.stdin is not None:
            try:
                self._proc.stdin.close()
            except OSError:
                pass

    async def _finish_process(self) -> None:
        """Let Codex save a token refresh. Its connection stays open meanwhile.

        Stay well inside the two seconds after which the app kills this helper
        and could leave Codex behind.
        """
        self._close_stdin()
        if self._proc.returncode is not None:
            return
        try:
            await within(0.4, self._proc.wait())
        except asyncio.TimeoutError:
            try:
                self._proc.terminate()
            except ProcessLookupError:
                pass
            try:
                await within(0.6, self._proc.wait())
            except asyncio.TimeoutError:
                _kill_process_group(self._proc)
                await self._proc.wait()


class CodexAppServerClient:
    """Correlated NDJSON JSON-RPC client for one ``codex app-server`` connection."""

    def __init__(self, transport: CodexTransport) -> None:
        self._transport = transport
        self.offline_fixture = getattr(transport, "offline_fixture", False) is True
        self._next_id = 0
        self._pending: dict[int, asyncio.Future[Any]] = {}
        self._notifications: asyncio.Queue[tuple[str, dict[str, Any]] | None] = asyncio.Queue()
        self._server_requests: list[tuple[Any, str]] = []
        self.tool_event_seen = False
        self.turn_requested = False
        self.turn_started = False
        self.response_completed = False
        self._write_lock = asyncio.Lock()
        self._closed = False
        self._reader_task = asyncio.create_task(self._read_loop())

    @property
    def server_requests_seen(self) -> list[tuple[Any, str]]:
        return list(self._server_requests)

    def drain_notifications(self) -> None:
        while not self._notifications.empty():
            try:
                item = self._notifications.get_nowait()
            except asyncio.QueueEmpty:
                break
            if item is None:
                # Re-enqueue EOF sentinel so readers observe closure.
                self._notifications.put_nowait(None)
                break

    async def _send_frame(self, frame: dict[str, Any]) -> None:
        encoded = json.dumps(frame, separators=(",", ":"))
        async with self._write_lock:
            await self._transport.send_line(encoded)

    async def request(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        timeout_s: float = 15.0,
    ) -> Any:
        if self._closed:
            raise SubscriptionError("unavailable", "Codex app-server connection is closed.")
        self._next_id += 1
        req_id = self._next_id
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[Any] = loop.create_future()
        self._pending[req_id] = fut

        frame: dict[str, Any] = {"id": req_id, "method": method}
        if params is not None:
            frame["params"] = params

        try:
            await self._send_frame(frame)
            return await within(timeout_s, fut)
        except asyncio.TimeoutError as exc:
            self._pending.pop(req_id, None)
            raise SubscriptionError("timeout", "Codex app-server request timed out.") from exc
        except BaseException:
            self._pending.pop(req_id, None)
            raise

    async def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        frame: dict[str, Any] = {"method": method}
        if params is not None:
            frame["params"] = params
        await self._send_frame(frame)

    async def next_notification(self, *, timeout_s: float) -> tuple[str, dict[str, Any]] | None:
        try:
            return await within(timeout_s, self._notifications.get())
        except asyncio.TimeoutError as exc:
            raise SubscriptionError("timeout", "Codex app-server timed out waiting for event.") from exc

    def _stop_on_tool(self) -> bool:
        self.tool_event_seen = True
        if isinstance(self._transport, SubprocessCodexTransport):
            self._transport.kill()
            return True
        return False

    async def _reject_server_request(self, req_id: Any, method: str) -> None:
        self._server_requests.append((req_id, method))
        reply = {
            "id": req_id,
            "error": {
                "code": -32000,
                "message": "Tools and approvals are disabled for planner-only inference.",
            },
        }
        try:
            await self._send_frame(reply)
        except Exception:
            pass
        await self._notifications.put(
            ("__canopy_server_request__", {"method": method})
        )

    async def _read_loop(self) -> None:
        try:
            while True:
                line = await self._transport.recv_line()
                if line is None:
                    break
                if not line.strip():
                    continue
                try:
                    frame = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(frame, dict):
                    continue

                has_id = "id" in frame and frame["id"] is not None
                method = frame.get("method")

                if has_id and isinstance(method, str) and method:
                    # Server->client request (e.g., command/file/MCP approval or tool call).
                    if self._stop_on_tool():
                        await self._notifications.put(("__canopy_server_request__", {}))
                        break
                    await self._reject_server_request(frame["id"], method)
                    continue

                if has_id:
                    req_id = frame["id"]
                    if isinstance(req_id, int):
                        fut = self._pending.pop(req_id, None)
                        if fut is not None and not fut.done():
                            err = frame.get("error")
                            if isinstance(err, dict):
                                code = int(err.get("code", -32000))
                                msg = str(err.get("message", ""))
                                fut.set_exception(CodexRpcError(code, msg, err.get("data")))
                            else:
                                fut.set_result(frame.get("result"))
                    continue

                if isinstance(method, str) and method:
                    raw_params = frame.get("params")
                    params = raw_params if isinstance(raw_params, dict) else {}
                    if method == "turn/started":
                        if self.turn_started or self.response_completed:
                            self.tool_event_seen = True
                        self.turn_started = True
                    elif method == "rawResponse/completed":
                        if self.response_completed:
                            self.tool_event_seen = True
                        self.response_completed = True
                    elif self.response_completed and method in {"rawResponseItem/completed", "item/started"}:
                        self.tool_event_seen = True
                    elif method == "model/rerouted" or method.startswith("thread/goal/"):
                        self.tool_event_seen = True
                    elif method == "rawResponseItem/completed":
                        item = params.get("item")
                        if not isinstance(item, dict) or item.get("type") not in {"message", "reasoning"}:
                            self.tool_event_seen = True
                    if method in {"item/started", "item/completed"}:
                        item = params.get("item")
                        if not isinstance(item, dict) or item.get("type") not in {"userMessage", "agentMessage", "reasoning"}:
                            self.tool_event_seen = True
                    elif method.startswith(("item/", "tool/", "hook/", "mcpServer/")) and method not in {
                        "item/agentMessage/delta", "item/reasoning/textDelta", "item/reasoning/summaryTextDelta",
                        "item/reasoning/summaryPartAdded",
                    }:
                        self.tool_event_seen = True
                    if self.tool_event_seen and self._stop_on_tool():
                        await self._notifications.put(("__canopy_server_request__", {}))
                        break
                    await self._notifications.put((method, params))
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            for fut in self._pending.values():
                if not fut.done():
                    fut.set_exception(exc)
            self._pending.clear()
        finally:
            closed_err = SubscriptionError("unavailable", "Codex app-server connection closed.")
            for fut in self._pending.values():
                if not fut.done():
                    fut.set_exception(closed_err)
            self._pending.clear()
            await self._notifications.put(None)

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        if self.turn_requested and isinstance(self._transport, SubprocessCodexTransport):
            # Nothing watches for tool calls after this, and more time could mean another paid request.
            self._transport.kill()
        self._reader_task.cancel()
        try:
            await asyncio.wait({self._reader_task})  # Unlike awaiting it, this never hides a Stop.
        finally:
            await self._transport.aclose()


class CodexSubscriptionAdapter:
    """Real ``SubscriptionAdapter`` for OpenAI Codex over ``codex app-server``.

    Implements the runtime lead's ``SubscriptionAdapter`` protocol:
    - ``discover() -> RouteEvidence``
    - ``complete(*, model, system, user, images) -> str``
    - ``aclose() -> None``
    Plus documented ChatGPT sign-in initiation via ``start_login()``.
    """

    def __init__(
        self,
        route_id: str = ROUTE_ID,
        *,
        binary_path: str | None = None,
        codex_home: str | Path | None = None,
        base_env: Mapping[str, str] | None = None,
        transport_factory: TransportFactory | None = None,
        open_browser: BrowserOpener | None = None,
        request_timeout_s: float = 15.0,
        turn_timeout_s: float = 60.0,
        lock_timeout_s: float = 5.0,
        idle_timeout_s: float = 120.0,
    ) -> None:
        if route_id not in SUPPORTED_ROUTE_IDS:
            raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
        if not math.isfinite(idle_timeout_s) or idle_timeout_s <= 0:
            raise ValueError("idle_timeout_s must be a positive finite number.")
        self.route_id = route_id
        self._explicit_binary = binary_path
        # Never reuse a caller-supplied profile, even for an injected transport.
        self._base_env = base_env
        self._transport_factory = transport_factory
        self._open_browser = open_browser or default_open_browser
        self._request_timeout_s = request_timeout_s
        self._turn_timeout_s = turn_timeout_s
        self._lock_timeout_s = lock_timeout_s
        self._idle_timeout_s = float(idle_timeout_s)

        self._client: CodexAppServerClient | None = None
        self._workdir: tempfile.TemporaryDirectory[str] | Profile | None = None
        self._proxy: PlanProxy | None = None
        self.erase_on_close = False
        self._last_evidence: RouteEvidence | None = None
        self._last_quota: CodexQuotaAssessment | None = None
        self._closed = False
        self._last_used_monotonic: float | None = None
        self._idle_timer: asyncio.Task[None] | None = None
        self._in_flight: bool = False
        self.warm_reuses: int = 0
        self.cold_starts: int = 0
        self.idle_evictions: int = 0

    async def __aenter__(self) -> CodexSubscriptionAdapter:
        return self

    async def __aexit__(self, exc_type: object, exc: object, tb: object) -> None:
        await self.aclose()

    @property
    def last_quota(self) -> CodexQuotaAssessment | None:
        return self._last_quota

    @property
    def is_warm(self) -> bool:
        """True when an initialized, non-expired Codex client is ready for reuse."""
        if self._closed or self._client is None:
            return False
        if self._client._closed or self._client.tool_event_seen:
            return False
        if self._last_used_monotonic is not None and not self._in_flight:
            if (time.monotonic() - self._last_used_monotonic) >= self._idle_timeout_s:
                return False
        return True

    def _cancel_idle_timer(self) -> None:
        timer, self._idle_timer = self._idle_timer, None
        if timer is not None and not timer.done():
            timer.cancel()

    def _schedule_idle_timer(self) -> None:
        self._cancel_idle_timer()
        if self._closed or self._client is None or self._in_flight:
            return
        self._last_used_monotonic = time.monotonic()
        timeout_s = self._idle_timeout_s

        async def _evict() -> None:
            try:
                await asyncio.sleep(timeout_s)
            except asyncio.CancelledError:
                return
            if not self._in_flight and self._client is not None:
                await self.evict_if_idle()

        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return
        self._idle_timer = loop.create_task(_evict())

    async def evict_if_idle(self, *, now_monotonic: float | None = None) -> bool:
        """Close the warm Codex process if it has exceeded ``idle_timeout_s``.

        Returns True if a warm client was evicted.
        """
        if self._client is None or self._in_flight or self._last_used_monotonic is None:
            return False
        now = time.monotonic() if now_monotonic is None else now_monotonic
        if (now - self._last_used_monotonic) < self._idle_timeout_s:
            return False
        self._cancel_idle_timer()
        self.idle_evictions += 1
        await self._close_client()
        return True

    async def stop(self) -> None:
        """Immediately terminate the active process group and close the session."""
        self._cancel_idle_timer()
        client = self._client
        if client is not None and isinstance(client._transport, SubprocessCodexTransport):
            client._transport.kill()
        await self.aclose()

    def _resolve_binary(self) -> str:
        if self._explicit_binary:
            return self._explicit_binary
        resolved = resolve_codex_binary(env=self._base_env)
        if not resolved:
            raise SubscriptionError(
                "unavailable",
                "Codex CLI is not installed or could not be found on PATH.",
            )
        return resolved

    def _codex_env(self, workdir: tempfile.TemporaryDirectory[str] | Profile, *, phase_a: bool = False) -> dict[str, str]:
        root_dir = os.path.realpath(workdir.name)
        codex_home = os.path.realpath(str(Path(root_dir) / "home" / ".codex"))
        env = {
            "HOME": _real_home(self._base_env),
            "CODEX_HOME": codex_home,
            "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" if phase_a else "/usr/bin:/bin",
            "TMPDIR": root_dir,
        }
        return env

    async def _acquire_workdir(self, *, live: bool) -> tempfile.TemporaryDirectory[str] | Profile:
        if self._workdir is not None:
            return self._workdir
        if live:
            return await Profile.acquire(lock_timeout_s=self._lock_timeout_s)
        return tempfile.TemporaryDirectory(prefix="canopy-codex-session-", dir=os.path.realpath(tempfile.gettempdir()))

    async def _initialize_client(self, client: CodexAppServerClient) -> None:
        init = await client.request(
            "initialize",
            {
                "clientInfo": dict(CLIENT_INFO),
                "capabilities": {
                    "experimentalApi": True,
                    "optOutNotificationMethods": None,
                },
            },
            timeout_s=self._request_timeout_s,
        )
        if (not isinstance(init, dict) or not isinstance(init.get("userAgent"), str)
                or not init["userAgent"].startswith(f"canopy/{_CODEX_VERSION} ")):
            raise tools_unverified(self.route_id)
        await client.notify("initialized", None)

    async def _ensure_connected(self) -> CodexAppServerClient:
        if self._closed:
            raise SubscriptionError("unavailable", "Codex subscription adapter is closed.")
        if self._client is not None:
            is_idle_expired = (
                self._last_used_monotonic is not None
                and not self._in_flight
                and (time.monotonic() - self._last_used_monotonic) >= self._idle_timeout_s
            )
            stale = (
                self._client._closed
                or self._client.tool_event_seen
                or is_idle_expired
            )
            if stale:
                if is_idle_expired and not self._client._closed and not self._client.tool_event_seen:
                    self.idle_evictions += 1
                self._cancel_idle_timer()
                await self._close_client()
            else:
                self._cancel_idle_timer()
                self._last_used_monotonic = time.monotonic()
                self.warm_reuses += 1
                return self._client
        live = self._transport_factory is None
        if live and not plan_isolation_verified(self.route_id):
            raise tools_unverified(self.route_id)
        binary = str(Path(self._resolve_binary()).resolve())
        if live:
            catalog = codex_inventory.catalog_bytes(binary)
            if not checked_binary(binary):
                raise tools_unverified(self.route_id)
        owned_workdir = self._workdir is None
        workdir = await self._acquire_workdir(live=live)
        try:
            home = Path(workdir.name) / "home"
            profile = home / ".codex"
            if live:
                workdir.prepare(catalog)
                env = self._codex_env(workdir, phase_a=False)
                self._proxy = await PlanProxy().__aenter__()
                transport = await SubprocessCodexTransport.spawn(
                    binary, env, workdir.name, proxy=self._proxy, sandboxed=True,
                )
            else:
                home.mkdir(mode=0o700, exist_ok=True)
                profile.mkdir(mode=0o700, exist_ok=True)
                env = self._codex_env(workdir, phase_a=False)
                transport = await self._transport_factory(binary, env, workdir.name)
        except BaseException:
            try:
                if self._proxy:
                    await finish_cleanup(self._proxy.aclose())
                    self._proxy = None
            finally:
                if owned_workdir:
                    workdir.cleanup()
            raise

        client = CodexAppServerClient(transport)
        if live:
            self._catalog = workdir.catalog
        try:
            await self._initialize_client(client)
            if live:
                await self._preflight(client, workdir.name)
        except BaseException as exc:
            try:
                await finish_cleanup(client.aclose())
            finally:
                if owned_workdir:
                    workdir.cleanup()
            if isinstance(exc, CodexRpcError):
                raise classify_codex_error(message=exc.raw_message, rpc_code=exc.code) from None
            raise

        self._workdir = workdir
        self._client = client
        self._last_used_monotonic = time.monotonic()
        self.cold_starts += 1
        return client

    async def _preflight(self, client, cwd):
        await self._read_account(client)  # Check routing before even a preflight warm-up.
        names = await self._server_names(client, cwd)
        if names:
            raise tools_unverified(self.route_id)
        reply = await client.request("thread/start", {
            "cwd": cwd, "ephemeral": True, "sandbox": "read-only", "approvalPolicy": "on-request",
            "config": _thread_config(names),
        }, timeout_s=8)
        if not await self._verify_thread_settings(client, reply["thread"]["id"], cwd, names):
            raise tools_unverified(self.route_id)

    async def _server_names(self, client: CodexAppServerClient, cwd: str) -> frozenset[str]:
        try:
            response = await client.request("config/read", {"includeLayers": False, "cwd": cwd},
                                            timeout_s=self._request_timeout_s)
            config = response["config"]
            features = config["features"]
            servers = config["mcp_servers"]
            if (not isinstance(features, dict) or features.keys() != _EXPECTED_FEATURES.keys()
                    or json.dumps(features, sort_keys=True) != json.dumps(_EXPECTED_FEATURES, sort_keys=True)
                    or any(type(config[key]) is not type(value) or config[key] != value
                           for key, value in _EXPECTED_SETTINGS.items())
                    or not isinstance(servers, dict)
                    or any(not name or not isinstance(entry, dict) or set(entry) != {
                        "command", "args", "environment_id", "enabled", "tool_timeout_sec",
                    } or type(entry["enabled"]) is not bool for name, entry in servers.items())):
                raise tools_unverified(self.route_id)
            if client.tool_event_seen:
                raise tools_unverified(self.route_id)
            return frozenset(servers)
        except Exception:
            raise tools_unverified(self.route_id) from None

    async def _verify_thread_settings(
        self, client: CodexAppServerClient, thread_id: str, cwd: str, expected: frozenset[str],
    ) -> bool:
        if self._transport_factory is None and (
            expected or not await codex_inventory.settings_match(client, cwd, self._catalog, thread_id)
        ):
            return False
        if await self._server_names(client, cwd) != expected:
            return False
        status = await client.request("mcpServerStatus/list", {"threadId": thread_id, "detail": "full"},
                                      timeout_s=self._request_timeout_s)
        rows = status["data"]
        if status["nextCursor"] is not None or not isinstance(rows, list) or len(rows) != len(expected):
            return False
        return ({row["name"] for row in rows} == expected
                and all(row["runtimeStatus"] == "disabled" and row["tools"] == {}
                        and row["toolsError"] is None and not row.get("pluginId") for row in rows)
                and not client.tool_event_seen)

    async def _read_account(self, client: CodexAppServerClient) -> dict[str, Any]:
        try:
            resp = await client.request(
                "account/read",
                {"refreshToken": False},
                timeout_s=self._request_timeout_s,
            )
        except CodexRpcError as exc:
            err = classify_codex_error(message=exc.raw_message, rpc_code=exc.code)
            if err.code == "auth_required":
                return {"account": None, "requiresOpenaiAuth": True}
            raise err from None
        routing = resp.get("workspaceRouting") if isinstance(resp, dict) else None
        if routing is not None:
            if not isinstance(routing, dict) or not isinstance(routing.get("backendOrigin"), str):
                raise tools_unverified(self.route_id)
            if routing["backendOrigin"] != "https://chatgpt.com":
                raise SubscriptionError(
                    "account_address_unsupported",
                    "Canopy can’t use this ChatGPT account yet. OpenAI runs it from an address Canopy hasn’t "
                    "checked, so Canopy stopped the connection. Nothing from your task was sent there. "
                    "Choose another model, or sign out of this plan.",
                )
        return resp if isinstance(resp, dict) else {}

    async def _list_models(self, client: CodexAppServerClient) -> tuple[ModelOffer, ...]:
        raw_entries: list[Any] = []
        cursor: str | None = None
        seen_cursors: set[str] = set()

        for _ in range(_MAX_MODEL_PAGES):
            params: dict[str, Any] = {}
            if cursor:
                params["cursor"] = cursor
            try:
                resp = await client.request(
                    "model/list",
                    params,
                    timeout_s=self._request_timeout_s,
                )
            except CodexRpcError as exc:
                raise classify_codex_error(message=exc.raw_message, rpc_code=exc.code) from None
            if not isinstance(resp, Mapping):
                break
            data = resp.get("data")
            if isinstance(data, list):
                raw_entries.extend(data)
            next_cursor = resp.get("nextCursor")
            if not isinstance(next_cursor, str) or not next_cursor.strip():
                break
            if next_cursor in seen_cursors:
                break
            seen_cursors.add(next_cursor)
            cursor = next_cursor

        offers = parse_model_offers(raw_entries)
        if self._transport_factory is None:
            return tuple(offer for offer in offers if offer.model in codex_inventory.MODELS)
        return offers

    async def _read_rate_limits(
        self, client: CodexAppServerClient
    ) -> tuple[CodexQuotaAssessment, bool]:
        """Return (quota_assessment, auth_invalidated)."""
        try:
            resp = await client.request(
                "account/rateLimits/read",
                {},
                timeout_s=self._request_timeout_s,
            )
        except CodexRpcError as exc:
            err = classify_codex_error(message=exc.raw_message, rpc_code=exc.code)
            if err.code == "auth_required":
                return CodexQuotaAssessment(quota_available=None, no_paid_fallback=False), True
            if err.code == "quota_exhausted":
                return (
                    CodexQuotaAssessment(
                        quota_available=False,
                        no_paid_fallback=False,
                        rate_limit_reached=True,
                    ),
                    False,
                )
            return CodexQuotaAssessment(quota_available=None, no_paid_fallback=False), False
        return evaluate_rate_limits(resp), False

    async def discover(self) -> RouteEvidence:
        """Inspect Codex sign-in state, model catalog, and included quota safely."""
        client = await self._ensure_connected()
        await self._server_names(client, self._workdir.name)
        account_resp = await self._read_account(client)
        account = account_resp.get("account")

        if not isinstance(account, Mapping):
            evidence = RouteEvidence(
                route_id=self.route_id,
                models=(),
                available=False,
                identity=None,
                billing=None,
                quota_available=None,
                no_paid_fallback=False,
                exact_routing=False,
                local_only=False,
                acp_session=None,
            )
            self._last_evidence = evidence
            self._last_quota = None
            return evidence

        account_type = str(account.get("type") or "").strip().lower()
        if account_type != "chatgpt":
            # Never treat API keys or external billing modes as included subscription access.
            is_api_key = account_type == "apikey"
            evidence = RouteEvidence(
                route_id=self.route_id,
                models=(),
                available=False,
                identity=Identity.API_KEY if is_api_key else None,
                billing=Billing.METERED if is_api_key else None,
                quota_available=None,
                no_paid_fallback=False,
                exact_routing=False,
                local_only=False,
                acp_session=None,
            )
            self._last_evidence = evidence
            self._last_quota = None
            return evidence

        offers = await self._list_models(client)
        quota, auth_invalid = await self._read_rate_limits(client)
        self._last_quota = quota

        if auth_invalid:
            evidence = RouteEvidence(
                route_id=self.route_id,
                models=(),
                available=False,
                identity=None,
                billing=None,
                quota_available=None,
                no_paid_fallback=False,
                exact_routing=False,
                local_only=False,
                acp_session=None,
            )
            self._last_evidence = evidence
            return evidence

        evidence = RouteEvidence(
            route_id=self.route_id,
            models=offers,
            available=True,
            identity=Identity.SUBSCRIPTION,
            billing=Billing.INCLUDED,
            quota_available=quota.quota_available,
            reset_at=quota.reset_at,
            no_paid_fallback=quota.no_paid_fallback,
            provider_managed_eligible=True,
            exact_routing=bool(offers),
            local_only=False,
            acp_session=None,
        )
        self._last_evidence = evidence
        return evidence

    async def start_login(
        self,
        *,
        mode: str = "chatgpt",
        timeout_s: float = 300.0,
        on_device_code: DeviceCodeCallback | None = None,
    ) -> CodexLoginResult:
        """Initiate documented ChatGPT browser (or device-code) sign-in via ``codex app-server``.

        Live sign-in runs in Phase A (outside ``_SANDBOX``) under ``Codex/.lock`` with real
        ``HOME``, canonicalized ``CODEX_HOME``, and ``cli_auth_credentials_store="file"``.
        The Phase A process is always closed before returning and never reused for Phase B.
        """
        if self._transport_factory is None and (mode != "chatgptDeviceCode" or on_device_code is None):
            raise SubscriptionError("unsupported", "Sign in from Canopy Settings > Models.")
        if mode not in {"chatgpt", "chatgptDeviceCode"}:
            raise SubscriptionError(
                "unsupported",
                "Only documented ChatGPT subscription sign-in modes are supported.",
            )

        live = self._transport_factory is None
        phase_a_client: CodexAppServerClient | None = None
        if live:
            if not plan_isolation_verified(self.route_id):
                raise tools_unverified(self.route_id)
            binary = str(Path(self._resolve_binary()).resolve())
            catalog = codex_inventory.catalog_bytes(binary)
            if not checked_binary(binary):
                raise tools_unverified(self.route_id)
            await self._close_client()
            workdir = await self._acquire_workdir(live=True)
            self._workdir = workdir
            workdir.prepare(catalog)
            self._catalog = workdir.catalog
            env = self._codex_env(workdir, phase_a=True)
            transport = await SubprocessCodexTransport.spawn(
                binary, env, workdir.name, proxy=None, sandboxed=False,
            )
            phase_a_client = CodexAppServerClient(transport)
            client = phase_a_client
            try:
                await self._initialize_client(client)
            except BaseException as exc:
                await finish_cleanup(client.aclose())
                if isinstance(exc, CodexRpcError):
                    raise classify_codex_error(message=exc.raw_message, rpc_code=exc.code) from None
                raise
        else:
            client = await self._ensure_connected()

        signed_in = False
        try:
            # Sign-in needs no thread or turn. Phase B checks tools inside the sandbox.
            if await self._server_names(client, self._workdir.name) and live:
                raise tools_unverified(self.route_id)
            client.drain_notifications()

            try:
                resp = await client.request(
                    "account/login/start",
                    {"type": mode},
                    timeout_s=self._request_timeout_s,
                )
            except CodexRpcError as exc:
                raise classify_codex_error(message=exc.raw_message, rpc_code=exc.code) from None

            if not isinstance(resp, Mapping):
                raise SubscriptionError("auth_failed", "Codex returned an unexpected login response.")

            login_id = resp.get("loginId")
            login_id_str = str(login_id) if isinstance(login_id, str) and login_id.strip() else None
            auth_url: str | None = None
            user_code: str | None = None

            try:
                if mode == "chatgpt":
                    raw_url = resp.get("authUrl")
                    if not isinstance(raw_url, str) or not raw_url.strip():
                        raise SubscriptionError("auth_failed", "Codex did not provide a browser sign-in URL.")
                    auth_url = validate_auth_url(raw_url)
                    await self._open_browser(auth_url)
                else:
                    raw_url = resp.get("verificationUrl")
                    raw_code = resp.get("userCode")
                    if not isinstance(raw_url, str) or not isinstance(raw_code, str) or not raw_code.strip():
                        raise SubscriptionError("auth_failed", "Codex did not provide device-code sign-in details.")
                    auth_url = validate_auth_url(raw_url)
                    user_code = raw_code.strip()
                    if on_device_code is not None:
                        await on_device_code(auth_url, user_code)
                    else:
                        await self._open_browser(auth_url)

                loop = asyncio.get_running_loop()
                deadline = loop.time() + max(0.1, timeout_s)
                while True:
                    remaining = deadline - loop.time()
                    if remaining <= 0:
                        raise SubscriptionError("auth_timeout", "Codex sign-in timed out.")
                    try:
                        event = await client.next_notification(timeout_s=remaining)
                    except SubscriptionError as exc:
                        if exc.code == "timeout":
                            raise SubscriptionError("auth_timeout", "Codex sign-in timed out.") from None
                        raise
                    if event is None:
                        raise SubscriptionError(
                            "unavailable",
                            "Codex app-server closed before sign-in completed.",
                        )
                    method, params = event
                    if method != "account/login/completed":
                        continue
                    event_login_id = params.get("loginId")
                    if login_id_str and isinstance(event_login_id, str) and event_login_id != login_id_str:
                        continue
                    if params.get("success") is True:
                        signed_in = True
                        break
                    raw_err = str(params.get("error") or "")
                    err = classify_codex_error(message=raw_err)
                    raise SubscriptionError(
                        "auth_failed" if err.code == "inference_failed" else err.code,
                        "Codex ChatGPT sign-in did not complete.",
                    )
            except (SubscriptionError, asyncio.CancelledError):
                if login_id_str is not None and not signed_in:
                    try:
                        await client.request(
                            "account/login/cancel",
                            {"loginId": login_id_str},
                            timeout_s=3.0,
                        )
                    except Exception:
                        pass
                raise

            # Confirm the resulting active identity is ChatGPT subscription, never API key.
            account_resp = await self._read_account(client)
            account = account_resp.get("account")
            if not isinstance(account, Mapping) or str(account.get("type") or "").strip().lower() != "chatgpt":
                raise SubscriptionError(
                    "identity_unverified",
                    "Codex sign-in did not activate a ChatGPT subscription account.",
                )

            self._last_evidence = None
            return CodexLoginResult(
                route_id=self.route_id,
                mode=mode,
                login_id=login_id_str,
                auth_url=auth_url,
                user_code=user_code,
                completed=True,
            )
        except BaseException:
            if signed_in and live:
                # Do not leave a session open at OpenAI that Canopy is about to forget.
                with suppress(Exception):
                    await client.request("account/logout", {}, timeout_s=3.0)
            raise
        finally:
            if phase_a_client is not None:
                await finish_cleanup(phase_a_client.aclose())

    async def _close_client(self) -> None:
        self._cancel_idle_timer()
        self._last_used_monotonic = None
        client, self._client = self._client, None
        if client is not None:
            await finish_cleanup(client.aclose())
        self._proxy = None

    async def logout(self, *, timeout_s: float = 10.0) -> str:
        """Run ``codex logout`` on Canopy's own profile, then remove that profile.

        Personal ``~/.codex`` is never touched. If the installed Codex can't be used,
        the local sign-in is still removed and the result is ``"local_only"``.
        """
        if self._transport_factory is not None:
            raise SubscriptionError("unsupported", "Sign out needs the installed Codex.")
        await self._close_client()
        workdir = self._workdir = await self._acquire_workdir(live=True)
        removed = False
        try:
            # Drop leftover config first. Only the sign-in file reaches Codex.
            workdir.clear_transient()
            removed = await self._run_logout(workdir, timeout_s)
        except Exception:
            removed = False  # Local removal below must not depend on Codex.
        finally:
            self._workdir = None
            self._last_evidence = None
            self._last_quota = None
            try:
                workdir.erase()
            finally:
                workdir.cleanup()
        return "removed" if removed else "local_only"

    async def _run_logout(self, workdir: Profile, timeout_s: float) -> bool:
        if not plan_isolation_verified(self.route_id):
            return False
        binary = str(Path(self._resolve_binary()).resolve())
        if not checked_binary(binary):
            return False
        proc = await asyncio.create_subprocess_exec(
            binary, "logout", "-c", 'cli_auth_credentials_store="file"',
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL,
            cwd=workdir.name,
            env=self._codex_env(workdir, phase_a=True),
            start_new_session=True,
        )
        try:
            code = await within(timeout_s, proc.wait())
        except BaseException:
            _kill_process_group(proc)
            await finish_cleanup(proc.wait())
            raise
        return code == 0 and not os.path.lexists(workdir.codex_home / "auth.json")

    async def complete(
        self,
        *,
        model: str,
        system: str,
        user: str,
        images: list[bytes],
        allow_provider_managed_billing: bool = False,
    ) -> str:
        """Run one isolated, ephemeral planner turn on the verified model."""
        self._cancel_idle_timer()
        await self.evict_if_idle()
        self._in_flight = True
        try:
            async with asyncio.timeout(min(20.0, self._turn_timeout_s)):
                return await self._complete(model, system, user, images, allow_provider_managed_billing)
        except (TimeoutError, asyncio.CancelledError, SubscriptionError) as exc:
            if isinstance(exc, SubscriptionError) and exc.code != "timeout":
                raise
            if self._client and isinstance(self._client._transport, SubprocessCodexTransport):
                self._client._transport.kill()
            await self.aclose()
            if isinstance(exc, TimeoutError):
                raise SubscriptionError("timeout", "Codex took too long to answer.") from None
            raise
        finally:
            self._in_flight = False
            if not self._closed and self._client is not None and not self._client.tool_event_seen:
                self._schedule_idle_timer()

    async def _complete(self, model, system, user, images, allow_provider_managed_billing):
        if not isinstance(model, str) or not model or model != model.strip():
            raise SubscriptionError("model_unverified", "Choose one exact Codex model identifier.")

        for image in images:
            if not isinstance(image, (bytes, bytearray)) or image_mime_type(bytes(image)) is None:
                raise SubscriptionError(
                    "unsupported",
                    "Subscription planner images must be JPEG or PNG.",
                )

        evidence = self._last_evidence
        if evidence is None:
            evidence = await self.discover()

        if not evidence.available or evidence.identity is not Identity.SUBSCRIPTION:
            raise SubscriptionError("auth_required", "Sign in with your ChatGPT subscription in Codex.")
        if evidence.billing is not Billing.INCLUDED or not (
            evidence.no_paid_fallback or (
                allow_provider_managed_billing is True and evidence.provider_managed_eligible is True
            )
        ):
            raise SubscriptionError(
                "billing_unverified",
                "Codex could not verify that paid overage fallback is disabled.",
            )
        if evidence.quota_available is not True:
            code = "quota_exhausted" if evidence.quota_available is False else "quota_unknown"
            raise SubscriptionError(code, "Included subscription quota is not available.",
                                    reset_at=evidence.reset_at)

        if self._transport_factory is None and model not in codex_inventory.MODELS:
            raise tools_unverified(self.route_id)
        matching_offers = [offer for offer in evidence.models if offer.model == model]
        if len(matching_offers) != 1 or not matching_offers[0].exact_model:
            raise SubscriptionError("model_unverified", "The requested Codex model is not in the discovered catalog.")
        if images and Capability.IMAGE_INPUT not in matching_offers[0].capabilities:
            raise SubscriptionError(
                "missing_capability",
                "The selected Codex model did not advertise image input support.",
            )

        client = await self._ensure_connected()
        if self._transport_factory is None:
            await self._read_account(client)
        client.drain_notifications()
        if client.tool_event_seen:
            raise tools_unverified(self.route_id)

        turn_dir = tempfile.TemporaryDirectory(prefix="planner-", dir=self._workdir.name)
        os.chmod(turn_dir.name, 0o700)
        thread_id: str | None = None
        turn_id: str | None = None

        try:
            servers = await self._server_names(client, turn_dir.name)
            thread_params = _planner_thread(turn_dir.name, model, system, servers)
            try:
                thread_resp = await client.request(
                    "thread/start",
                    thread_params,
                    timeout_s=self._request_timeout_s,
                )
            except CodexRpcError as exc:
                raise classify_codex_error(message=exc.raw_message, rpc_code=exc.code) from None

            if not isinstance(thread_resp, Mapping):
                raise SubscriptionError("inference_failed", "Codex returned an invalid thread response.")

            confirmed_model = str(thread_resp.get("model") or "").strip()
            if confirmed_model != model:
                raise SubscriptionError(
                    "model_pin_unverified",
                    "Codex did not confirm the exact requested model.",
                )

            thread_obj = thread_resp.get("thread")
            if not isinstance(thread_obj, Mapping) or not isinstance(thread_obj.get("id"), str) or not thread_obj["id"]:
                raise SubscriptionError("inference_failed", "Codex did not return a thread identifier.")
            thread_id = thread_obj["id"]

            try:
                verified = await self._verify_thread_settings(client, thread_id, turn_dir.name, servers)
            except Exception:
                verified = False
            if not verified or (not client.offline_fixture and not plan_isolation_verified(self.route_id)):
                raise tools_unverified(self.route_id)

            input_items: list[dict[str, Any]] = [{"type": "text", "text": user}]
            for idx, image_bytes in enumerate(images):
                raw_image = bytes(image_bytes)
                extension = "png" if image_mime_type(raw_image) == "image/png" else "jpg"
                img_path = Path(turn_dir.name) / f"frame_{idx}.{extension}"
                img_path.write_bytes(raw_image)
                os.chmod(img_path, 0o600)
                input_items.append({"type": "localImage", "path": str(img_path)})

            client.turn_started = False
            client.response_completed = False
            client.turn_requested = True
            turn_params = _planner_turn(thread_id, model, input_items)
            try:
                turn_resp = await client.request(
                    "turn/start",
                    turn_params,
                    timeout_s=self._request_timeout_s,
                )
            except CodexRpcError as exc:
                raise classify_codex_error(message=exc.raw_message, rpc_code=exc.code) from None

            turn_obj = turn_resp.get("turn") if isinstance(turn_resp, Mapping) else None
            if isinstance(turn_obj, Mapping) and isinstance(turn_obj.get("id"), str):
                turn_id = turn_obj["id"]

            return await self._collect_turn_text(
                client,
                thread_id=thread_id,
                turn_id=turn_id,
            )
        except SubscriptionError as exc:
            if exc.code == "unexpected_tool_call":
                await self.aclose()
            raise
        finally:
            turn_dir.cleanup()

    async def _interrupt_turn(
        self,
        client: CodexAppServerClient,
        *,
        thread_id: str,
        turn_id: str | None,
    ) -> None:
        if not turn_id or (client.tool_event_seen and isinstance(client._transport, SubprocessCodexTransport)):
            return
        try:
            await client.request(
                "turn/interrupt",
                {"threadId": thread_id, "turnId": turn_id},
                timeout_s=3.0,
            )
        except Exception:
            pass

    async def _collect_turn_text(
        self,
        client: CodexAppServerClient,
        *,
        thread_id: str,
        turn_id: str | None,
    ) -> str:
        deltas: list[str] = []
        completed_messages: list[str] = []
        loop = asyncio.get_running_loop()
        deadline = loop.time() + max(0.1, self._turn_timeout_s)

        while True:
            if client.tool_event_seen:
                await self._interrupt_turn(client, thread_id=thread_id, turn_id=turn_id)
                raise SubscriptionError(
                    "unexpected_tool_call",
                    "Codex requested a tool or approval during planner-only inference.",
                )

            remaining = deadline - loop.time()
            if remaining <= 0:
                await self._interrupt_turn(client, thread_id=thread_id, turn_id=turn_id)
                raise SubscriptionError("timeout", "Codex planner turn timed out.")

            event = await client.next_notification(timeout_s=remaining)
            if event is None:
                raise SubscriptionError(
                    "unavailable",
                    "Codex app-server closed before the planner turn completed.",
                )

            method, params = event

            if method == "__canopy_server_request__":
                await self._interrupt_turn(client, thread_id=thread_id, turn_id=turn_id)
                raise SubscriptionError(
                    "unexpected_tool_call",
                    "Codex requested a tool or approval during planner-only inference.",
                )

            if client.tool_event_seen:
                await self._interrupt_turn(client, thread_id=thread_id, turn_id=turn_id)
                raise SubscriptionError("unexpected_tool_call", "Codex attempted an unexpected action.")

            # Filter notifications belonging to other threads if any arrive.
            event_thread = params.get("threadId")
            if isinstance(event_thread, str) and event_thread and event_thread != thread_id:
                continue

            event_turn = params.get("turnId")
            if turn_id and isinstance(event_turn, str) and event_turn and event_turn != turn_id:
                continue

            if method == "item/agentMessage/delta":
                delta = params.get("delta")
                if isinstance(delta, str) and delta:
                    deltas.append(delta)
                continue

            if method in {"item/started", "item/completed"}:
                item = params.get("item")
                if isinstance(item, Mapping):
                    item_type = str(item.get("type") or "")
                    if item_type not in {"userMessage", "agentMessage", "reasoning"}:
                        await self._interrupt_turn(client, thread_id=thread_id, turn_id=turn_id)
                        raise SubscriptionError(
                            "unexpected_tool_call",
                            "Codex attempted a forbidden tool action during planner-only inference.",
                        )
                    if method == "item/completed" and item_type == "agentMessage":
                        text = item.get("text")
                        if isinstance(text, str) and text.strip():
                            completed_messages.append(text)
                continue

            if method == "error":
                if params.get("willRetry") is True:
                    continue
                err_obj = params.get("error")
                if isinstance(err_obj, Mapping):
                    raise classify_codex_error(
                        message=str(err_obj.get("message") or ""),
                        codex_error_info=err_obj.get("codexErrorInfo"),
                        additional_details=str(err_obj.get("additionalDetails") or ""),
                    )
                raise SubscriptionError("inference_failed", "Codex reported an error during planner inference.")

            if method == "turn/completed":
                turn_obj = params.get("turn")
                if not isinstance(turn_obj, Mapping):
                    raise SubscriptionError("inference_failed", "Codex returned a malformed turn completion.")
                completed_turn_id = turn_obj.get("id")
                if turn_id and isinstance(completed_turn_id, str) and completed_turn_id != turn_id:
                    continue

                # Inspect final turn items for any forbidden tool items too.
                items = turn_obj.get("items")
                if isinstance(items, list):
                    for item in items:
                        if not isinstance(item, Mapping):
                            continue
                        item_type = str(item.get("type") or "")
                        if item_type not in {"userMessage", "agentMessage", "reasoning"}:
                            raise SubscriptionError(
                                "unexpected_tool_call",
                                "Codex attempted a forbidden tool action during planner-only inference.",
                            )
                        if item_type == "agentMessage" and not completed_messages:
                            text = item.get("text")
                            if isinstance(text, str) and text.strip():
                                completed_messages.append(text)

                status = str(turn_obj.get("status") or "").strip()
                if status == "failed":
                    err_obj = turn_obj.get("error")
                    if isinstance(err_obj, Mapping):
                        raise classify_codex_error(
                            message=str(err_obj.get("message") or ""),
                            codex_error_info=err_obj.get("codexErrorInfo"),
                            additional_details=str(err_obj.get("additionalDetails") or ""),
                        )
                    raise SubscriptionError("inference_failed", "Codex failed to complete the planner turn.")
                if status == "interrupted":
                    raise SubscriptionError(
                        "inference_failed",
                        "Codex interrupted the planner turn before completion.",
                    )
                if status != "completed":
                    raise SubscriptionError(
                        "inference_failed",
                        "Codex ended the planner turn in an unexpected state.",
                    )

                final_text = "\n".join(completed_messages).strip() if completed_messages else "".join(deltas).strip()
                if not final_text:
                    raise SubscriptionError(
                        "inference_failed",
                        "Codex returned an empty planner response.",
                    )
                return final_text

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        self._cancel_idle_timer()
        self._last_used_monotonic = None
        client = self._client
        self._client = None
        workdir = self._workdir
        self._workdir = None
        try:
            if client is not None:
                await finish_cleanup(client.aclose())
            if self.erase_on_close and isinstance(workdir, Profile):
                workdir.erase()
        finally:
            if workdir is not None:
                workdir.cleanup()
        if self._proxy and self._proxy.refused:
            host = sorted(self._proxy.refused)[0]
            raise SubscriptionError("host_refused", f"Canopy stopped Codex at {host}.")


def make_adapter(
    route_id: str = ROUTE_ID,
    **kwargs: Any,
) -> CodexSubscriptionAdapter:
    """Construct a Codex subscription adapter matching the runtime lead contract."""
    return CodexSubscriptionAdapter(route_id=route_id, **kwargs)


async def login(
    route_id: str = ROUTE_ID,
    *,
    mode: str = "chatgpt",
    timeout_s: float = 300.0,
    on_device_code: DeviceCodeCallback | None = None,
    **adapter_kwargs: Any,
) -> CodexLoginResult:
    """Run documented Codex ChatGPT sign-in on a fresh ``codex app-server`` session."""
    async with make_adapter(route_id=route_id, **adapter_kwargs) as adapter:
        return await adapter.start_login(
            mode=mode,
            timeout_s=timeout_s,
            on_device_code=on_device_code,
        )


def verify_isolation(binary: str | None = None) -> bool:
    """Shared-gate hook: the exact reviewed Codex and macOS, with a usable private profile.

    Tool lockdown is checked on the live connection before every prompt.
    """
    resolved = binary or resolve_codex_binary()
    return checked_binary(resolved) and profile_is_private()


async def logout(*, env: Mapping[str, str] | None = None) -> None:
    """Shared sign-out hook. The local sign-in is always removed, even when this raises."""
    async with make_adapter(base_env=env) as adapter:
        if await adapter.logout() != "removed":
            raise SubscriptionError(
                "local_only", "Removed the sign-in from this Mac. End the session in ChatGPT settings.",
            )


__all__ = [
    "CLIENT_INFO",
    "CodexAppServerClient",
    "CodexLoginResult",
    "CodexQuotaAssessment",
    "CodexRpcError",
    "CodexSubscriptionAdapter",
    "CodexTransport",
    "FORBIDDEN_CODEX_ITEM_TYPES",
    "OFFICIAL_DOCS",
    "PNG_SIGNATURE",
    "ROUTE_ID",
    "SUPPORTED_ROUTE_IDS",
    "SubprocessCodexTransport",
    "SubscriptionError",
    "build_isolated_env",
    "classify_codex_error",
    "default_open_browser",
    "evaluate_rate_limits",
    "login",
    "logout",
    "make_adapter",
    "parse_model_offers",
    "resolve_codex_binary",
    "verify_isolation",
    "validate_auth_url",
]
