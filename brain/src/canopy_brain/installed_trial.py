"""One disposable planner task for the headless Canopy entry point. No action dispatcher."""
from __future__ import annotations

import asyncio
import json
import re
import sys

from .commands import CommandKind, parse_command
from .egress.policy import EgressPolicy, LOCAL_VENDORS
from .providers import OpenAICompatibleAdapter, parse_provider_spec


class _TrialAdapter(OpenAICompatibleAdapter):
    """Require the server to identify the selected model and finish the turn."""

    completed = False

    def _decode(self, chunk: dict) -> tuple[str, bool]:
        if chunk.get("model") != self.spec.model:
            raise ValueError("model mismatch")
        text, self.completed = super()._decode(chunk)
        return text, self.completed


async def trial(request: dict) -> dict:
    if request.get("confirmLocalOnly") is not True:
        raise ValueError("local server confirmation required")
    planner = request["planner"]
    vendor, _, model = planner.partition(":")
    if (vendor not in LOCAL_VENDORS or not re.fullmatch(r"[\w./:-]{1,160}", model, re.ASCII)
            or "cloud" in model.lower()):
        raise ValueError("local model required")
    left, right = request["left"], request["right"]
    if not all(re.fullmatch("[A-F0-9]{8}", part) for part in (left, right)) or left == right:
        raise ValueError("bad challenge")

    adapter = _TrialAdapter(parse_provider_spec(planner), egress=EgressPolicy(local_only_mode=True))
    prompt = (
        f"Left code: {left}. Right code: {right}. "
        'Return just one Canopy command: type "RIGHT-LEFT" with the actual codes in that order. '
        "Do not include a done command or any other text."
    )
    lines = [line async for line in adapter.stream_lines(
        prompt=prompt, system='You create one Canopy type "text" command for a disposable text field.'
    )]
    if not adapter.completed or len(lines) != 1:
        raise ValueError("expected one completed command")
    command = parse_command(lines[0])
    if not command or command.kind != CommandKind.TYPE or not re.fullmatch(
        "[A-F0-9]{8}-[A-F0-9]{8}", command.args["text"]
    ):
        raise ValueError("invalid text")
    # Only the value reaches the harness-owned output file. Never dispatch model commands.
    return {"planner": adapter.spec.full_name, "value": command.args["text"]}


def main() -> int:
    try:
        request = json.loads(sys.stdin.buffer.read(1025))
        result = asyncio.run(asyncio.wait_for(trial(request), timeout=60))
    except Exception:
        # Provider bodies, malformed input and planner output are not diagnostics.
        return 2
    print(json.dumps(result))
    return 0
