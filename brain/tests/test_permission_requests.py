"""Offline checks for explicit desktop permission requests. No macOS APIs run."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
REQUESTS = "Sources/CanopyBrainClient/PermissionRequest.swift"
SETUP = "Sources/Canopy/SetupPermissionsPage.swift"
ASKS = re.compile(r"\b(AXIsProcessTrustedWithOptions|CGRequest(?:ListenEvent|PostEvent|ScreenCapture)Access|"
                  r"IOHIDRequestAccess)\s*\(")
CALL = re.compile(r"\bPermissionManager\s*\.\s*ask\s*\(")


def outside_setup(path, source):
    code = re.sub(r"//[^\n]*", "", source)
    # Setup source assertions quote API names without invoking them.
    code = re.sub(r'\.contains\("[^"\n]*"\)', "", code)
    return ((path != REQUESTS and ASKS.search(code) is not None)
            or (path != SETUP and CALL.search(code) is not None))


class PermissionRequestScopeTests(unittest.TestCase):
    def test_only_setup_requests_desktop_access(self):
        files = [p for folder in ("Sources", "Tests", "scripts")
                 for p in (ROOT / folder).rglob("*.swift")]
        self.assertEqual(sorted(str(p.relative_to(ROOT)) for p in files
                                if outside_setup(str(p.relative_to(ROOT)), p.read_text())), [])
        self.assertEqual(len(CALL.findall((ROOT / SETUP).read_text())), 1)
        self.assertCountEqual(ASKS.findall((ROOT / REQUESTS).read_text()), [
            "AXIsProcessTrustedWithOptions", "CGRequestListenEventAccess", "CGRequestScreenCaptureAccess"
        ])

    def test_helper_cannot_prompt_directly_or_through_the_manager(self):
        for call in ("AXIsProcessTrustedWithOptions(options)", "CGRequestListenEventAccess()",
                     "CGRequestScreenCaptureAccess()", "CGRequestPostEventAccess()", "IOHIDRequestAccess(x)",
                     "await PermissionManager.ask(for: .screenRecording)"):
            with self.subTest(call=call):
                self.assertTrue(outside_setup("scripts/Helper.swift", call))
        self.assertFalse(outside_setup("Sources/CanopyPoster/PosterView.swift", "CGPreflightScreenCaptureAccess()"))
        self.assertFalse(outside_setup("Tests/Example.swift", 'page.contains("PermissionManager.ask(for:")'))
        self.assertTrue(outside_setup(SETUP, "CGRequestScreenCaptureAccess()"))
