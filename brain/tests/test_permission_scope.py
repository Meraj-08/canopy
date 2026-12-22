"""Only Canopy.app may ever appear in macOS's Accessibility, Input Monitoring and Screen Recording lists."""
from __future__ import annotations

import runpy
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
problems = runpy.run_path(str(ROOT / "scripts" / "check-permission-scope.py"))["problems"]

PACKAGE = """
.target(name: "Desktop"),
.target(name: "Spare"),
.target(name: "Helperish"),
.testTarget(name: "DesktopTests", dependencies: ["Desktop"]),
.executableTarget(name: "FieldNotes", dependencies: ["Helperish"]),
.executableTarget(
    name: "Canopy",
    dependencies: ["Desktop"]
),
"""


class PermissionScopeTests(unittest.TestCase):
    def check(self, files: dict[str, str]) -> list[str]:
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name, text in {"Package.swift": PACKAGE, **files}.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(text, encoding="utf-8")
            return problems(root)

    def test_this_repository_is_clean(self) -> None:
        self.assertEqual(problems(ROOT), [])

    def test_the_removed_helper_would_be_caught(self) -> None:
        found = self.check({
            "scripts/build-helper.sh": 'swiftc a.swift\n<key>CFBundleIdentifier</key><string>dev.canopy.CanopyLiveSmoke</string>\n',
            "scripts/LiveSmoke.swift": "guard AXIsProcessTrusted() else { return }\n",
            "docs/live.md": "# Approve dist/CanopyLiveSmoke.app in macOS Accessibility after building.\n",
        })
        self.assertEqual(len(found), 3, found)

    def test_each_way_in_is_caught(self) -> None:
        cases = {
            "new program": {"Package.swift": PACKAGE + '.executableTarget(name: "Driver"),\n'},
            "library in another program": {"Sources/Helperish/a.swift": "let a = AXUIElementCreateApplication(1)\n"},
            "event tap": {"Sources/FieldNotes/a.swift": "let a = CGEvent.tapCreate(tap: x)\n"},
            "input": {"Sources/FieldNotes/a.swift": "event.post(tap: .cghidEventTap)\n"},
            "screen": {"Sources/FieldNotes/a.swift": "let a = SCStream(filter: f)\n"},
            "asking elsewhere in Canopy": {"Sources/Canopy/a.swift": "_ = CGRequestListenEventAccess()\n"},
            "asking in a test": {"Tests/DesktopTests/a.swift": "_ = CGRequestScreenCaptureAccess()\n"},
            "script control": {"scripts/a.py": 'run(["osascript", "-e", "tell app \\"System Events\\""])\n'},
            "script tcc": {"scripts/a.sh": "tccutil reset Accessibility\n"},
            "doc for a helper": {"docs/a.md": "Allow the test runner under Input Monitoring.\n"},
            "doc for Terminal": {"docs/a.md": "Grant Terminal access.\nUse the Accessibility page.\n"},
            "doc for the new page": {"docs/a.md": "| 1 | Turn on Foo.app in System & App Protection Override |\n"},
        }
        for name, files in cases.items():
            with self.subTest(name):
                self.assertEqual(len(self.check(files)), 1, self.check(files))

    def test_ordinary_code_and_docs_pass(self) -> None:
        self.assertEqual(self.check({
            "Sources/Desktop/a.swift": "guard AXIsProcessTrusted() else { return }\n",
            "Sources/Spare/a.swift": "guard AXIsProcessTrusted() else { return }\n",
            "Sources/FieldNotes/a.swift": "// AXIsProcessTrusted() is not used here\nlet a = 1\n",
            "Sources/CanopyBrainClient/PermissionRequest.swift": "_ = CGRequestListenEventAccess()\n",
            "Tests/DesktopTests/a.swift": 'expect(!page.contains("CGRequest"))\n',
            "docs/a.md": "Switch on Canopy.app under Accessibility.\n\nThe helper opens a file.\n",
            "docs/freefall-mac.md": "Enable Freefall.app in Accessibility.\n",
        }), [])


if __name__ == "__main__":
    unittest.main()
