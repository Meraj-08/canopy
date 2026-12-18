#!/usr/bin/env python3
"""Offline cross-candidate check. Only the disposable package sees interruption code."""
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BASE = "5c3e379f8a747ae0439aaebeac379c0a53eb50c2"
RECOVERY = "9b4fc6edc0ee784e267d3241b5615d87aa76c721"

# Use the real admission state and the same headless panel as the isolated suite.
TEST = """
import CanopyBrainClient
extension GuidanceLifetimeTests {
    @Test func candidateFenceDoesNotAdmitPassivePollAsRecovery() throws {
        let f = Fixture()
        let old = try f.bindAndDraw()
        var fence = ActionInterruption()
        let pending = fence.begin(session: "old", command: "1")
        let ticket = try #require(pending)
        fence.stop()
        f.controller.hide()
        f.tick?()
        #expect(fence.draining && !f.panel.visible)
        fence.returned(ticket)
        f.controller.show(on: nil)
        f.identity = UUID()
        f.tick?()
        #expect(fence.needsObservation)
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
        let blocked = fence.begin(session: "next", command: "2")
        #expect(blocked == nil)
        fence.observedRecoveryTarget()
        #expect(!fence.needsObservation)
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
    }
}
"""


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def check(package):
    shutil.copy(ROOT / "Package.swift", package)
    for name in ("Sources", "Tests"):
        shutil.copytree(ROOT / name, package / name)
    # A conflict must fail this check. Never write to either checkout or index.
    changes = git("diff", "--name-only", BASE, RECOVERY, "--", "Sources", "Tests")
    for path in changes.decode().splitlines():
        destination = package / path
        candidate = git("show", f"{RECOVERY}:{path}")
        if destination.exists():
            base, other = package / "base", package / "other"
            base.write_bytes(git("show", f"{BASE}:{path}"))
            other.write_bytes(candidate)
            candidate = git("merge-file", "-p", destination, base, other)
        destination.write_bytes(candidate)

    controller = (package / "Sources/Canopy/LiveSessionController.swift").read_text()
    start = controller.index("if interruption.needsObservation {")
    recovery = controller[start:controller.index("try await observeTarget", start)]
    assert "overlayController.show()" in controller[:start]
    assert "observeForRecovery" in recovery and "interruption.observedRecoveryTarget()" in recovery
    assert "sendTextRequest" not in recovery and "beginGuidance" not in recovery
    assert "interruption.returned(ticket)" in controller and "interruption.receivedTaskOutcome()" in controller

    manifest = package / "Package.swift"
    manifest.write_text(manifest.read_text().replace(
        'name: "CanopyOverlayTests", dependencies: ["CanopyOverlay"]',
        'name: "CanopyOverlayTests", dependencies: ["CanopyOverlay", "CanopyBrainClient"]'))
    with (package / "Tests/CanopyOverlayTests/GuidanceLifetimeTests.swift").open("a") as tests:
        tests.write(TEST)
    subprocess.run(["swift", "test", "--disable-automatic-resolution", "-j", "4", "--filter",
                    "CanopyOverlayTests|ActionInterruptionTests|InterruptionGuardTests|"
                    "MilestoneATests.serverEventParsesDraw"], cwd=package, check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="canopy-overlay-") as directory:
        check(Path(directory))
