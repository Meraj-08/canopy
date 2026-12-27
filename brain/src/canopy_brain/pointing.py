"""One local action against an already authorized image. Never plan from a hint."""
import asyncio
import re
import shlex

from .commands import CommandParseError, parse_command
from .decider import direct_only


def proposal(session, text, data):
    if (not isinstance(data, dict) or set(data) != {"refs", "seq", "pixels"}
            or type(data["seq"]) is not int or data["seq"] != session.latest_frame_seq
            or not session.can_review_gesture() or session.pending_effect):
        return None
    refs, pixels = data["refs"], data["pixels"]
    if (not isinstance(refs, list) or not isinstance(pixels, list)
            or len(refs) not in (1, 2) or any(type(r) is not int or r not in session.elements for r in refs)
            or len(set(refs)) != len(refs)):
        return None
    source = r"(?:that|this(?: one)?|यह|इसे|इसको|yeh|ise|isko)"
    here = r"(?:here|यहाँ|यहां|yahan|yaha)"
    finish = r"(?:करो|कर दो|karo|kar do)"
    click = rf"(?:(?:click|press|क्लिक) {source}|{source} (?:पर |pe |par )?(?:(?:click|press|क्लिक)(?: {finish})?|दबाओ|dabao))"
    move = rf"(?:(?:move|drag) {source} {here}|{source} {here} (?:(?:move|drag|मूव|ड्रैग) {finish}|रखो|रख दो|rakho|rakh do))"
    words = " ".join(text.lower().strip(".!?।").split())
    if not re.fullmatch("(?:please )?" + (click if len(refs) == 1 else move), words):
        return None
    controls = [session.elements[r] for r in refs]
    if any(e.secure or not e.enabled or e.ambiguous or e.same_label or not e.label for e in controls):
        return None
    if len(refs) == 1:
        if session.general_act and not pixels:
            return parse_command(f"click #{refs[0]}")
        return None
    if (session.active_app != "com.apple.finder" or len(pixels) != 4
            or any(type(p) is not int or not 0 <= p < 4096 for p in pixels)
            or any(session.privacy.scrub_label(e.label)[1] for e in controls)):
        return None
    # Only values from the existing AX observation, quoted as individual data fields.
    try:
        return parse_command(shlex.join(["reviewed_drag", *map(str, pixels), *(e.label for e in controls)]))
    except CommandParseError:
        return None


async def run_pointing(session, task, data):
    task.resumable = False
    task.status, task.summary = "blocked", "Point again in the shared window and repeat the request."
    command = proposal(session, task.text, data)
    if command:
        session.stream_guard.begin_turn()
        revision = session.observation_id
        token = direct_only.set(True)
        try:
            result = await session.process_command(
                command, provider_name="local:pointing", task=task,
                gesture_deadline=asyncio.get_running_loop().time() + 45,
                gesture_frame=(session.latest_frame_seq, session.latest_frame_jpeg))
        finally:
            direct_only.reset(token)
        if (result.get("ok") and result["status"] == "verified"
                and result.get("dispatch_certainty") == "observed_effect"
                and session.observation_id == revision + 1 and not session.pending_effect):
            task.status, task.summary = "completed", "Verified the action."
        elif result.get("dispatch_certainty") in ("possibly_sent", "dispatched") or session.pending_effect:
            task.status, task.summary = "handoff", "Check the window. I couldn’t verify the action."
    return dict(task=task.to_dict(), results=[])
