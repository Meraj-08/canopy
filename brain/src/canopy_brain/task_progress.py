"""Task-local accounting. No command creation, permissions or model verdicts."""
import hashlib
import json
import re
from collections import Counter

from .commands import CommandKind as K
from .goal_check import advance_step, requested_app, requested_input, APP_NAMES


def matching_inputs(steps, cmd, control):
    if cmd.kind in (K.TYPE, K.AX_SET):
        target = ("edit", cmd.args.get("value") or cmd.args.get("text"))
    elif cmd.kind in (K.AX_PRESS, K.CLICK, K.FOCUS) and control and not control.secure and not control.ambiguous:
        target = ("focus" if cmd.kind == K.FOCUS else "press", control.label)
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


def input_identity(app, window, cmd, control, elements):
    """In-memory replay key and co-visible peers. Never serialize text or AX data."""
    if cmd.kind in (K.TYPE, K.AX_SET):
        key = (app, "edit", cmd.args.get("value") or cmd.args.get("text"))
        if cmd.kind == K.TYPE:
            focused = [e for e in elements.values() if e.focused]
            control = focused[0] if len(focused) == 1 else None
    elif cmd.kind in (K.CLICK, K.AX_PRESS) and control and not control.secure:
        key = (app, "press", control.role, control.label)
    else:
        return (app, cmd.fingerprint), None, frozenset()
    if not control or control.secure or control.ambiguous:
        return key, None, frozenset()

    def location(e):
        return window, e.role, e.label, tuple(e.frame)

    peers = {e.ref: location(e) for e in elements.values()
             if not e.secure and not e.ambiguous and e.role == control.role}
    counts = Counter(peers.values())
    return key, (control.ref, location(control)), frozenset(
        (ref, loc) for ref, loc in peers.items() if counts[loc] == 1)


def repeats(identity, prior):
    key, target, peers = identity
    for old_key, original, old_peers in prior:
        if key != old_key:
            continue
        # A ref, label or frame changing between scans cannot establish a
        # second target. Both controls must be distinguishable in both scans.
        if original == target or not {original, target} <= (old_peers & peers):
            return True
    return False


def unconditional_sequence(goal, steps):
    """Recognize the original request, not the lossy progress checklist."""
    parts = re.split(r" (?:then|फिर|phir) ", goal, flags=re.I)
    if len(parts) < 2 or parts != [step["request"] for step in steps]:
        return False
    for part in parts:
        if requested_app(part) and re.fullmatch(r"(?:open .+|.+ (?:खोलो|kholo))", part, re.I):
            continue
        literal = r'"[^"]+"'
        if not re.fullmatch(rf'(?:(?:press|type|likho|लिखो) {literal}|{literal} (?:दबाओ|dabao))',
                            part, re.I):
            return False
    return True


def navigation_step(steps, cursor, app, elements):
    """Resolve only an explicit app or a unique tab in the just-opened app."""
    if cursor >= len(steps):
        return None
    request = steps[cursor]["request"]
    if name := requested_app(request):
        return f'open "{name}"'
    if not cursor or not (name := requested_app(steps[cursor - 1]["request"])):
        return None
    if APP_NAMES.get(app, "").casefold() != name.casefold():
        return None
    target = requested_input(request)
    if not target or target[0] != "press" or not target[1].strip():
        return None
    matches = [e for e in elements.values() if e.label == target[1]]
    if len(matches) != 1:
        return None
    tab = matches[0]
    if tab.role == "AXTab" and tab.enabled and not (tab.secure or tab.ambiguous or tab.same_label):
        return f"ax_press #{tab.ref}"
    return None


def fingerprint(value) -> str:
    """Internal equality check only. Persist exclusively inside the encrypted checkpoint."""
    return hashlib.sha256(json.dumps(value, separators=(",", ":")).encode()).hexdigest()


def target_context(elements, *, include_values=True, selection_only=False) -> str:
    # AX references churn. Pin the editor, visible before-state and selected document/tab,
    # ignoring unrelated banners and changes in enumeration order.
    return fingerprint(sorted(fingerprint((
        e.role, e.label, tuple(map(float, e.frame)), e.focused and not selection_only, e.selected,
        e.enabled, e.ambiguous, e.secure, e.value_preview if include_values else None, e.detail,
    )) for e in elements.values() if e.selected or (e.focused and not selection_only)))
