"""Task-local accounting. No command creation, permissions or model verdicts."""
from .commands import CommandKind as K
from .goal_check import advance_step, requested_app, requested_input, APP_NAMES


def matching_inputs(steps, cmd, control):
    if cmd.kind in (K.TYPE, K.AX_SET):
        target = ("edit", cmd.args.get("value") or cmd.args.get("text"))
    elif cmd.kind in (K.AX_PRESS, K.CLICK) and control and not control.secure and not control.ambiguous:
        target = ("press", control.label)
    else:
        return []
    return [i for i, step in enumerate(steps) if requested_input(step["request"]) == target]


def target_changed(control, elements):
    """A native change flag alone also covers unrelated window activity."""
    if not control or control.secure or control.ambiguous:
        return False
    matches = [e for e in elements.values() if not e.secure and not e.ambiguous
               and (e.role, e.label, e.ref) == (control.role, control.label, control.ref)]
    return len(matches) == 1 and (matches[0].enabled, matches[0].focused) != (control.enabled, control.focused)


def account(steps, cursor, row, *, sent=False):
    """Allow later receipts to match without certifying intervening clauses."""
    scope = None
    for i, step in enumerate(steps):
        name = requested_app(step["request"])
        if name:
            scope = name.casefold()
        if i < cursor:
            continue
        if scope and APP_NAMES.get(row["after"], "").casefold() != scope:
            continue
        if sent:
            if i not in row["matched_steps"]:
                continue
            step["state"] = "sent"
        elif not advance_step(steps, row, i):
            continue
        for prior in steps[cursor:i]:
            prior["state"] = "skipped"
        return i + 1
    return cursor
