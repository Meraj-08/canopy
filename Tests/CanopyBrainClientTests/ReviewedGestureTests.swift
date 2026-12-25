import AppKit
import Testing
@testable import CanopyBrainClient

@Suite("Reviewed window gestures without input")
struct ReviewedGestureTests {
    func frame(app: String = "com.apple.calculator", seq: UInt32 = 8, generation: UInt64 = 2,
               timestamp: Double = 10, jpeg: Data = Data()) -> CapturedObservationFrame {
        let display = DisplayGeometry(id: 4, widthPt: 1200, heightPt: 800, scale: 2, originX: -1200)
        let scope = WindowCaptureScope(pid: 55, bundle: app, windowID: 21,
                                       bounds: CGRect(x: -1000, y: 60, width: 400, height: 500), display: display)
        return CapturedObservationFrame(seq: seq, jpeg: jpeg, captureGeneration: generation, scope: scope,
                                        timestamp: timestamp, imageSizePx: CGSize(width: 600, height: 750))
    }

    func preview(_ target: String, _ effect: String, app: String = "com.apple.calculator",
                 x: Int = 150, end: Int? = nil, jpeg: Data = Data()) throws -> GesturePreview? {
        var args: [String: Any] = ["target": target, "expect": effect, "x": x, "y": 450]
        if let end { args["dx"] = end; args["dy"] = 450 }
        let wire: [String: Any] = ["cmd_id": "trial", "kind": end == nil ? "reviewed_click" : "reviewed_drag", "args": args]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        return GesturePreview(action, frame: frame(app: app, jpeg: jpeg))
    }

    @Test func boundAppearanceRejectsDifferentPixelsOrLayout() {
        let appearance = GestureAppearance(frame(jpeg: Data([1, 2])), revision: 4)
        #expect(appearance.matches(frame(seq: 9, jpeg: Data([1, 2])), revision: 4))
        #expect(!appearance.matches(frame(seq: 9, jpeg: Data([1, 3])), revision: 4))
        #expect(!appearance.matches(frame(jpeg: Data([1, 2])), revision: 5))
        #expect(!GestureAppearance(frame(), revision: 4).matches(frame(), revision: 4))
    }

    @MainActor @Test func idleWindowRefreshesOnlyAnExpiredPreview() async throws {
        let scope = frame().scope
        let cache = WindowFrameCache(scope: scope, generation: 2, layoutRevision: 4)
        func sample(_ seq: UInt32, _ time: Double, byte: UInt8 = 1, generation: UInt64 = 2) -> CapturedObservationFrame {
            CapturedObservationFrame(seq: seq, jpeg: Data([byte]), captureGeneration: generation,
                                     scope: scope, sample: Array(repeating: 10, count: 256), timestamp: time)
        }
        let original = sample(8, 10)
        let still = sample(9, 12)
        let bound = VisualFrameBinding(original, layoutRevision: 4)
        let appearance = GestureAppearance(original, revision: 4)
        try #require(cache.publishStill(original))
        let expired = cache.latest(now: 12, since: bound.timestamp)
        try #require(expired == nil)
        var requests: [Double] = []
        let refreshed = await appearance.reviewFrame(bound: bound, cached: expired) { cutoff in
            requests.append(cutoff)
            cache.publishStill(still)
            return cache.latest(now: 12, since: cutoff)
        }
        #expect(requests == [10])
        #expect(refreshed == still)
        for changed in [sample(10, 12, byte: 2), sample(10, 12, generation: 3), sample(10, 9)] {
            let result = await appearance.reviewFrame(bound: bound, cached: nil) { _ in changed }
            #expect(result == nil)
        }
        let rejected = await appearance.reviewFrame(bound: bound, cached: sample(10, 12, byte: 2)) { cutoff in
            requests.append(cutoff)
            return still
        }
        #expect(rejected == nil)
        #expect(requests == [10])
    }

    @Test func movingToolbarRetiresApprovalDuringHitTestBeforeJPEGPublication() throws {
        let scope = frame(app: "com.apple.finder").scope
        var pixels = [UInt8](repeating: 10, count: 256)
        pixels[18] = 240
        let approved = CapturedObservationFrame(seq: 8, jpeg: Data([1]), captureGeneration: 2,
                                                scope: scope, sample: pixels, timestamp: 10)
        let bound = VisualFrameBinding(approved, layoutRevision: 4)
        // The button moves one sample cell while AX walks its ancestors.
        pixels.swapAt(18, 19)
        for threshold in [0.0, 0.01] {
            let cache = WindowFrameCache(scope: scope, generation: 2, layoutRevision: 4,
                                         dedupThreshold: threshold)
            try #require(cache.publishStill(approved))
            try #require(cache.matches(bound, now: 10))
            let encoding = cache.admit(timestamp: 10.2, sample: pixels, now: 10.2)
            #expect(encoding == (threshold == 0))
            // Deduplication can keep the old JPEG, but cannot preserve approval.
            let cached = cache.latest(now: 10.2)
            #expect(cached == (encoding ? nil : approved))
            #expect(!cache.matches(bound, now: 10.2))
        }
    }

    @Test func windowAndGeneration() throws {
        let click = try #require(try preview("7", "17"))
        #expect(click.points == [CGPoint(x: -900, y: 360)])
        #expect(click.accepts(frame(seq: 9, timestamp: 14), since: 13))
        #expect(!click.accepts(frame(seq: 9, timestamp: 12), since: 13))
        #expect(!click.accepts(frame(seq: 8, timestamp: 14), since: 13))
        #expect(!click.accepts(frame(seq: 9, generation: 3, timestamp: 14), since: 13))
        #expect(!click.accepts(frame(app: "other", seq: 9, timestamp: 14), since: 13))
        #expect(try preview("7", "17", x: -1) == nil)
        #expect(try preview("7", "17", end: 600) == nil)
        #expect(try preview("7", "17", app: "other")?.operation == nil)
    }

    @MainActor @Test func imageAppearance() async throws {
        func image(_ color: CGFloat) throws -> Data {
            let context = try #require(CGContext(data: nil, width: 600, height: 750, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray: color, alpha: 1)
            context.fill(CGRect(x: 140, y: 295, width: 20, height: 10))
            let image = try #require(context.makeImage())
            return try #require(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:]))
        }
        let original = try image(0.7)
        let click = try #require(try preview("7", "17", jpeg: original))
        #expect(click.unchanged(frame(seq: 9, jpeg: original)))
        #expect(!click.unchanged(frame(seq: 9, jpeg: try image(0.1))))
        #expect(!click.unchanged(frame(seq: 9)))

        for interruption in ["none", "decline", "stop", "takeover", "changed"] {
            let gate = LiveExecutionAuthority(mode: .drive)
            let admitted = gate.admit(startMonitor: { { true } })
            #expect(admitted)
            var refreshes: UInt32 = 0
            let changed = try image(0.2)
            let result = await click.approvedFrame(current: { gate.isActive }, refresh: {
                refreshes += 1
                if refreshes == 2 && interruption == "takeover" { gate.revoke() }
                return frame(seq: 8 + refreshes, timestamp: 10 + Double(refreshes),
                             jpeg: refreshes == 2 && interruption == "changed" ? changed : original)
            }, review: { _ in
                if interruption == "stop" { gate.received(.voiceStopped(message: "stop")) }
                return interruption != "decline"
            })
            #expect((result != nil) == (interruption == "none"))
        }

        // Action pace pause runs after approval and before the post-approval refresh/recheck.
        for outcome in ["proceed", "pausedFalse", "revokedDuringPause"] {
            let gate = LiveExecutionAuthority(mode: .drive)
            let admitted = gate.admit(startMonitor: { { true } })
            #expect(admitted)
            var order: [String] = []
            var refreshes: UInt32 = 0
            let result = await click.approvedFrame(current: { gate.isActive }, refresh: {
                refreshes += 1
                order.append("refresh\(refreshes)")
                return frame(seq: 8 + refreshes, timestamp: 10 + Double(refreshes), jpeg: original)
            }, review: { _ in
                order.append("review")
                return true
            }, pause: {
                order.append("pause")
                if outcome == "pausedFalse" { return false }
                if outcome == "revokedDuringPause" { gate.revoke() }
                return true
            })
            if outcome == "proceed" {
                #expect(result != nil)
                #expect(order == ["refresh1", "review", "pause", "refresh2"])
            } else {
                #expect(result == nil)
                #expect(order == ["refresh1", "review", "pause"])
            }
        }
    }

    @Test func onlyKnownPassiveOverlayIsTransparent() throws {
        let click = try #require(try preview("7", "17"))
        let point = CGPoint(x: -900, y: 360)
        func row(_ id: UInt32, _ pid: pid_t) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: click.frame.scope.bounds.dictionaryRepresentation]
        }
        let owner = ProcessInfo.processInfo.processIdentifier
        let overlay = row(72, owner)
        let target = row(21, 55)
        #expect(click.unobscured(at: point, rows: [overlay, target], passiveOverlayID: 72))
        #expect(!click.unobscured(at: point, rows: [overlay, target], passiveOverlayID: nil))
        #expect(!click.unobscured(at: point, rows: [overlay, row(73, owner), target], passiveOverlayID: 72))
        #expect(!click.unobscured(at: point, rows: [row(72, owner + 1), target], passiveOverlayID: 72))
    }

    @Test func viewToggleRequiresMatchingButtonOutsideContent() throws {
        let click = try #require(try preview("Show Sidebar", "Hide Sidebar", app: "com.apple.finder"))
        let label = GesturePreview.ToggleNode(role: "AXStaticText", label: "Show Sidebar", enabled: true)
        let button = GesturePreview.ToggleNode(role: "AXButton", label: "Show Sidebar",
                                               enabled: true, containsPoint: true)
        let toolbar = GesturePreview.ToggleNode(role: "AXToolbar")
        #expect(click.matchesTogglePath([label, button, toolbar]))
        #expect(click.matchesTogglePath([button]))
        #expect(!click.matchesTogglePath([label]))
        #expect(!click.matchesTogglePath([label, .init(role: "AXRow")]))
        #expect(!click.matchesTogglePath([label, button, .init(role: "AXCell")]))
        #expect(!click.matchesTogglePath([label, .init(role: "AXTextArea")]))
        var wrong = button
        wrong.label = "Show Toolbar"
        #expect(!click.matchesTogglePath([wrong, toolbar]))
        var disabled = button
        disabled.enabled = false
        #expect(!click.matchesTogglePath([disabled, toolbar]))
        var missed = button
        missed.containsPoint = false
        #expect(!click.matchesTogglePath([missed, toolbar]))
    }

    @Test func uniqueDigitAndExactDisplayTransition() throws {
        let click = try #require(try preview("7", "17"))
        let key = VisualWord(text: "7", rect: CGRect(x: 140, y: 440, width: 30, height: 30))
        func display(_ value: String) -> VisualWord {
            VisualWord(text: value, rect: CGRect(x: 480, y: 100, width: 90, height: 40))
        }
        #expect(click.button(in: [key, display("1")]) == key.rect)
        #expect(click.button(in: [key, key, display("1")]) == nil)
        #expect(click.button(in: [key, display("17")]) == nil)
        #expect(click.button(in: [key, display("1")], after: true) == nil)
        #expect(click.button(in: [key, display("17")], after: true) == key.rect)
        #expect(click.button(in: [key, display("27")], after: true) == nil)
    }

    @Test func textAndSliderEndpoints() throws {
        let select = try #require(try preview("selection", "a🙂", app: "com.apple.TextEdit", end: 220))
        #expect(select.operation == .selection)
        let a = NSRange(location: 0, length: 1)
        let emoji = NSRange(location: 1, length: 2)
        #expect(select.selection("a🙂b", from: emoji, through: a) == NSRange(location: 0, length: 3))
        #expect(select.selection("b🙂b", from: a, through: emoji) == nil)
        #expect(select.selection("a🙂b", from: a, through: NSRange(location: 1, length: 1)) == nil)
        let slider = try #require(try preview("Zoom", "75", x: 150, end: 450))
        let rect = CGRect(x: -1000, y: 350, width: 400, height: 20)
        #expect(slider.sliderMatches(.init(minimum: 0, maximum: 100, value: 25), rect: rect))
        #expect(!slider.sliderMatches(.init(minimum: 0, maximum: 100, value: 30), rect: rect))
        #expect(!slider.sliderMatches(.init(minimum: 0, maximum: 100, value: 25), rect: rect.offsetBy(dx: 50, dy: 0)))
    }
}
