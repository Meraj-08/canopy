"""Project task context for the actual planner recipient, including fallback attempts."""
import json
import math

from .commands import CommandKind
from .goal_check import APP_NAMES
from .providers import DEFAULT_BASE_URLS, ProviderSpec

COMPANIES = {"openai": "OpenAI", "codex-app-server": "OpenAI", "gemini": "Google",
             "antigravity-acp": "Google", "anthropic": "Anthropic", "grok-acp": "xAI"}
# AXButton is not proof of a generic label. A file or a note can itself be a button.
_FIELDS = {"AXButton", "AXTextField", "AXSearchField", "AXTextArea", "AXCheckBox", "AXRadioButton"}
_ROLES = _FIELDS | {"AXStaticText", "AXRow", "AXLink", "AXMenuItem", "AXPopUpButton",
                    "AXScrollArea", "AXScrollBar", "AXTabGroup", "AXGroup", "AXCell"}
_NAMES = {"Search", "Find", "Next", "Previous", "Back", "Forward", "OK", "Cancel", "Done",
          "Open", "Save", "Close", "New", "Edit", "Delete", "Send", "To", "Subject", "Body",
          "Compose", "New Message", "New Note", "Continue", "Export", "Share", "Replace"}
_ACTIONS = {kind.value for kind in CommandKind} | {"observe", "wait"}
_STATUSES = {"verified", "dispatched", "blocked", "stale", "refreshed", "failed", "unverified"}


def approved(choice: object, spec: ProviderSpec) -> bool:
    company = COMPANIES.get(spec.vendor)
    return (company is not None and spec.base_url in (None, DEFAULT_BASE_URLS.get(spec.vendor))
            and isinstance(choice, dict) and choice.get("send_names_and_text") is True
            and choice == dict(provider=spec.full_name, company=company, send_names_and_text=True))


def _progress(rows):
    for row in rows:
        out = {}
        if row.get("action") in _ACTIONS:
            out["action"] = row["action"]
        if row.get("status") in _STATUSES:
            out["status"] = row["status"]
        for key in ("ref", "verified_steps", "dispatched_unproven", "literal_in_goal",
                    "readback_matched", "file_exists", "display_id", "verified_geometry_matched"):
            if type(row.get(key)) in (bool, int):
                out[key] = row[key]
        for key in ("before", "after", "app"):
            if row.get(key) in APP_NAMES:
                out[key] = row[key]
        yield out


def basic_prompt(prompt: str) -> str:
    """Preserve the submitted request and structural progress, never arbitrary window strings."""
    # A direct text-only request has no attached observation. Both task producers
    # (describe and verify_goal) serialize structured JSON objects.
    if not prompt.lstrip().startswith("{"):
        return prompt
    data = json.loads(prompt)
    safe = {"goal": data["goal"]}
    for key in ("app", "final_app"):
        if data.get(key) in APP_NAMES:
            safe[key] = data[key]
    for key in ("feedback", "receipts", "unproven_steps"):
        if key in data:
            safe[key] = list(_progress(data[key]))
    if "controls" in data:
        controls = []
        for row in data["controls"]:
            role = row["role"] if row["role"] in _ROLES else "AXUnknown"
            label = row["label"] if role in _FIELDS and row["label"] in _NAMES else ""
            frame = row["frame"]
            if len(frame) != 4 or any(type(n) not in (float, int) or not math.isfinite(n) for n in frame):
                continue
            controls.append(dict(role=role, label=label, ref=row["ref"], frame=frame,
                                 enabled=row["enabled"], focused=row["focused"], ambiguous=row["ambiguous"]))
        safe.update(mode=data["mode"], controls=controls,
                    verified_goal_steps_1_based=data["verified_goal_steps_1_based"])
        if data.get("ax_scan") in ("complete", "truncated", "ambiguous", "unavailable"):
            safe["ax_scan"] = data["ax_scan"]
    return json.dumps(safe, ensure_ascii=False, separators=(",", ":"))
