@testable import CanopyBrainClient
import CoreGraphics
import Foundation
import Testing
@testable import Canopy

/// The controls a person reaches for must release the action that is really running.
@MainActor
@Suite("Session stop releases held input", .serialized)
struct StopReleaseSessionTests {
    @Test(arguments: ["stop", "emergency", "pause", "voice", "disconnect"])
    func controlReleasesTheRunningGestureBeforeItReturns(_ control: String) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let connection = BrainConnection(authority: gate)
        session.activeMode = .drive
        session.authority = gate
        session.connection = connection

        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 400, id: 101, scale: 1, isPrimary: true)
        func window(_ id: UInt32) -> ManipulationBoundary.Window {
            .init(identity: InputTargetIdentity(bundleID: "com.example.fixture", pid: 100, windowID: id,
                                                windowBounds: bounds, displayID: 101),
                  title: "Window", current: { true }, hit: { _ in .init() }, containsLabel: { _ in false }, focus: { false })
        }
        let source = window(51), destination = window(77)
        let transport = RecordingEventTransport()
        let boundary = ManipulationBoundary(
            source: source, image: nil, displays: { [display] },
            windowAt: { app, _ in app == "Source" ? source : destination }, windowOn: { _, _ in nil },
            driver: LiveCGEventDriver(transport: transport, stepSleepMs: 60_000, approachTarget: false),
            opener: SafeTargetOpener(), canPost: { true })
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data("""
            {"cmd_id":"a","kind":"cross_drag","args":{"x":40,"y":40,"dx":300,"dy":200,"app":"Source",
            "dest_app":"Destination","display":"display 1","dest_display":"display 1","expect":"New item"}}
            """.utf8))
        let running = Task {
            await ManipulationDispatch.run(action, boundary: boundary, authority: gate, current: { true },
                                           approval: { _, _, _ in { _ in true } }, forceReview: false, speed: .quick)
        }
        for _ in 0..<400 where transport.events.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(transport.events.count == 2)

        switch control {
        case "voice":
            session.taskStarted = true
            session.isRunning = true
            session.micEnabled = true
            session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
            session.isLiveStreaming = true
            let start = ContinuousClock.now
            session.lastAudio = start
            for i in 1...3 {
                session.observeVoiceLevel(0.18, samples: 960, seq: UInt32(i), now: start + .milliseconds(i * 40))
            }
            #expect(session.correctionPhase == .draining)
        case "stop":
            session.isRunning = true
            session.screenCaptureEnabled = true
            #expect(session.pipStopLabel == "Stop task")
            session.stopPipActivity(on: .assistantPanel)
            #expect(!session.isRunning && !session.screenCaptureEnabled)
        case "emergency": session.emergencyStop()
        case "pause": session.beginLiveCorrection(on: connection)
        default: session.detachSession()
        }
        #expect(transport.events.count == 3)
        guard case .mouseUp("left", _, _, _) = transport.events.last else {
            Issue.record("The button is still down"); running.cancel(); return
        }
        running.cancel()
        _ = await running.value
        #expect(transport.events.count == 3)
    }
}
