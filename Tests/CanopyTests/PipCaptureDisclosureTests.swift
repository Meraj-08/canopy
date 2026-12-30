#if DEBUG
import AppKit
import ApplicationServices
import Combine
import CoreVideo
import Foundation
import SwiftUI
import Testing
@testable import Canopy
@testable import CanopyBrainClient
@testable import CanopyOverlay

@MainActor
struct PipCaptureDisclosureTests {
    private func makeCapture(current: @escaping @MainActor () -> Bool) throws
        -> (LiveSessionController, WindowFrameStream, WindowCaptureScope) {
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "example.fixture",
                                                window: AXUIElementCreateApplication(pid)))
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            display: DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2))
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { target },
                                            conversations: ConversationStore(inMemory: true))
        let facts = WindowFacts(permitted: { true }, focused: { _, _ in current() ? scope : nil },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0]] }, find: { _ in nil })
        let stream = WindowFrameStream(target: target, authorized: { true }, lostConsent: {}, windows: facts)
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        return (session, stream, pinned)
    }

    private func submitFrame(_ output: WindowStreamOutput, level: Int32) throws -> Double {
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

    private func publish(_ output: WindowStreamOutput, level: Int32) async throws -> CapturedObservationFrame {
        let now = try submitFrame(output, level: level)
        let frame = await output.cache.awaitFreshFrame(since: now, now: now, timeout: .seconds(2))
        return try #require(frame)
    }

    @Test func idleSharingRevocationKeepsInstantActReplyAndWarning() async throws {
        _ = NSApplication.shared
        let (session, stream, pinned) = try makeCapture { true }
        defer { stream.close() }
        session.activeMode = .drive
        session.overlayController.showsCompanion = false
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)
        _ = try await publish(output, level: 64)
        try #require(session.hudSharingConfirmed && !session.micEnabled)

        try #require(session.beginTurn(goal: "Maximize the fixture", target: nil, mode: .drive))
        let entry = try #require(session.activeEntryID)
        session.isRunning = true
        session.taskStarted = true
        session.currentTurn?.record(id: "fixture", kind: "move_window", verified: true, certainty: .observedEffect)
        try #require(session.currentTurn?.hasVerifiedAction == true)
        // Use synthetic receipt text to make any unsanitized display copy observable.
        let raw = "Maximized the fixture. Example key: AKIAIOSFODNN7EXAMPLE"
        let safe = "Maximized the fixture. Example key: [REDACTED:AWS_KEY]"
        let wire = #"{"type":"task.updated","data":{"route":"instant","task":{"status":"completed","summary":"\#(raw)"}}}"#
        let event = try #require(BrainServerEvent.parse(jsonString: wire))
        try #require(event == .instantReply(raw))
        await session.handleServerEvent(event)
        try #require(!session.isRunning && !session.taskStarted && !session.nativeActionPending)
        try #require(session.instantReplyEntryID == entry && session.taskState == .ended(.checked(raw)))
        try #require(session.hudPresentation().screen == .live && !session.micEnabled)
        let before = try #require(session.compactConversationBubble(dismissed: nil))
        #expect(before.id == entry && before.fullText == safe)

        let generation = session.screenGeneration
        session.setScreenCaptureEnabled(false)
        let warning = "Screen sharing revoked"
        #expect(session.screenGeneration == generation + 1 && output.cache.stopped)
        #expect(!session.screenCaptureEnabled && session.windowStream == nil && !session.pipCaptureConfirmed)
        #expect(session.hudPresentation().screen == .off && session.hudPresentation().microphone == .off)
        #expect(session.statusLine == warning && session.compactConversationBubble(dismissed: nil) == before)
        let caption = session.overlayController.currentCaption
        #expect(caption.caption == safe && caption.accessibilityLabel == "\(caption.headline): \(safe)")
        try checkRevokedHUD(session, warning: warning, safe: safe)
    }

    private func checkRevokedHUD(_ session: LiveSessionController, warning: String, safe: String) throws {
        let editor = HUDEditor()
        for _ in 0..<4 { editor.textZoom.apply(.larger) }
        let panel = AssistantPanel.makeHUDPanel()
        let host = AssistantHostingView(rootView: AnyView(EmptyView()))
        host.editor = editor
        panel.editor = editor
        panel.contentView = host
        defer { panel.contentView = nil }
        let probe = GuideReplyProbe()
        let size = CGSize(width: 328, height: 146)
        let measurement = WarningMeasurement()
        @MainActor func mount() throws {
            var hud = CanopyHUD(liveSession: session, expanded: probe.binding, openWorkspace: {},
                                openSettings: {}, editor: editor, hideAssistant: {}, maximumCompactBubbleSize: size)
            hud.activeAppBundle = { "example.fixture" }
            host.rootView = AnyView(hud.defaultAppStorage(session.defaults)
                .onPreferenceChange(CompactHUDFrames.self) { frames in
                    MainActor.assumeIsolated { measurement.frames = frames }
                }
                .onPreferenceChange(RenderedPanelLines.self) { lines in
                    MainActor.assumeIsolated { probe.lines = lines }
                })
            host.layoutSubtreeIfNeeded()
            panel.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            #expect(!panel.isVisible && !panel.isKeyWindow)
        }
        try mount()
        let message = try #require(measurement.frames.first { $0.part == .message })
        // The inline button uses this full Text as its implicit accessibility label.
        #expect(message.text == warning && !message.rect.isEmpty && host.bounds.contains(message.rect))
        let point = CGPoint(x: message.rect.midX, y: message.rect.midY)
        #expect(host.hitTest(host.convert(point, to: host.superview)) != nil)
        let reply = try #require(editor.hitRegions.first { $0.width == size.width && $0.minY >= message.rect.maxY })
        #expect(host.bounds.contains(reply) && reply.height >= ConversationBubblePlacement.minimumBubbleHeight)
        probe.expanded = true
        try mount()
        #expect(probe.lines == [safe + " Done on this Mac, no model used.", warning])
    }

    @MainActor private final class WarningMeasurement {
        var frames: [CompactHUDFrames.Item] = []
    }

    @Test(arguments: [false, true])
    func captureTransitionsRefreshWithoutFollowingPlanConsumption(stopWhileSharing: Bool) async throws {
        var current = true
        let (session, stream, pinned) = try makeCapture { current }
        defer { stream.close() }
        var changes: [Bool] = []
        let token = session.$pipCaptureConfirmed.sink { changes.append($0) }
        defer { token.cancel() }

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
