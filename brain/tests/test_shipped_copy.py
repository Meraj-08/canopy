"""Run directly to enforce the check, optionally against a staged Canopy.app."""
import argparse
import ast
from pathlib import Path
import re
import sys
import unittest
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
APP_TARGETS = ("Canopy", "CanopyEngine", "CanopyCore", "CanopySpeech", "CanopyDesktop",
               "CanopyBrainClient", "CanopyOverlay", "CanopyBrowser")
BANNED = re.compile(r"fake:demo|\b(?:simulation|sample\s+note|demo|dry\s+run)\b", re.I)
SWIFT = re.compile(r'//[^\n]*|/\*.*?\*/|"""(.*?)"""|"((?:\\.|[^"\\])*)"', re.S)


def literals(path):
    source = path.read_text(encoding="utf-8")
    if path.suffix == ".swift":
        for match in SWIFT.finditer(source):
            if not match.group().startswith('"'):
                continue
            value = match[1] or match[2] or ""
            # Migration checks compare the old setting without selecting it.
            if value == "fake:demo" and source[:match.start()].rstrip().endswith(("==", "!=")):
                continue
            yield source.count("\n", 0, match.start()) + 1, value
        return

    tree = ast.parse(source)
    ignored = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            if ast.get_docstring(node) is not None:
                ignored.add(node.body[0].value)
        if isinstance(node, ast.Compare):
            ignored.update(node.comparators)
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "compile":
            ignored.update(node.args[:1])
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "ProviderSpec":
            # A provider identifier is not display copy.
            ignored.update(node.args[:2])
    for node in ast.walk(tree):
        if isinstance(node, ast.Constant) and isinstance(node.value, str) and node not in ignored:
            yield node.lineno, node.value


def findings(bundle=None):
    brain = (bundle / "Contents/Resources" if bundle else ROOT) / "brain/src/canopy_brain"
    if not (brain / "cli.py").is_file():
        raise FileNotFoundError(brain)
    paths = list(brain.rglob("*.py"))
    # Source disambiguates a saved-value migration from a default, which share
    # the same string in the compiled executable.
    for target in APP_TARGETS:
        paths.extend((ROOT / "Sources" / target).rglob("*.swift"))
    for path in sorted(paths):
        for line, value in literals(path):
            if match := BANNED.search(value):
                yield f"{path.name}:{line} {match.group()}"
    if bundle:
        executable = bundle / "Contents/MacOS/Canopy"
        for raw in re.findall(rb"[ -~]{4,}", executable.read_bytes()):
            text = raw.decode("ascii")
            if text != "fake:demo" and (match := BANNED.search(text)):
                yield f"{executable.name} {match.group()}"


def report(bundle=None):
    hits = list(findings(bundle))
    if hits:
        print(f"Shipped copy check ({len(hits)} findings):", *hits, sep="\n", file=sys.stderr)
    return int(bool(hits))


class ShippedCopyTests(unittest.TestCase):
    def test_report_until_setup_is_replaced(self):
        report()  # Change to self.assertEqual(report(), 0) when old Setup is removed.

    def test_staged_bundle(self):
        with TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "Canopy.app"
            cli = bundle / "Contents/Resources/brain/src/canopy_brain/cli.py"
            cli.parent.mkdir(parents=True)
            cli.write_text('model = "fake:demo"')
            executable = bundle / "Contents/MacOS/Canopy"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"\0Sample note\0")
            hits = list(findings(bundle))
            self.assertIn("cli.py:1 fake:demo", hits)
            self.assertIn("Canopy Sample note", hits)

    def test_defaults_and_visible_copy(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "App.swift"
            path.write_text('let model = saved ?? "fake:demo"\nif model == "fake:demo" {}\n'
                            '// "Demo"\nText("Sample note")\nText("DRY RUN")')
            self.assertEqual(list(literals(path)), [(1, "fake:demo"), (4, "Sample note"), (5, "DRY RUN")])
            path = Path(tmp) / "cli.py"
            path.write_text('def run(model="fake:demo"):\n    if model == "fake:demo":\n'
                            '        print("Simulation")\n    return "Demo"')
            self.assertEqual(sorted(value for _, value in literals(path) if BANNED.search(value)),
                             ["Demo", "Simulation", "fake:demo"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, nargs="?")
    sys.exit(report(parser.parse_args().bundle))
