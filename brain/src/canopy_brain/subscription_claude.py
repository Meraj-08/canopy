"""Claude Code subscription adapter — fail-closed under Anthropic compliance policy.

Official Anthropic documentation explicitly prohibits third-party applications
from offering ``claude.ai`` login or routing requests through consumer plan
credentials (Free/Pro/Max OAuth). Personal sign-in is permitted only directly
inside unmodified Claude Code; third-party apps must use the Anthropic API
(``anthropic-api`` route with an API key) or an approved cloud provider unless
Anthropic documents an authorized external subscription path.

Official references verified:
- https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use
- https://platform.claude.com/docs/en/agent-sdk/overview
- https://code.claude.com/docs/en/authentication
- https://code.claude.com/docs/en/cli-reference
- https://code.claude.com/docs/en/headless
- https://code.claude.com/docs/en/costs

This module therefore:
- Never launches ``claude auth login`` or ``claude setup-token``
- Never reads ``~/.claude.json``, ``.credentials.json``, or OS keychain secrets
- Never extracts OAuth tokens or calls ``api.anthropic.com`` with consumer creds
- Never falls back silently to ``ANTHROPIC_API_KEY`` / metered Console billing
- Surfaces the Claude Code subscription route as ``unsupported`` cleanly under
  the runtime lead's ``SubscriptionAdapter`` contract.
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence

from .provider_routes import RouteEvidence

try:
    from .subscription import SubscriptionError
except ImportError:  # Standalone before runtime lead's subscription.py is merged

    class SubscriptionError(RuntimeError):  # type: ignore[no-redef]
        """A provider-independent failure. Details must exclude provider payloads and secrets."""

        def __init__(self, code: str, detail: str) -> None:
            super().__init__(detail)
            self.code = code
            self.detail = detail


ROUTE_ID = "claude-code"
SUPPORTED_ROUTE_IDS: tuple[str, ...] = (
    "claude-code",
    "claude-subscription",
    "claude-acp",
)
RECOMMENDED_ALTERNATIVE_ROUTE = "anthropic-api"

OFFICIAL_DOCS: tuple[str, ...] = (
    "https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use",
    "https://platform.claude.com/docs/en/agent-sdk/overview",
    "https://code.claude.com/docs/en/authentication",
    "https://code.claude.com/docs/en/cli-reference",
    "https://code.claude.com/docs/en/headless",
    "https://code.claude.com/docs/en/costs",
)

UNSUPPORTED_CODE = "unsupported"
UNSUPPORTED_DETAIL = (
    "Claude Code consumer subscription sign-in and inference are prohibited for "
    "third-party apps under Anthropic policy; use the anthropic-api route with "
    "an API key instead."
)

_KNOWN_BIN_DIRS: tuple[str, ...] = (
    ".local/bin",
    ".npm-global/bin",
    ".npm/bin",
    ".bun/bin",
    ".volta/bin",
)
_SYSTEM_BIN_DIRS: tuple[str, ...] = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/opt/local/bin",
    "/usr/bin",
    "/bin",
)


@dataclass(frozen=True, slots=True)
class ClaudeSubscriptionStatus:
    """Read-only compliance status for the Claude Code subscription route."""

    route_id: str
    supported: bool
    available: bool
    authenticated: bool
    code: str
    detail: str
    recommended_route: str = RECOMMENDED_ALTERNATIVE_ROUTE
    binary_installed: bool | None = None
    docs: tuple[str, ...] = OFFICIAL_DOCS

    def to_dict(self) -> dict[str, object]:
        return {
            "route_id": self.route_id,
            "supported": self.supported,
            "available": self.available,
            "authenticated": self.authenticated,
            "code": self.code,
            "detail": self.detail,
            "recommended_route": self.recommended_route,
            "binary_installed": self.binary_installed,
            "docs": list(self.docs),
        }


def resolve_claude_binary(
    *,
    env: dict[str, str] | None = None,
    home: Path | None = None,
    extra_dirs: Sequence[str | Path] = (),
) -> str | None:
    """Locate an installed ``claude`` binary without executing it or reading credentials."""
    effective_env = os.environ if env is None else env
    home_dir = Path.home() if home is None else Path(home)

    search_dirs: list[Path] = []
    seen: set[str] = set()

    def _add(raw_dir: str | Path) -> None:
        text = str(raw_dir).strip()
        if not text or text in seen:
            return
        seen.add(text)
        search_dirs.append(Path(text))

    for item in extra_dirs:
        _add(item)
    for part in effective_env.get("PATH", "").split(os.pathsep):
        _add(part)
    for rel in _KNOWN_BIN_DIRS:
        _add(home_dir / rel)
    for sys_dir in _SYSTEM_BIN_DIRS:
        _add(sys_dir)

    for directory in search_dirs:
        candidate = directory / "claude"
        try:
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
        except OSError:
            continue
    return None


def unavailable_evidence(route_id: str = ROUTE_ID) -> RouteEvidence:
    """Return fail-closed ``RouteEvidence`` for callers that inspect evidence directly."""
    return RouteEvidence(
        route_id=route_id,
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


def classify_error(
    raw_message: str = "",
    *,
    error_type: str = "",
    http_status: int | None = None,
) -> SubscriptionError:
    """Classify a Claude-origin error into a sanitized ``SubscriptionError``.

    Raw provider text, headers, and credentials are never echoed in ``detail``.
    """
    combined = f"{error_type} {raw_message}".lower()

    if any(
        marker in combined
        for marker in (
            "extra usage",
            "overage",
            "usage credits",
            "now using credits",
            "credit balance",
            "billing",
        )
    ):
        return SubscriptionError(
            "billing_unverified",
            "Provider reported extra usage or billing fallback risk.",
        )

    if (
        http_status == 429
        or any(
            marker in combined
            for marker in (
                "rate_limit",
                "rate limit",
                "usage limit",
                "quota",
                "limit reached",
                "overloaded",
                "too many requests",
            )
        )
    ):
        return SubscriptionError(
            "quota_exhausted",
            "Included subscription quota or rate limit was exhausted.",
        )

    if (
        http_status == 401
        or any(
            marker in combined
            for marker in (
                "unauthorized",
                "authentication_error",
                "invalid_api_key",
                "not logged in",
                "login required",
                "token expired",
                "token revoked",
                "re-authenticate",
            )
        )
    ):
        return SubscriptionError(
            "auth_required",
            "Sign in with a supported provider credential.",
        )

    if any(
        marker in combined
        for marker in ("third-party", "consumer terms", "not permitted", "unsupported")
    ):
        return SubscriptionError(UNSUPPORTED_CODE, UNSUPPORTED_DETAIL)

    return SubscriptionError(
        "unavailable",
        "Claude Code subscription route is unavailable.",
    )


async def inspect_status(
    *,
    route_id: str = ROUTE_ID,
    check_binary: bool = False,
    env: dict[str, str] | None = None,
    home: Path | None = None,
) -> ClaudeSubscriptionStatus:
    """Return compliance status without invoking Claude Code or reading credentials."""
    if route_id not in SUPPORTED_ROUTE_IDS:
        raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
    binary_installed: bool | None = None
    if check_binary:
        binary_installed = resolve_claude_binary(env=env, home=home) is not None
    return ClaudeSubscriptionStatus(
        route_id=route_id,
        supported=False,
        available=False,
        authenticated=False,
        code=UNSUPPORTED_CODE,
        detail=UNSUPPORTED_DETAIL,
        recommended_route=RECOMMENDED_ALTERNATIVE_ROUTE,
        binary_installed=binary_installed,
        docs=OFFICIAL_DOCS,
    )


async def login(route_id: str = ROUTE_ID) -> None:
    """Refuse third-party ``claude.ai`` login initiation per Anthropic policy."""
    if route_id not in SUPPORTED_ROUTE_IDS:
        raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
    raise SubscriptionError(UNSUPPORTED_CODE, UNSUPPORTED_DETAIL)


class ClaudeSubscriptionAdapter:
    """Fail-closed ``SubscriptionAdapter`` for Claude Code consumer subscriptions.

    Implements the runtime lead's ``SubscriptionAdapter`` protocol
    (``discover``, ``complete``, ``aclose``) while strictly refusing to launch
    third-party ``claude.ai`` login or route consumer-plan inference.
    """

    def __init__(self, route_id: str = ROUTE_ID) -> None:
        if route_id not in SUPPORTED_ROUTE_IDS:
            raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
        self.route_id = route_id
        self._closed = False

    async def __aenter__(self) -> ClaudeSubscriptionAdapter:
        return self

    async def __aexit__(self, exc_type: object, exc: object, tb: object) -> None:
        await self.aclose()

    async def discover(self) -> RouteEvidence:
        """Fail closed as ``unsupported`` without launching Claude Code or reading credentials."""
        raise SubscriptionError(UNSUPPORTED_CODE, UNSUPPORTED_DETAIL)

    async def complete(
        self,
        *,
        model: str,
        system: str,
        user: str,
        images: list[bytes],
    ) -> str:
        """Refuse third-party inference on Claude consumer credentials."""
        del model, system, user, images
        raise SubscriptionError(UNSUPPORTED_CODE, UNSUPPORTED_DETAIL)

    async def aclose(self) -> None:
        self._closed = True


def make_adapter(route_id: str = ROUTE_ID) -> ClaudeSubscriptionAdapter:
    """Construct the fail-closed Claude Code subscription adapter."""
    return ClaudeSubscriptionAdapter(route_id=route_id)


__all__ = [
    "ClaudeSubscriptionAdapter",
    "ClaudeSubscriptionStatus",
    "OFFICIAL_DOCS",
    "RECOMMENDED_ALTERNATIVE_ROUTE",
    "ROUTE_ID",
    "SUPPORTED_ROUTE_IDS",
    "SubscriptionError",
    "UNSUPPORTED_CODE",
    "UNSUPPORTED_DETAIL",
    "classify_error",
    "inspect_status",
    "login",
    "make_adapter",
    "resolve_claude_binary",
    "unavailable_evidence",
]
