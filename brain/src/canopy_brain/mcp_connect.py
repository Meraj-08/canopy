"""Safe connect and disconnect for Canopy's local stdio MCP server.

Registers only Canopy's own entry (running `scripts/claude-mcp.py` with Python
`-I`), never writes tokens or secrets into any agent config file, shows the
exact diff first, backs up existing files before modifying them, preserves all
other entries and comments, and is safe to run twice.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import difflib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import tomllib
from typing import Any, Callable


SERVER_NAME = "canopy"
_TOML_HEADER_RE = re.compile(r"^\s*\[\[?([^\]\n]+)\]\]?\s*(?:#.*)?$")
_CANOPY_TOML_SECTIONS = frozenset({
    f"mcp_servers.{SERVER_NAME}",
    f'mcp_servers."{SERVER_NAME}"',
    f"mcp_servers.'{SERVER_NAME}'",
})


class ConnectError(ValueError):
    """Raised when an agent config cannot be safely inspected or updated."""


@dataclass(frozen=True)
class AgentSpec:
    id: str
    display_name: str
    rel_path: str
    fmt: str  # "json" | "toml"


AGENTS: tuple[AgentSpec, ...] = (
    AgentSpec("claude-code", "Claude Code", ".claude.json", "json"),
    AgentSpec("codex", "Codex", ".codex/config.toml", "toml"),
    AgentSpec("cursor", "Cursor", ".cursor/mcp.json", "json"),
    AgentSpec("opencode", "OpenCode", ".config/opencode/opencode.json", "json"),
    AgentSpec("antigravity", "Antigravity", ".gemini/config/mcp_config.json", "json"),
    AgentSpec("copilot", "GitHub Copilot", ".copilot/mcp-config.json", "json"),
)
AGENTS_BY_ID: dict[str, AgentSpec] = {spec.id: spec for spec in AGENTS}


@dataclass(frozen=True)
class PlanResult:
    agent: AgentSpec
    path: Path
    status: str  # "create" | "update" | "remove" | "unchanged"
    old_text: str
    new_text: str
    diff: str
    backup_path: Path | None = None
    applied: bool = False


def default_launcher_path() -> Path:
    return Path(__file__).resolve().parents[3] / "scripts" / "claude-mcp.py"


def _toml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def _json_entry(spec: AgentSpec, python_exec: str, launcher: str) -> dict[str, Any]:
    args = ["-I", launcher, "--host", spec.id]
    if spec.id == "claude-code":
        return {"type": "stdio", "command": python_exec, "args": args}
    if spec.id == "opencode":
        return {"type": "local", "command": [python_exec, *args], "enabled": True}
    if spec.id == "copilot":
        return {"type": "local", "command": python_exec, "args": args, "tools": ["*"]}
    return {"command": python_exec, "args": args}


def _format_json(data: dict[str, Any]) -> str:
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def _read_regular_file(path: Path) -> tuple[bool, str, int]:
    """Read an existing config file strictly as a regular non-symlink UTF-8 file."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False, "", 0o600
    if not stat.S_ISREG(info.st_mode):
        raise ConnectError(f"Refusing to modify non-regular file or symlink: {path}")
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise ConnectError(f"Cannot read {path}: {exc}") from exc
    return True, text, stat.S_IMODE(info.st_mode)


def _opencode_container(root: dict[str, Any], *, creating: bool) -> dict[str, Any]:
    mcp = root.get("mcp")
    if mcp is None:
        if creating:
            mcp = {}
            root["mcp"] = mcp
            return mcp
        return {}
    if not isinstance(mcp, dict):
        raise ConnectError("Expected JSON object at 'mcp'.")
    servers = mcp.get("servers")
    if isinstance(servers, dict) and SERVER_NAME not in mcp:
        if SERVER_NAME in servers or (
            creating and not any(isinstance(v, dict) and "type" in v for v in mcp.values())
        ):
            return servers
    return mcp


def _json_transform(
    spec: AgentSpec,
    exists: bool,
    old_text: str,
    *,
    action: str,
    python_exec: str,
    launcher: str,
) -> tuple[str, str]:
    if exists and old_text.strip():
        try:
            root = json.loads(old_text)
        except json.JSONDecodeError as exc:
            raise ConnectError(f"Existing config is invalid JSON ({exc.msg}). Nothing changed.") from exc
        if not isinstance(root, dict):
            raise ConnectError("Existing JSON config must be an object. Nothing changed.")
    else:
        root = {}

    if spec.id == "opencode":
        if action == "disconnect":
            mcp = root.get("mcp")
            if mcp is None:
                return "unchanged", old_text
            if not isinstance(mcp, dict):
                raise ConnectError("Expected JSON object at 'mcp'.")
            changed = False
            if SERVER_NAME in mcp:
                del mcp[SERVER_NAME]
                changed = True
            servers = mcp.get("servers")
            if isinstance(servers, dict) and SERVER_NAME in servers:
                del servers[SERVER_NAME]
                changed = True
            if not changed:
                return "unchanged", old_text
            return "remove", _format_json(root)

        container = _opencode_container(root, creating=True)
        entry = _json_entry(spec, python_exec, launcher)
        if container.get(SERVER_NAME) == entry:
            return "unchanged", old_text
        container[SERVER_NAME] = entry
        return ("update" if exists else "create"), _format_json(root)

    # Standard mcpServers schema: claude-code, cursor, antigravity, copilot
    servers = root.get("mcpServers")
    if action == "disconnect":
        if servers is None:
            return "unchanged", old_text
        if not isinstance(servers, dict):
            raise ConnectError("Expected JSON object at 'mcpServers'.")
        if SERVER_NAME not in servers:
            return "unchanged", old_text
        del servers[SERVER_NAME]
        return "remove", _format_json(root)

    if servers is None:
        servers = {}
        root["mcpServers"] = servers
    elif not isinstance(servers, dict):
        raise ConnectError("Expected JSON object at 'mcpServers'.")
    entry = _json_entry(spec, python_exec, launcher)
    if servers.get(SERVER_NAME) == entry:
        return "unchanged", old_text
    servers[SERVER_NAME] = entry
    return ("update" if exists else "create"), _format_json(root)


def _normalize_toml_section(header_body: str) -> str:
    return ".".join(part.strip() for part in header_body.strip().split("."))


def _is_canopy_toml_section(section: str) -> bool:
    return any(section == root or section.startswith(root + ".") for root in _CANOPY_TOML_SECTIONS)


def _strip_canopy_toml_sections(text: str) -> tuple[str, bool]:
    lines = text.splitlines(keepends=True)
    kept: list[str] = []
    pending_comments: list[str] = []
    skipping = False
    removed = False
    for line in lines:
        match = _TOML_HEADER_RE.match(line)
        if match:
            section = _normalize_toml_section(match.group(1))
            if _is_canopy_toml_section(section):
                # Comments before the next non-Canopy header are kept once we leave Canopy.
                skipping = True
                removed = True
                continue
            if pending_comments:
                kept.extend(pending_comments)
                pending_comments.clear()
            skipping = False
            kept.append(line)
            continue
        if skipping:
            stripped = line.lstrip()
            if stripped.startswith("#"):
                pending_comments.append(line)
            elif not stripped:
                if pending_comments:
                    pending_comments.append(line)
            # Non-comment assignment lines belong to the removed Canopy section.
            continue
        kept.append(line)
    if pending_comments:
        # Preserve trailing standalone comments at EOF.
        kept.extend(pending_comments)
    result = "".join(kept)
    if removed:
        result = re.sub(r"\n{3,}", "\n\n", result)
        if result and not result.endswith("\n"):
            result += "\n"
    return result, removed


def _without_canopy_toml(parsed: dict[str, Any]) -> dict[str, Any]:
    cleaned = dict(parsed)
    servers = cleaned.get("mcp_servers")
    if isinstance(servers, dict):
        rest = {k: v for k, v in servers.items() if k != SERVER_NAME}
        if rest:
            cleaned["mcp_servers"] = rest
        else:
            cleaned.pop("mcp_servers", None)
    return cleaned


def _toml_transform(
    spec: AgentSpec,
    exists: bool,
    old_text: str,
    *,
    action: str,
    python_exec: str,
    launcher: str,
) -> tuple[str, str]:
    parsed_old: dict[str, Any] = {}
    if exists and old_text.strip():
        try:
            parsed_old = tomllib.loads(old_text)
        except tomllib.TOMLDecodeError as exc:
            raise ConnectError(f"Existing config is invalid TOML ({exc}). Nothing changed.") from exc

    existing_servers = parsed_old.get("mcp_servers")
    if existing_servers is not None and not isinstance(existing_servers, dict):
        raise ConnectError("Existing TOML 'mcp_servers' must be a table. Nothing changed.")

    if action == "disconnect":
        if not isinstance(existing_servers, dict) or SERVER_NAME not in existing_servers:
            return "unchanged", old_text
        new_text, removed = _strip_canopy_toml_sections(old_text)
        if not removed:
            raise ConnectError("Cannot safely remove inline mcp_servers.canopy entry. Edit the file manually.")
        parsed_new = tomllib.loads(new_text) if new_text.strip() else {}
        if _without_canopy_toml(parsed_new) != _without_canopy_toml(parsed_old):
            raise ConnectError("Refusing edit because another TOML setting would change.")
        return "remove", new_text

    desired_args = ["-I", launcher, "--host", spec.id]
    desired_entry = {"command": python_exec, "args": desired_args}
    if isinstance(existing_servers, dict) and existing_servers.get(SERVER_NAME) == desired_entry:
        return "unchanged", old_text

    # Guard against inline dotted keys like `mcp_servers.canopy.command = ...` before table headers.
    stripped, _ = _strip_canopy_toml_sections(old_text)
    if stripped.strip():
        parsed_stripped = tomllib.loads(stripped)
        if isinstance(parsed_stripped.get("mcp_servers"), dict) and SERVER_NAME in parsed_stripped["mcp_servers"]:
            raise ConnectError("Cannot safely replace inline mcp_servers.canopy entry. Edit the file manually.")

    block = (
        f"[mcp_servers.{SERVER_NAME}]\n"
        f"command = {_toml_string(python_exec)}\n"
        f'args = ["-I", {_toml_string(launcher)}, "--host", {_toml_string(spec.id)}]\n'
    )
    if stripped and not stripped.endswith("\n"):
        stripped += "\n"
    separator = "\n" if stripped.strip() else ""
    new_text = (stripped.rstrip("\n") + "\n" + separator + block) if stripped.strip() else block

    parsed_new = tomllib.loads(new_text)
    if _without_canopy_toml(parsed_new) != _without_canopy_toml(parsed_old):
        raise ConnectError("Refusing edit because another TOML setting would change.")
    if parsed_new.get("mcp_servers", {}).get(SERVER_NAME) != desired_entry:
        raise ConnectError("Generated TOML entry failed validation.")
    return ("update" if exists else "create"), new_text


def _make_diff(path: Path, old_text: str, new_text: str, status: str) -> str:
    if status == "unchanged":
        return ""
    return "".join(difflib.unified_diff(
        old_text.splitlines(keepends=True),
        new_text.splitlines(keepends=True),
        fromfile=f"{path} (before)" if status != "create" else "/dev/null",
        tofile=f"{path} (after)",
    ))


def _backup_file(path: Path) -> Path:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    candidate = path.with_name(f"{path.name}.bak.{stamp}")
    counter = 1
    while candidate.exists() or candidate.is_symlink():
        candidate = path.with_name(f"{path.name}.bak.{stamp}-{counter}")
        counter += 1
    shutil.copy2(path, candidate)
    return candidate


def _atomic_write(path: Path, content: str, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.canopy-", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def plan_agent(
    spec: AgentSpec,
    *,
    home: Path,
    action: str,
    python_exec: str | None = None,
    launcher: Path | None = None,
) -> PlanResult:
    if action not in ("connect", "disconnect"):
        raise ConnectError(f"Unsupported action: {action}")
    path = home / spec.rel_path
    exists, old_text, _ = _read_regular_file(path)
    py_path = python_exec or sys.executable
    launcher_path = str((launcher or default_launcher_path()).resolve())

    if spec.fmt == "json":
        status, new_text = _json_transform(
            spec, exists, old_text, action=action, python_exec=py_path, launcher=launcher_path
        )
    elif spec.fmt == "toml":
        status, new_text = _toml_transform(
            spec, exists, old_text, action=action, python_exec=py_path, launcher=launcher_path
        )
    else:
        raise ConnectError(f"Unsupported config format: {spec.fmt}")

    # Refuse to ever write an ambient pairing token into an agent config.
    ambient_token = os.getenv("CANOPY_MCP_TOKEN", "")
    if ambient_token and ambient_token in new_text:
        raise ConnectError("Refusing to write a pairing token into an agent configuration file.")

    return PlanResult(
        agent=spec,
        path=path,
        status=status,
        old_text=old_text,
        new_text=new_text,
        diff=_make_diff(path, old_text, new_text, status),
    )


def apply_plan(plan: PlanResult) -> PlanResult:
    if plan.status == "unchanged":
        return plan
    exists, current_text, mode = _read_regular_file(plan.path)
    if (exists and current_text != plan.old_text) or (not exists and plan.status != "create"):
        raise ConnectError(f"Config changed before writing: {plan.path}. This file was left unchanged.")
    backup = _backup_file(plan.path) if exists else None
    _atomic_write(plan.path, plan.new_text, mode)
    return PlanResult(
        agent=plan.agent,
        path=plan.path,
        status=plan.status,
        old_text=plan.old_text,
        new_text=plan.new_text,
        diff=plan.diff,
        backup_path=backup,
        applied=True,
    )


def resolve_agents(selected: list[str] | None) -> list[AgentSpec]:
    if not selected or "all" in selected:
        return list(AGENTS)
    resolved: list[AgentSpec] = []
    for name in selected:
        key = name.strip().lower()
        if key not in AGENTS_BY_ID:
            valid = ", ".join(AGENTS_BY_ID)
            raise ConnectError(f"Unknown agent '{name}'. Choose from: {valid}, or all.")
        spec = AGENTS_BY_ID[key]
        if spec not in resolved:
            resolved.append(spec)
    return resolved


def run_connect_cli(
    *,
    action: str,
    selected_agents: list[str] | None = None,
    home: Path | None = None,
    python_exec: str | None = None,
    launcher: Path | None = None,
    dry_run: bool = False,
    yes: bool = False,
    input_fn: Callable[[str], str] = input,
    stream: Any = None,
) -> int:
    out = sys.stdout if stream is None else stream
    base_home = Path.home() if home is None else home
    try:
        specs = resolve_agents(selected_agents)
        plans = [
            plan_agent(spec, home=base_home, action=action, python_exec=python_exec, launcher=launcher)
            for spec in specs
        ]
    except ConnectError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    pending = [plan for plan in plans if plan.status != "unchanged"]
    for plan in plans:
        if plan.status == "unchanged":
            label = "already configured" if action == "connect" else "not configured"
            print(f"{plan.agent.display_name} ({plan.path}): {label} (no change)", file=out)
        else:
            print(f"=== {plan.agent.display_name} ({plan.path}) [{plan.status}] ===", file=out)
            out.write(plan.diff)
            if plan.diff and not plan.diff.endswith("\n"):
                out.write("\n")

    if not pending:
        return 0
    if dry_run:
        print("Dry run only. No files were changed.", file=out)
        return 0

    if not yes:
        if not sys.stdin.isatty():
            print("Pass --yes to apply these changes, or --dry-run to preview only.", file=out)
            return 2
        answer = input_fn("Apply these changes? Backups will be saved first. [y/N]: ").strip().lower()
        if answer not in ("y", "yes"):
            print("Cancelled. No files were changed.", file=out)
            return 0

    verb = "Updated" if action == "connect" else "Removed Canopy from"
    applied = 0
    failed = False
    for index, plan in enumerate(pending):
        try:
            result = apply_plan(plan)
        except (ConnectError, OSError) as exc:
            out.flush()
            print(f"Error: {plan.agent.display_name} ({plan.path}) failed: {exc}", file=sys.stderr)
            skipped = ", ".join(str(later.path) for later in pending[index + 1:])
            if skipped:
                print(f"Not attempted: {skipped}", file=sys.stderr)
            if applied:
                print("Changes reported above were already applied and remain in place.", file=sys.stderr)
            failed = True
            break
        applied += 1
        note = f" (backup: {result.backup_path})" if result.backup_path else ""
        print(f"{verb} {result.agent.display_name}: {result.path}{note}", file=out, flush=True)

    if failed and not applied:
        return 1
    if action == "connect":
        print(
            "Next: run `scripts/claude-mcp.py --init --host <agent>` once for each connected agent "
            "to create separate local pairing tokens, then launch Canopy with CANOPY_MCP_PAIRS set "
            "to the comma-separated digests.",
            file=out,
        )
    return 1 if failed else 0
