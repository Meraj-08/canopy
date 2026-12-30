"""Offline checks for explicit desktop permission requests. No macOS APIs run."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
REQUESTS = "Sources/CanopyBrainClient/PermissionRequest.swift"
WATCHER = "Sources/Canopy/Settings/PermissionWatcher.swift"
HOSTS = {"Sources/Canopy/Settings/SettingsHost.swift", "Sources/Canopy/Onboarding/OnboardingHost.swift"}
ASKS = re.compile(r"\b(AXIsProcessTrustedWithOptions|CGRequest(?:ListenEvent|PostEvent|ScreenCapture)Access|"
                  r"IOHIDRequestAccess)\s*\(")
CALL = re.compile(r"\bPermissionManager\s*\.\s*ask\s*\(")


def outside_permission_flow(path, source):
    code = re.sub(r"//[^\n]*", "", source)
    # Swift source assertions quote API names without invoking them.
    code = re.sub(r'\.contains\("[^"\n]*"\)', "", code)
    return ((path != REQUESTS and ASKS.search(code) is not None)
            or (path != WATCHER and CALL.search(code) is not None))


class PermissionRequestScopeTests(unittest.TestCase):
    def test_only_permission_watcher_requests_desktop_access(self):
        files = [p for folder in ("Sources", "Tests", "scripts")
                 for p in (ROOT / folder).rglob("*.swift")]
        self.assertEqual(sorted(str(p.relative_to(ROOT)) for p in files
                                if outside_permission_flow(str(p.relative_to(ROOT)), p.read_text())), [])
        watcher = (ROOT / WATCHER).read_text()
        self.assertEqual(len(CALL.findall(watcher)), 1)
        self.assertEqual(len(re.findall(r"\brequest\s*\(", watcher)), 1)
        ask_body = re.search(
            r"^    func ask\(_ permission: CanopyPermission\) async \{\n(.*?)^    \}",
            watcher, flags=re.MULTILINE | re.DOTALL,
        )
        self.assertIsNotNone(ask_body)
        self.assertRegex(ask_body.group(1), r"(?m)^        await request\(permission\)$")
        self.assertCountEqual(ASKS.findall((ROOT / REQUESTS).read_text()), [
            "AXIsProcessTrustedWithOptions", "CGRequestListenEventAccess", "CGRequestScreenCaptureAccess"
        ])

    def test_only_allow_actions_ask_the_watcher(self):
        ask = re.compile(r"\bpermissions\s*\.\s*ask\s*\(")
        callers = []
        for path in (ROOT / "Sources").rglob("*.swift"):
            source = path.read_text()
            if ask.search(source):
                callers.append(str(path.relative_to(ROOT)))
                self.assertEqual(len(ask.findall(source)), 1)
                self.assertRegex(source, r"case \.allow\(let permission\):\s*Task \{\s*await permissions\.ask\(permission\)")
        self.assertCountEqual(callers, HOSTS)

    def test_smoke_tools_do_not_build_a_permission_app_or_control_the_desktop(self):
        controls = re.compile(r"\b(?:AXIsProcessTrusted|AXUIElementCreate\w+|AXObserverCreate\w*|"
                              r"CGWindowListCreateImage|CGEventTapCreate|CGEventPost|SCStream)\s*\("
                              r"|\b(?:CGEvent\.tapCreate|SCScreenshotManager|SCShareableContent|postToPid)\b")
        for path in (ROOT / "scripts").glob("*Smoke.swift"):
            self.assertNotRegex(path.read_text(), controls)
        for path in (ROOT / "scripts").glob("*.sh"):
            self.assertNotIn("dev.canopy.CanopyLiveSmoke", path.read_text())
        self.assertFalse((ROOT / "scripts/build-smoke.sh").exists())
        for path in (ROOT / "scripts/smoke-live.py", ROOT / "docs/live-execution.md"):
            self.assertNotIn("CanopyLiveSmoke.app", path.read_text())

    def test_helper_cannot_prompt_directly_or_through_the_manager(self):
        for call in ("AXIsProcessTrustedWithOptions(options)", "CGRequestListenEventAccess()",
                     "CGRequestScreenCaptureAccess()", "CGRequestPostEventAccess()", "IOHIDRequestAccess(x)",
                     "await PermissionManager.ask(for: .screenRecording)"):
            with self.subTest(call=call):
                self.assertTrue(outside_permission_flow("scripts/Helper.swift", call))
        self.assertFalse(outside_permission_flow("Sources/CanopyPoster/PosterView.swift", "CGPreflightScreenCaptureAccess()"))
        self.assertFalse(outside_permission_flow("Tests/Example.swift", 'page.contains("PermissionManager.ask(for:")'))
        self.assertTrue(outside_permission_flow(WATCHER, "CGRequestScreenCaptureAccess()"))
