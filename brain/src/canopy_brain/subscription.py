"""Planner-only subscription contract and versioned CLI bridge."""
from __future__ import annotations

import asyncio
import os
import time
from contextlib import asynccontextmanager
from importlib import import_module
from typing import Any, AsyncIterator, Awaitable, Protocol, TypeVar

from .provider_routes import Billing, Identity, RouteEvidence, discover_routes
from .subscription_isolation import canonical_route_id, sandbox_self_test

T = TypeVar("T")

SUBSCRIPTION_ROUTES = frozenset(
    route.id for route in discover_routes() if route.identity is Identity.SUBSCRIPTION
)


class SubscriptionError(RuntimeError):
    """A provider-independent failure. Details must exclude provider payloads and secrets."""

    def __init__(self, code: str, detail: str, *, reset_at: int | None = None) -> None:
        super().__init__(detail)
        self.code = code
        self.detail = detail
        # RouteEvidence uses integer Unix seconds. Never guess units from a
        # provider string or treat a millisecond epoch as a displayable date.
        self.reset_at = (
            reset_at if code == "quota_exhausted" and type(reset_at) is int
            and time.time() < reset_at < 253402300800 else None
        )


def tools_unverified(route_id: str) -> SubscriptionError:
    if route_id == "claude-code":
        return SubscriptionError(
            "tools_unverified", "Canopy cannot verify Claude Code plan sign-in with only Canopy tools enabled.",
        )
    if route_id in {"codex-app-server", "codex-acp"}:
        return SubscriptionError("tools_unverified", "Canopy could not verify Codex on this Mac.")
    if route_id == "antigravity-acp":
        return SubscriptionError(
            "tools_unverified",
            "Canopy can’t verify that Antigravity’s built-in tools are off or that requests stay within "
            "your Google plan. Choose another model.",
        )
    name = "Grok" if route_id == "grok-acp" else "Codex"
    return SubscriptionError("tools_unverified", f"Canopy can't yet confirm that {name}'s own tools are off")


class SubscriptionAdapter(Protocol):
    """One planner connection. Never authorize provider actions.

    Discovery does not send planner data or perform interactive authentication.
    Completion must verify the exact model on this connection, isolate each prompt
    from previous turns, and return only a complete text response.
    """

    async def discover(self) -> RouteEvidence: ...

    async def complete(
        self, *, model: str, system: str, user: str, images: list[bytes],
        allow_provider_managed_billing: bool = False,
    ) -> str: ...

    async def aclose(self) -> None: ...


_ADAPTER_MODULES = {
    "antigravity-acp": "subscription_antigravity",
    "grok-acp": "subscription_grok",
    "claude-code": "subscription_claude",
    "codex-acp": "subscription_codex",
    "codex-app-server": "subscription_codex",
}


def _adapter_module(route_id: str):
    name = _ADAPTER_MODULES.get(route_id)
    if name is None:
        raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
    try:
        return import_module(f".{name}", __package__)
    except ModuleNotFoundError as exc:
        if exc.name != f"{__package__}.{name}":
            raise
        raise SubscriptionError("unavailable", "Subscription adapter is not installed.") from None


def plan_isolation_verified(route_id: str, *, binary: str | None = None) -> bool:
    """Whether this provider's own checks and the macOS sandbox both hold right now.

    An adapter opts in by defining ``verify_isolation(binary: str | None) -> bool``,
    which must check its tool lockdown, its private profile and the exact CLI build.
    Without that hook, or on any error, the plan stays unavailable.
    """
    canonical = canonical_route_id(route_id)
    if canonical not in SUBSCRIPTION_ROUTES or canonical == "claude-code":
        return False
    try:
        verify = getattr(_adapter_module(canonical), "verify_isolation", None)
        return verify is not None and verify(binary) is True and sandbox_self_test() is True
    except Exception:
        return False


def _provider_environment() -> dict[str, str]:
    permitted = {
        "HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "TMP", "TEMP", "LANG", "LC_ALL",
        "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "DISPLAY", "WAYLAND_DISPLAY",
        "DBUS_SESSION_BUS_ADDRESS", "SYSTEMROOT", "WINDIR", "APPDATA",
        "LOCALAPPDATA", "USERPROFILE",
    }
    return {key: value for key in permitted if (value := os.environ.get(key)) is not None}


def make_adapter(route_id: str) -> SubscriptionAdapter:
    if route_id not in {"codex-acp", "codex-app-server", "antigravity-acp"} and route_id in SUBSCRIPTION_ROUTES:
        raise tools_unverified(route_id)
    if route_id == "antigravity-acp" and not plan_isolation_verified(route_id):
        raise tools_unverified(route_id)
    module = _adapter_module(route_id)
    if route_id in {"codex-acp", "codex-app-server"}:
        return module.make_adapter(route_id, base_env=_provider_environment())
    return module.make_adapter()


def image_mime_type(image: bytes) -> str | None:
    if image.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if image.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    return None


async def login(route_id: str) -> None:
    if route_id in {"codex-acp", "codex-app-server", "antigravity-acp"}:
        raise SubscriptionError("unsupported", "Sign in from Canopy Settings > Models.")
    raise tools_unverified(route_id)


async def logout(route_id: str) -> None:
    """Run the company's own local sign-out through the adapter's ``logout(*, env)``.

    The hook takes the provider lock itself and raises ``SubscriptionError`` when
    the CLI did not confirm. Removing Canopy's folder afterwards is the app's job.
    """
    hook = getattr(_adapter_module(canonical_route_id(route_id)), "logout", None)
    if hook is None:
        raise SubscriptionError("unsupported", "Canopy cannot sign out of this provider.")
    await hook(env=_provider_environment())


async def within(seconds: float, work: Awaitable[T]) -> T:
    """``asyncio.wait_for`` without its Python 3.11 bug, which loses a Stop that lands with the reply."""
    async with asyncio.timeout(seconds):
        return await work


async def finish_cleanup(work: Awaitable[Any]) -> Any:
    """Finish cleanup even if Stop arrives again, then let that Stop continue."""
    task = asyncio.ensure_future(work)
    stopped: asyncio.CancelledError | None = None
    while not task.done():
        try:
            await asyncio.shield(task)
        except asyncio.CancelledError as error:
            if task.cancelled():
                break
            stopped = error
        except Exception:
            break
    if stopped is not None:
        if not task.cancelled():
            task.exception()
        raise stopped
    return task.result()


@asynccontextmanager
async def open_adapter(route_id: str) -> AsyncIterator[SubscriptionAdapter]:
    adapter = make_adapter(route_id)
    try:
        yield adapter
    finally:
        await finish_cleanup(adapter.aclose())


async def bridge(action: str, route_id: str, *, allow_cloud: bool) -> tuple[dict, int]:
    report = {
        "schema_version": 1,
        "route_id": route_id,
        "code": "ok",
        "detail": "",
        "models": [],
        "quota_available": None,
        "no_paid_fallback": False,
        "provider_managed_eligible": False,
    }
    try:
        if not allow_cloud:
            raise SubscriptionError("cloud_consent_required", "Approve provider cloud access first.")
        if route_id not in SUBSCRIPTION_ROUTES:
            raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
        if action == "login":
            await login(route_id)
            report.update(code="signed_in", detail="Provider sign-in completed.")
            return report, 0
        if action == "logout":
            async with asyncio.timeout(25):
                await logout(route_id)
            report.update(code="signed_out", detail="Provider sign-out completed.")
            return report, 0
        async with asyncio.timeout(50 if route_id == "antigravity-acp" else 20):
            async with open_adapter(route_id) as adapter:
                evidence = await adapter.discover()
        if evidence.route_id != route_id:
            raise SubscriptionError("route_unavailable", "Provider reported an unexpected route.")
        report.update(
            models=[
                {"id": offer.model, "capabilities": sorted(cap.value for cap in offer.capabilities)}
                for offer in evidence.models
            ],
            quota_available=evidence.quota_available,
            no_paid_fallback=evidence.no_paid_fallback,
            provider_managed_eligible=(
                evidence.identity is Identity.SUBSCRIPTION and evidence.billing is Billing.INCLUDED
                and evidence.provider_managed_eligible is True and evidence.quota_available is True
                and evidence.exact_routing is True
            ),
        )
        if not evidence.available or evidence.identity is not Identity.SUBSCRIPTION:
            raise SubscriptionError("auth_required", "Sign in with the provider's subscription account.")
        if action == "models":
            report["detail"] = "Model discovery completed."
        elif evidence.billing is not Billing.INCLUDED or not evidence.no_paid_fallback:
            detail = "Provider could not verify that overages are disabled."
            if route_id in {"codex-acp", "codex-app-server"}:
                detail = "Codex App Server does not report whether automatic credit reload is disabled."
            raise SubscriptionError("billing_unverified", detail)
        elif evidence.quota_available is not True:
            code = "quota_exhausted" if evidence.quota_available is False else "quota_unknown"
            raise SubscriptionError(code, "Provider did not report available included quota.")
        elif not evidence.exact_routing:
            raise SubscriptionError("model_pin_unverified", "Provider could not verify exact model routing.")
        else:
            report["detail"] = "Provider reported available included quota."
        return report, 0
    except SubscriptionError as exc:
        report.update(code=exc.code, detail=exc.detail)
    except TimeoutError:
        report.update(code="timeout", detail="Provider check timed out. Try again.")
    except Exception:
        report.update(code="unavailable", detail="Provider utility could not complete the request.")
    return report, 1
