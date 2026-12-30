#if DEBUG
import ApplicationServices
import Combine
import CoreVideo
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct PipCaptureDisclosureTests {
    @Test(arguments: [false, true])
    func captureTransitionsRefreshWithoutFollowingPlanConsumption(stopWhileSharing: Bool) async throws {
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "example.fixture",
                                                window: AXUIElementCreateApplication(pid)))
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            display: DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2))
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { target },
                                            conversations: ConversationStore(inMemory: true))
        var current = true
        let facts = WindowFacts(permitted: { true }, focused: { _, _ in current ? scope : nil },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0]] }, find: { _ in nil })
        let stream = WindowFrameStream(target: target, authorized: { true }, lostConsent: {}, windows: facts)
        defer { stream.close() }
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        var changes: [Bool] = []
        let token = session.$pipCaptureConfirmed.sink { changes.append($0) }
        defer { token.cancel() }

        func submitFrame(_ output: WindowStreamOutput, level: Int32) throws -> Double {
            var pixels: CVPixelBuffer?
            let result = CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &pixels)
            try #require(result == kCVReturnSuccess)
            let buffer = try #require(pixels)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), level, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let now = Date().timeIntervalSince1970
            output.receive(status: .complete, pixels: buffer, age: 0, now: now)
            return now
        }

        func publish(_ output: WindowStreamOutput, level: Int32) async throws -> CapturedObservationFrame {
            let now = try submitFrame(output, level: level)
            let frame = await output.cache.awaitFreshFrame(since: now, now: now, timeout: .seconds(2))
            return try #require(frame)
        }

        let first = stream.makeOutput(for: pinned)
        stream.deliver(from: first, scope: pinned)
        func disclosure() -> String {
            session.hudPresentation().accessibilityValue
        }
        #expect(disclosure() == "Window capture requested")
        #expect(session.pipStopLabel == "Stop sharing")
        #expect(session.hudPresentation().screen == .requested)
        let frame = try await publish(first, level: 64)
        #expect(disclosure() == "Window capture active")
        #expect(session.pipStopLabel == "Stop sharing")
        #expect(session.hudPresentation().screen == .live)
        session.isRunning = true
        session.frameProbe = WindowPlanProbe(frame)
        session.frameProbe = nil
        #expect(disclosure().hasSuffix("Window capture active"))
        #expect(session.hudPresentation().screen == .live)
        session.isRunning = false
        session.taskView.state = .ended(.sentNotChecked)
        #expect(disclosure() == "Window capture active")
        _ = try await publish(first, level: 192)
        #expect(session.pipHasWindowFrame)
        #expect(changes == [false, true])
        if stopWhileSharing {
            let generation = session.screenGeneration
            #expect(session.pipStopLabel == "Stop sharing")
            session.stopPipActivity(on: .workspace)
            session.stopPipActivity(on: .workspace)
            #expect(session.screenGeneration == generation + 1)
            #expect(session.windowStream == nil && !session.screenCaptureEnabled)
            #expect(first.cache.stopped)
            let now = try submitFrame(first, level: 80)
            let late = await first.cache.awaitFreshFrame(since: now, now: now, timeout: .milliseconds(10))
            #expect(late == nil && !session.pipHasWindowFrame)
            #expect(session.hudPresentation().screen == .off)
            return
        }

        stream.pause()
        #expect(session.hudActivity() == .requestingScreen)
        #expect(session.hudPresentation().screen == .requested)
        #expect(disclosure() == "Window capture requested")
        let next = stream.makeOutput(for: pinned)
        stream.deliver(from: next, scope: pinned)
        _ = try await publish(next, level: 96)
        #expect(changes == [false, true, false, true])
        session.windowStream = nil
        #expect(!session.pipHasWindowFrame)
        stream.pause()
        #expect(changes.count == 5)
        session.windowStream = stream
        let replacement = stream.makeOutput(for: pinned)
        stream.deliver(from: replacement, scope: pinned)
        _ = try await publish(replacement, level: 128)
        current = false
        #expect(session.pipCaptureConfirmed)
        #expect(session.hudPresentation().screen == .requested)
        _ = await stream.recoverLayoutIfSameWindow()
        #expect(!session.pipHasWindowFrame)
        #expect(changes == [false, true, false, true, false, true, false])
        session.endSharing()
        #expect(!session.screenCaptureEnabled)
        #expect(session.hudPresentation().screen == .off)
        #expect(session.hudActivity() != .sharing)
        #expect(changes.count == 7)
    }
}
#endif
