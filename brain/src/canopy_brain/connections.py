"""Read-only planner discovery. No prompts, login, credential lookup or activation."""
from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import signal
import sys
from collections.abc import Mapping, Sequence
from dataclasses import asdict, dataclass, replace
from pathlib import Path

import httpx

from . import subscription, subscription_antigravity as agy, subscription_codex as codex
from . import subscription_claude as claude, subscription_grok as grok
from .compatible import CompatibleServer
from .egress import catalog
from .provider_routes import Billing, Identity, Route, RouteRequest, discover_routes, select_route


@dataclass(frozen=True)
class Connection:
    route_id: str
    name: str
    recipient: str
    local: bool
    installed: bool | None = None
    signed_in: bool | None = None
    key_stored: bool | None = None
    usable: bool = False
    code: str = "unknown"
    detail: str = "Canopy could not verify this connection."
    models: tuple[str, ...] = ()
    provider_spec: str | None = None
    reset_at: int | None = None

    def status(self, code: str, detail: str) -> Connection:
        return replace(self, code=code, detail=detail)


@dataclass(frozen=True)
class ConnectionReport:
    state: str
    recommended: str | None
    connections: tuple[Connection, ...]
    schema_version: int = 1


_LOCAL = {
    "ollama": ("Ollama", "ollama"),
    "lmstudio": ("LM Studio", "lms"),
    "vllm": ("vLLM", "vllm"),
}
_RECIPIENT = {
    "openai": "OpenAI", "anthropic": "Anthropic", "gemini": "Google",
    "xai": "xAI", "openrouter": "OpenRouter and its upstream provider",
    "deepseek": "DeepSeek",
}
_NAMES = {
    "codex-app-server": "Codex", "antigravity-acp": "Gemini via Antigravity",
    "grok-acp": "Grok", "claude-code": "Claude Code",
}
_CHECKABLE = set(_NAMES) - {"claude-code"}
_CHECK_TIMEOUT = 45


def _tools_unverified(row: Connection) -> Connection:
    if row.route_id == "codex-app-server":
        return row.status("tools_unverified", subscription.tools_unverified(row.route_id).detail)
    return row.status("tools_unverified",
                      f"Canopy can't yet confirm that {row.name}'s own tools are off")


def _timed_out(row: Connection) -> Connection:
    return row.status("timeout", f"The check for {row.name} timed out. Try again.")


def _model_id(value: object) -> bool:
    return (isinstance(value, str) and bool(re.fullmatch(r"[\w][\w./:+-]{0,159}", value))
            and not value.lower().startswith(("fake:", "sk-", "ghp-", "eyj", "aiza", "xai-")))


async def _local(route: Route, verified: Sequence[str], env: dict[str, str]) -> Connection:
    name, command = _LOCAL[route.provider]
    installed = bool(shutil.which(command, path=env["PATH"]) or Path(f"/Applications/{name}.app").is_dir())
    row = Connection(route.id, name, "This Mac", True, installed)
    try:
        async with asyncio.timeout(2), httpx.AsyncClient(trust_env=False, follow_redirects=False) as client:
            async with client.stream("GET", f"{route.endpoint}/models",
                                     headers={"Accept-Encoding": "identity"}) as response:
                if response.status_code in (401, 403):
                    return replace(row, installed=True).status("access_denied", f"Allow access in {name}.")
                if response.status_code != 200 or response.headers.get("content-encoding", "identity") != "identity":
                    raise ValueError
                body = bytearray()
                async for chunk in response.aiter_bytes():
                    body.extend(chunk)
                    if len(body) > 512_000:
                        raise ValueError
        payload = json.loads(body)
        if not isinstance(payload, dict) or not isinstance(payload.get("data"), list):
            raise ValueError
        entries = payload["data"]
        if any(not isinstance(item, dict) or not _model_id(item.get("id")) for item in entries):
            raise ValueError
    except (TimeoutError, httpx.TimeoutException):
        return _timed_out(row)
    except httpx.HTTPError:
        if not installed:
            return row.status("not_installed", f"Canopy couldn’t find {name}. Install it or start its server.")
        return row.status("offline", f"Start the {name} server and try again.")
    except (ValueError, RecursionError):
        return row.status("wrong_version", f"Check that the {name} server supports model listing.")
    models = tuple(sorted({item["id"] for item in entries
                           if "cloud" not in item["id"].lower() and not item.get("remote_host")}))
    row = replace(row, installed=True, models=models)
    if not models:
        return row.status("no_model", f"Load a downloaded chat model in {name}.")
    for model in verified:
        if model in models:
            return replace(row, usable=True, provider_spec=f"{route.provider}:{model}").status(
                "ready", "Local model listed. Generation untested.")
    return row.status("local_unverified", "Check that this chat model runs entirely on this Mac.")


def _key(route: Route, stored: bool | None, saved: str | None) -> Connection:
    recipient = _RECIPIENT[route.provider]
    name = {"gemini": "Gemini", "openrouter": "OpenRouter"}.get(route.provider, recipient)
    # Only offer the reviewed catalog with retirement metadata. Older builds
    # can report key presence but must not revive obsolete model IDs.
    retired = getattr(catalog, "UNAVAILABLE", None)
    models = tuple(entry.spec.partition(":")[2] for entry in catalog.MODEL_CATALOG
                   if retired is not None and not entry.realtime and not entry.local
                   and entry.vendor == route.provider and entry.spec not in retired)
    row = Connection(route.id, f"{name} API", recipient, False, key_stored=stored, models=models)
    if saved is not None and retired is not None:
        vendor, _, model = saved.partition(":")
        if vendor.removesuffix("-realtime").removesuffix("-live") == route.provider:
            if saved in retired:
                return row.status("model_unavailable", "Your saved model has been retired. Choose a new model.")
            if vendor != route.provider or model not in models:
                return row.status("model_unverified", "Your saved model isn’t on Canopy’s list. It hasn’t been checked.")
    if stored is None:
        return row.status("key_unknown", "Canopy hasn’t confirmed whether a key is saved.")
    if not stored:
        return row.status("key_missing", f"Save a {name} API key in Settings.")
    return row.status("key_unverified", "Key saved. You pay per use. Access hasn’t been checked.")


async def _command(binary: str, args: tuple[str, ...], env: dict[str, str]) -> bytes:
    proc = await asyncio.create_subprocess_exec(
        binary, *args, env=env, stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        assert proc.stdout
        data = bytearray()
        while chunk := await proc.stdout.read(8192):
            data.extend(chunk)
            if len(data) > 256_000:
                raise ValueError
        rc = await proc.wait()
        if rc:
            code = "auth_required" if rc == 1 and args == ("login", "--status") else (
                "unsupported" if rc == 2 else "unavailable")
            raise subscription.SubscriptionError(code, "")
        return bytes(data)
    finally:
        if proc.returncode is None:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            await proc.communicate()


async def _plan(
    row: Connection, adapter: subscription.SubscriptionAdapter, managed: bool,
    groups: Mapping[str, bool] | None = None,
) -> Connection:
    try:
        evidence = await adapter.discover()
    finally:
        # A stop arriving during normal shutdown must not interrupt reaping.
        cleanup = asyncio.create_task(adapter.aclose())
        try:
            await asyncio.shield(cleanup)
        except asyncio.CancelledError:
            await cleanup
            raise
    if not evidence.available or evidence.identity is not Identity.SUBSCRIPTION:
        raise subscription.SubscriptionError("auth_required", "")
    row = replace(row, signed_in=True)
    if evidence.quota_available is False:
        row = replace(row, reset_at=evidence.reset_at)
        return row.status("limit_reached", f"{row.name} usage limit reached. Wait for it to reset.")
    if evidence.quota_available is None:
        return row.status("quota_unknown", f"{row.name} hasn’t confirmed remaining usage.")
    if not evidence.no_paid_fallback and not evidence.provider_managed_eligible:
        return row.status("model_unverified", f"Canopy couldn’t verify that {row.name} uses your plan.")
    if not evidence.models:
        return row.status("no_model", f"{row.name} didn’t list any available models.")

    # Determine which models could be selected after agreement. This performs no
    # requests. The runtime must recheck and confirm the ACP selection on use.
    models = []
    exhausted = False
    for offer in evidence.models:
        if not _model_id(offer.model):
            continue
        request = RouteRequest(row.route_id, offer.model, Billing.INCLUDED, allow_cloud=True,
                               allow_provider_managed_billing=True)
        check = select_route(request, evidence)
        if check.ready or check.acp_config is not None:
            if groups and (groups.get("all") is False or groups.get(agy._model_family(offer.model)) is False):
                exhausted = True
                continue
            models.append(offer.model)
    if not models and exhausted:
        return row.status("limit_reached", f"{row.name} usage limit reached. Wait for it to reset.")
    if not models:
        return row.status("model_unverified", f"Canopy couldn’t verify an exact {row.name} chat model.")
    row = replace(row, models=tuple(models))
    if not managed:
        return row.status("billing_unverified", f"This uses your {row.recipient} plan. If extra charges are turned on "
                          "in your account, tasks can cost extra, and Canopy can't check or limit that.")
    detail = (f"{row.name} reports included usage available." if evidence.no_paid_fallback
              else f"{row.recipient} may charge for extra usage.")
    return replace(row, usable=True, provider_spec=f"{row.route_id}:{models[0]}").status("ready", detail)


async def _subscription(route: Route, check: str | None, managed: bool, env: dict[str, str]) -> Connection:
    row = Connection(route.id, _NAMES[route.id], _RECIPIENT[route.provider], False)
    if route.id == "claude-code":
        return replace(row, installed=claude.resolve_claude_binary(env=env) is not None).status(
            "unsupported", "Canopy can’t use Claude subscriptions. Use an Anthropic API key instead.")
    if route.id == "codex-app-server":
        binary = codex.resolve_codex_binary(env=env)
    elif route.id == "grok-acp":
        binary = grok.resolve_grok_binary(search_path=env["PATH"])
    else:
        binary = shutil.which("agy", path=env["PATH"])
        if not binary:
            binary = shutil.which("agy", path=os.pathsep.join([
                str(Path.home() / ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin",
                str(Path.home() / ".cargo/bin"),
            ]))
    row = replace(row, installed=bool(binary))
    if not binary:
        if route.id == "antigravity-acp" and shutil.which("gemini", path=env["PATH"]):
            return row.status("unsupported", "Gemini CLI detected. Install Antigravity to connect through Google.")
        return row.status("not_installed", f"Install {row.name} to connect.")
    verify = getattr(subscription, "plan_isolation_verified", None)
    if verify is None or verify(route.id) is not True:
        return _tools_unverified(row)
    if route.id != check:
        return row.status("consent_required", f"Allow a status check with {row.recipient}.")
    try:
        async with asyncio.timeout(_CHECK_TIMEOUT):
            if route.id == "codex-app-server":
                adapter = codex.make_adapter(row.route_id, binary_path=binary, base_env=env)
                return await _plan(row, adapter, managed)
            if route.id == "grok-acp":
                return await _plan(row, grok.make_adapter(binary=binary, env=env), managed)

            if agy._read_cli_settings().api_key_mode:
                return row.status("model_unverified", "Switch Antigravity to your Google plan.")
            # Check the limit before starting ACP. Reuse these results only
            # inside this discovery so the CLI is not queried twice.
            await _command(binary, ("login", "--status"), env)
            row = replace(row, signed_in=True)
            usage = (await _command(binary, ("usage", "--json"), env)).decode()
            snapshot = agy.parse_usage_payload(usage)
            if snapshot.quota_available is False:
                return row.status("limit_reached", f"{row.name} usage limit reached. Wait for it to reset.")
            if snapshot.pay_as_you_go:
                return row.status("model_unverified", "Switch Antigravity to your Google plan.")

            async def observed(argv: Sequence[str], _env: Mapping[str, str], _timeout: float):
                if tuple(argv[1:]) == ("login", "--status"):
                    return 0, "", ""
                if tuple(argv[1:]) == ("usage", "--json"):
                    return 0, usage, ""
                raise ValueError

            adapter = agy.make_adapter(binary=binary, env=env, command_runner=observed)
            return await _plan(row, adapter, managed, snapshot.group_availability)
    except subscription.SubscriptionError as error:
        if route.id == "codex-app-server" and error.code == "account_address_unsupported":
            return row.status(error.code, error.detail)
        if error.code == "host_refused":
            return row.status("model_unverified", error.detail)
        if error.code == "tools_unverified":
            return _tools_unverified(row)
        if error.code in {"timeout", "auth_timeout"}:
            return _timed_out(row)
        if error.code == "busy":
            return row.status("busy", f"Another {row.name} check is running. Try again when it finishes.")
        if error.code == "key_override_unknown":
            return row.status("model_unverified", "Grok has a custom settings file. Canopy can’t use this plan because the file may contain a paid API key.")
        if error.code == "auth_required":
            return replace(row, signed_in=False).status("signed_out", f"Sign in to {row.name} and try again.")
        if error.code == "quota_exhausted":
            return row.status("limit_reached", f"{row.name} usage limit reached.")
        if error.code == "unsupported":
            return row.status("wrong_version", f"Update {row.name} and try again.")
    except TimeoutError:
        return _timed_out(row)
    except OSError:
        pass
    except Exception:
        return row.status("unknown", f"Couldn’t verify {row.name}. Check its version and try again.")
    return row.status("offline", f"Couldn’t reach {row.name}. Check your connection and try again.")


async def discover_connections(
    *, check_online: str | None = None, managed_billing: bool = False,
    stored_keys: Mapping[str, bool] | None = None,
    verified_local: Mapping[str, Sequence[str]] | None = None,
    saved_api_model: str | None = None,
    compatible: dict | None = None,
) -> ConnectionReport:
    """Check at most one approved online destination. Inputs contain metadata only."""
    if check_online is not None and check_online not in _CHECKABLE:
        raise ValueError
    if type(managed_billing) is not bool or (managed_billing and not check_online):
        raise ValueError
    if saved_api_model is not None and (not isinstance(saved_api_model, str) or ":" not in saved_api_model):
        raise ValueError
    keys = {} if stored_keys is None else stored_keys
    local = {} if verified_local is None else verified_local
    routes = discover_routes()
    api_ids = {r.id for r in routes if r.identity is Identity.API_KEY}
    server = CompatibleServer(**compatible) if compatible is not None else None
    if server:
        api_ids.add("compatible-api")
    if not isinstance(keys, Mapping) or any(k not in api_ids or type(v) is not bool for k, v in keys.items()):
        raise ValueError
    if not isinstance(local, Mapping) or any(
        k not in {f"{name}-local" for name in _LOCAL} or not isinstance(v, (list, tuple))
        or not all(map(_model_id, v)) for k, v in local.items()
    ):
        raise ValueError
    env = subscription._provider_environment()
    env["PATH"] = os.pathsep.join(p for p in env.get("PATH", "").split(os.pathsep) if os.path.isabs(p)) or "/usr/bin:/bin"
    probes = [_local(r, local.get(r.id, ()), env) for r in routes if r.identity is Identity.LOCAL]
    probes.extend(_subscription(r, check_online, managed_billing, env) for r in routes if r.id in _NAMES)
    rows = tuple(await asyncio.gather(*probes)) + tuple(
        _key(r, keys.get(r.id), saved_api_model) for r in routes if r.id in api_ids
    )
    if server:
        stored = keys.get("compatible-api")
        row = Connection("compatible-api", "Compatible server", server.recipient, False,
                         key_stored=stored, models=(server.model,))
        if not server.rates:
            row = row.status("price_unknown", "Price unknown. Nothing will be sent.")
        elif stored is None:
            row = row.status("key_unknown", "Canopy hasn’t confirmed whether a key is saved.")
        elif not stored:
            row = row.status("key_missing", "Add a key for this address.")
        else:
            row = row.status("key_unverified", "Key saved for this address. Access hasn’t been checked.")
        rows += (row,)
    recommended = next((r.route_id for r in rows if r.usable), None)
    return ConnectionReport("ready" if recommended else "no_model", recommended, rows)


async def _run_helper(**options) -> ConnectionReport:
    """SIGTERM must unwind discovery before the parent escalates to SIGKILL."""
    loop = asyncio.get_running_loop()
    if os.name != "posix":
        return await discover_connections(**options)
    task = asyncio.current_task()
    assert task is not None

    def cancel_once():
        if not task.cancelling():
            task.cancel()

    loop.add_signal_handler(signal.SIGTERM, cancel_once)
    try:
        return await discover_connections(**options)
    finally:
        loop.remove_signal_handler(signal.SIGTERM)


def main() -> int:
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw) > 65536:
            return 2
        report = asyncio.run(_run_helper(**json.loads(raw or b"{}")))
    except asyncio.CancelledError:
        return 1
    except (ValueError, TypeError, RecursionError):
        return 2
    print(json.dumps(asdict(report)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
