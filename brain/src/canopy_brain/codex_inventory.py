"""Pin the model catalog and effective settings measured by the loopback tests."""

import subprocess
import tempfile
import hashlib
import json
from pathlib import Path

from .codex_profile import checked_binary
from .subscription import tools_unverified

# Sorted config/read (except the endpoint, checked separately) and the sorted
# experimentalFeature/list (name, enabled) pairs on the reviewed build. The
# latter reports unified_exec true despite the explicit false in config/read.
_CONFIG = "a4beda378a7a687f7c503cca23c794ce5869e61460365721ee11b5c2130ef141"
_FEATURES = "417417c8b9f9e8dac6fc0cc23ef879f2fdd4724b41225dfe7b075690a8f5bde9"
_CATALOG = "aa1b2a2ed2e9e9e2ba0f381670c6b392c2f930f0d8a07218f2931487f44f68a9"
MODELS = frozenset({
    "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
    "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5",
})
LIVE_ENDPOINT = "https://chatgpt.com/backend-api/codex"


def _digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def catalog_bytes(binary: str) -> bytes:
    """Read only the installed binary's bundled catalog, offline, in a fresh home."""
    from .subscription_codex import _sandbox_command
    if not checked_binary(binary):
        raise tools_unverified("codex-app-server")
    try:
        with tempfile.TemporaryDirectory(prefix="canopy-catalog-") as root:
            result = subprocess.run(
                [*_sandbox_command(binary, root), "debug", "models", "--bundled"],
                cwd=root, env={"HOME": root, "CODEX_HOME": root, "TMPDIR": root, "PATH": "/usr/bin:/bin"},
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=5,
            )
        catalog = json.loads(result.stdout)
        for row in catalog["models"]:
            row.update(tool_mode="direct", multi_agent_version="disabled", apply_patch_tool_type=None,
                       supports_search_tool=False, experimental_supported_tools=[])
        if _digest(catalog) != _CATALOG:
            raise ValueError
        return json.dumps(catalog, sort_keys=True).encode()
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError):
        raise tools_unverified("codex-app-server") from None


async def settings_match(client, cwd, catalog: Path, thread):
    if catalog.is_symlink() or hashlib.sha256(catalog.read_bytes()).hexdigest() != _CATALOG:
        return False
    config = dict((await client.request("config/read", {"cwd": cwd, "includeLayers": False}, timeout_s=5))["config"])
    if (config.pop("openai_base_url", None) != LIVE_ENDPOINT
            or config.pop("model_catalog_json", None) != str(catalog) or _digest(config) != _CONFIG):
        return False
    flags = await client.request("experimentalFeature/list", {"limit": 200, "threadId": thread}, timeout_s=5)
    if flags["nextCursor"] is not None or _digest(sorted((x["name"], x["enabled"]) for x in flags["data"])) != _FEATURES:
        return False
    plugins = await client.request("plugin/list", {
        "cwds": [cwd], "marketplaceKinds": ["local"], "forceRefetch": False,
    }, timeout_s=5)
    return plugins == {"marketplaces": [], "marketplaceLoadErrors": [], "featuredPluginIds": []}
