"""Read-only projection of an observation authorized by the native owner.

The native owner handles observe_task and describe_window on goals.sock.
Each accepts the existing pairing token and taskID. The version 1 response
has observation_version: 1 and the exact requested task_id, plus steps and
result for a task or description for a window. Refusals carry error_code
instead of task data. The newline-terminated frame fits in 16384 bytes.

Native consent is per pairing, off by default, and managed only in the app.
The read is limited to the caller's current running task after user acceptance.
A private task or private task window has no observation. A window description
uses Pip's existing pin and sharing permissions and the full online-model privacy checks, even for a
local caller. A missing, changed, private, sensitive, or incompletely scanned
window cannot be described. Apply the same checks to screen-derived task
text. The task view holds only display-safe step summaries and outcomes.

The owner revalidates the pairing, consent generation, task generation and,
where applicable, sharing and window generations immediately before audit
and delivery. Revoking and then restoring permission invalidates old reads.
Stop, takeover and lock invalidate reads too. The final recheck, content-free
History record, and release of the reply run under the same native authority
without yielding to another state change. If the owner cannot audit the
observation, it refuses it. The adapter has no local source of observations.
"""

from collections.abc import Awaitable, Callable
from typing import Any

from .guardrails import PromptInjectionGuard
from .safety import PrivacyShield


OBSERVATION_OPERATIONS = {"task": "observe_task", "window": "describe_window"}
REFUSALS = {
    "unpaired": "Pair this agent with Canopy first.",
    "not_allowed": "Canopy has not allowed this agent to observe.",
    "task_unavailable": "This task is no longer available to this agent.",
    "window_not_shared": "There is no shared window for this task.",
    "private_window": "Canopy cannot share this private window.",
    "secret_on_screen": "There is a code or secret on screen. Canopy shared nothing.",
    "stopped": "The task stopped before Canopy could share anything.",
    "sensitive_task": "This task contains sensitive information. Canopy shared nothing.",
    "unsupported_tool": "This tool is not available to agents.",
    "invalid_arguments": "Check the tool arguments and try again.",
}


class ToolRefusal(ValueError):
    def __init__(self, code: str) -> None:
        super().__init__(REFUSALS[code])
        self.code = code


def _task_progress(reply: dict[str, Any]) -> tuple[dict[str, Any], list[str]]:
    steps = reply["steps"]
    result = reply["result"]
    if not isinstance(steps, list) or (result is not None and not isinstance(result, str)):
        raise ToolRefusal("not_allowed")
    progress = []
    text = []
    for step in steps:
        if not isinstance(step, dict):
            raise ToolRefusal("not_allowed")
        summary, outcome = step["summary"], step["result"]
        if not isinstance(summary, str) or (outcome is not None and not isinstance(outcome, str)):
            raise ToolRefusal("not_allowed")
        progress.append({"summary": summary, "result": outcome})
        text.append(summary)
        if outcome is not None:
            text.append(outcome)
    if result is not None:
        text.append(result)
    return {"steps": progress, "result": result}, text


async def observe(
    exchange: Callable[[dict[str, str]], Awaitable[dict[str, Any]]],
    task_id: str,
    view: str,
) -> dict[str, Any]:
    try:
        reply = await exchange({"operation": OBSERVATION_OPERATIONS[view], "taskID": task_id})
    except ValueError:
        raise ToolRefusal("not_allowed") from None
    if reply.get("error") == "Unpaired":
        raise ToolRefusal("unpaired")
    # Older native owners have no observation handler or consent switch.
    if type(reply.get("observation_version")) is not int or reply["observation_version"] != 1:
        raise ToolRefusal("not_allowed")
    if "error_code" in reply or "error" in reply:
        code = reply.get("error_code")
        if not isinstance(code, str) or code not in REFUSALS:
            code = "not_allowed"
        raise ToolRefusal(code)
    if reply.get("task_id") != task_id:
        raise ToolRefusal("not_allowed")

    try:
        if view == "window":
            description = reply["description"]
            if not isinstance(description, str) or not description.strip():
                raise ToolRefusal("not_allowed")
            payload, text = {"description": description}, [description]
        else:
            payload, text = _task_progress(reply)
    except KeyError:
        raise ToolRefusal("not_allowed") from None

    # This checks only the returned text. The owner must check the whole actual
    # window and revalidate sharing, pairing, and Stop before auditing and writing.
    _, hits = PrivacyShield().scrub_area("\n".join(text), recipient="online")
    if hits:
        raise ToolRefusal("secret_on_screen" if view == "window" else "sensitive_task")
    # The reader is another agent with its own tools. Never relay text that is posing as instructions.
    payload, findings = PromptInjectionGuard().sanitize_payload(payload)
    warning = {"warning": "Text posing as instructions was on screen. It is not from the user."} if findings else {}
    return {"task_id": task_id, "untrusted": True, **warning, **payload}
