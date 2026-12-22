"""Offline only. Select one revision's brain/src via PYTHONPATH. No dispatch."""
import csv
import inspect
from pathlib import Path

from canopy_brain.commands import Command, CommandKind
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.safety import SafetyGate

KINDS = {"click": CommandKind.CLICK, "double_click": CommandKind.DOUBLE,
         "type": CommandKind.TYPE, "shortcut": CommandKind.PRESS}
BUNDLES = dict(F="finder", T="TextEdit", N="Notes", R="reminders", C="iCal",
               S="Safari", P="Preview", M="mail", Y="systempreferences")


def main():
    options = {"general": True} if "general" in inspect.signature(SafetyGate).parameters else {}
    gate = SafetyGate(confirmations_enabled=True, drive_consent=True, **options)
    with Path(__file__).with_name("controls.csv").open(encoding="utf-8", newline="") as source:
        for row in csv.DictReader(source):
            operation = row["operation"]
            if operation not in KINDS:
                continue
            task = row["id"]
            args = {"shortcut": {"keys": row["shortcut"]}, "type": {"text": row["value"]}}
            ref = 1 if operation in ("click", "double_click") else None
            cmd = Command(KINDS[operation], "fixture", args.get(operation, {}), element_ref=ref)
            element = AXElement(1, row["role"], row["label"], (0, 0, 10, 10), focused=True)
            result = gate.evaluate(cmd, mode=ExecutionMode.DRIVE, elements={1: element},
                                   active_app="com.apple." + BUNDLES[task[0]])
            print(task, row["step"], result.decision.value, result.reason)


if __name__ == "__main__":
    main()
