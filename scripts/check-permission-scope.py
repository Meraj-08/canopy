#!/usr/bin/env python3
"""Fail if anything except Canopy.app starts to need Accessibility, Input Monitoring or Screen Recording.

macOS lists every program that asks for these. Users should only ever see one entry: Canopy.
Usage: scripts/check-permission-scope.py [repository root]
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

# Adding a name here means the program was reviewed and can never appear in those lists.
EXECUTABLES = {"Canopy", "CanopySmoke", "FieldNotes", "WatchFixture"}
BUNDLES = {"${BUNDLE_ID_PREFIX}.$name", "dev.canopy.WatchFixture"}
ASKS_IN = "Sources/CanopyBrainClient/PermissionRequest.swift"

ASKS = re.compile(r"\b(AXIsProcessTrustedWithOptions|CGRequest(?:ListenEvent|PostEvent|ScreenCapture)Access|"
                  r"IOHIDRequestAccess)\s*\(")
CONTROLS = re.compile(r"\b(AXIsProcessTrusted|AXUIElementCreate\w+|AXObserverCreate\w*|CGWindowListCreateImage|"
                      r"CGEventTapCreate|CGEventPost|SCStream|IOHIDCheckAccess)\s*\(|"
                      r"\b(CGEvent\.tapCreate|SCScreenshotManager|SCShareableContent)\b|\.post\(tap:")
# Reading the current status, or the program's own window, needs no permission and asks for none.
HARMLESS = {
    "Sources/CanopySmoke/": re.compile(r"AXIsProcessTrusted\(\)"),
    "Sources/WatchFixture/": re.compile(r"AXUIElementCreateApplication\(getpid\(\)\)"),
}
SCRIPT_CONTROLS = re.compile(r"System Events|\bcliclick\b|pyautogui|pynput|\btccutil\b|TCC\.db|AXUIElement|"
                             r"CGEvent|CGRequest\w+|\bscreencapture\b")
PERMISSION = re.compile(r"Accessibility|Input Monitoring|Screen (?:& System Audio )?Recording|"
                        r"App Protection Override", re.I)
GRANT = re.compile(r"\b(approv\w+|grant\w*|authori[sz]\w+|allow\w*|enabl\w+|turn(?:ed)? on|switch(?:ed)? on|add(?:ed)?)\b", re.I)
OTHER_PROGRAM = re.compile(r"(?<![\w/.-])[\w./-]*?(?!Canopy\.app)\b(\w+\.app)\b|"
                           r"\b(?:to|for|enable|approve|authori[sz]e|allow|add|grant)\s+(?:the\s+|that\s+|your\s+)?"
                           r"((?:\w+[ -])?(?:helper|runner|test executable|Terminal|iTerm|Python|python3))\b", re.I)
BUNDLE_ID = re.compile(r"CFBundleIdentifier</key>\s*<string>([^<]+)<")
# Notes about how a different product works.
FOREIGN_DOCS = re.compile(r"^docs/freefall")


def tracked(root: Path) -> list[str]:
    done = subprocess.run(["git", "-C", str(root), "ls-files", "-co", "--exclude-standard"],
                          capture_output=True, text=True)
    if done.returncode == 0 and done.stdout:
        return [name for name in done.stdout.splitlines() if (root / name).is_file()]
    return [str(path.relative_to(root)) for path in sorted(root.rglob("*")) if path.is_file()]


def package_targets(text: str) -> tuple[set[str], dict[str, set[str]]]:
    """Executable names, and each target's direct dependencies."""
    executables: set[str] = set()
    dependencies: dict[str, set[str]] = {}
    starts = list(re.finditer(r"\.(executableTarget|target)\(\s*name:\s*\"(\w+)\"", text))
    ends = [match.start() for match in re.finditer(r"\.(?:executableTarget|target|testTarget)\(", text)] + [len(text)]
    for start in starts:
        body = text[start.end():min(end for end in ends if end > start.start())]
        listed = re.search(r"dependencies:\s*\[(.*?)\]", body, re.S)
        dependencies[start[2]] = set(re.findall(r'"(\w+)"', listed[1])) if listed else set()
        if start[1] == "executableTarget":
            executables.add(start[2])
    return executables, dependencies


def linked_into(name: str, dependencies: dict[str, set[str]]) -> set[str]:
    found: set[str] = set()
    queue = [name]
    while queue:
        target = queue.pop()
        if target not in found:
            found.add(target)
            queue.extend(dependencies.get(target, ()))
    return found


def problems(root: Path) -> list[str]:
    found: list[str] = []
    package = root / "Package.swift"
    executables, dependencies = package_targets(package.read_text(encoding="utf-8")) if package.is_file() else (set(), {})
    for name in sorted(executables - EXECUTABLES):
        found.append(f"Package.swift: new program {name}. Only Canopy may need these permissions.")
    in_canopy = linked_into("Canopy", dependencies)
    # A library nothing links cannot run by itself. One linked only into another program can.
    elsewhere = set().union(*(linked_into(name, dependencies) for name in executables - {"Canopy"})) - in_canopy

    for name in tracked(root):
        path = Path(name)
        if name in {"scripts/check-permission-scope.py", "brain/tests/test_permission_scope.py"}:
            continue
        kind = path.suffix.lower()
        is_script = kind in {".sh", ".py", ".yml", ".yaml", ".command"} or path.name == "Makefile"
        is_doc = kind == ".md" and not FOREIGN_DOCS.match(name)
        if not (kind in {".swift", ".plist"} or is_script or is_doc):
            continue
        text = (root / name).read_text(encoding="utf-8", errors="replace")
        is_test = name.startswith(("Tests/", "brain/tests/")) or path.stem.endswith("-test")

        def report(offset: int, message: str) -> None:
            found.append(f"{name}:{text.count(chr(10), 0, offset) + 1}: {message}")

        if kind == ".swift":
            code = re.sub(r"//[^\n]*", lambda match: " " * len(match[0]), text)
            if name != ASKS_IN:
                for match in ASKS.finditer(code):
                    report(match.start(), f"{match[1]} asks macOS for access. Only {ASKS_IN} may.")
            part = path.parts[1] if name.startswith("Sources/") and len(path.parts) > 2 else None
            if not is_test and (part is None or part in elsewhere):
                allowed = next((rule for prefix, rule in HARMLESS.items() if name.startswith(prefix)), None)
                for match in CONTROLS.finditer(code):
                    if not (allowed and allowed.match(code, match.start())):
                        report(match.start(), f"{match[0].strip()} reads or controls other apps outside Canopy.app.")
        if is_script and not is_test:
            for match in SCRIPT_CONTROLS.finditer(text):
                report(match.start(), f"{match[0]} would make this script's program need access.")
        if not is_test and not is_doc:
            for match in BUNDLE_ID.finditer(text):
                if match[1] not in BUNDLES:
                    report(match.start(), f"builds another app, {match[1]}. Review it and list it here first.")
        if (is_doc or is_script) and not is_test:
            for match in re.finditer(r"(?:[^\n]+\n?)+", text):
                # Tables and lists hold one instruction per line. Prose may wrap.
                block = match[0]
                rows = re.finditer(r"[^\n]+", block) if re.search(r"^\s*(\||[-*] |\d+\. |#)", block, re.M) or is_script \
                    else [match]
                for row in rows:
                    if not (PERMISSION.search(row[0]) and GRANT.search(row[0])):
                        continue
                    for other in OTHER_PROGRAM.finditer(row[0]):
                        start = (match.start() if row is not match else 0) + row.start() + other.start()
                        report(start, f"asks for access for {other[1] or other[2]}, not Canopy.")
    return found


def main() -> int:
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
    found = problems(root)
    print("\n".join(found) if found else "Only Canopy.app can need Accessibility, Input Monitoring or Screen Recording.")
    return int(bool(found))


if __name__ == "__main__":
    raise SystemExit(main())
