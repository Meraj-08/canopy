import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

/// The checks a safety gate must not lose without a failing test.
@Suite("Native gate", .serialized)
@MainActor
struct NativeGateTests {
    // MARK: - The route check inside `execute`

    private static let refusal = "Unsupported action or protected target."

    func signed(_ kind: String, args: [String: Any], bundle: String, bound: Bool = false,
                id: String = "c", element: Int? = nil, generation: UInt64 = 1,
                window: UInt32 = 51, display: UInt32 = 101) throws -> DesktopAction {
        func hmac(_ data: Data) -> String {
            HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: Data("token".utf8)))
                .map { String(format: "%02x", $0) }.joined()
        }
        let now = Date().timeIntervalSince1970.rounded(.down), expires = now + 8
        var payload = ["permit-" + id, "ss", id, bundle, "1", String(format: "%.3f", expires)].joined(separator: "|")
        if bound { payload += "|\(generation)|\(window)|\(display)|2.00" }
        let signature = hmac(Data(payload.utf8))
        func decode(_ proof: String) throws -> DesktopAction {
            var permit: [String: Any] = [
                "session_id": "ss", "permit_id": "permit-" + id, "cmd_id": id, "target_app": bundle,
                "issued_at": now, "expires_at": expires, "frame_seq": 1, "signature": signature,
            ]
            if bound {
                permit["capture_generation"] = generation
                permit["window_id"] = window
                permit["display_id"] = display
                permit["display_scale"] = 2.0
            }
            return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: [
                "kind": kind, "cmd_id": id, "args": args, "action_proof": proof,
                "permit": permit, "element": element as Any,
            ]))
        }
        return try decode(hmac(decode("").signedContent(signature: signature)))
    }

    /// The isolated broker uses a synthetic target and never connects to AX.
    private func execute(_ kind: String, args: [String: Any], general: Bool) async throws -> DesktopResult {
        let folder = FileManager.default.temporaryDirectory.appending(path: "canopy-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        guard case .accepted(let grant) = try broker.admit(caller: "test", request: "r", body: "b") else {
            throw ExecutionBroker.Failure.unavailable
        }
        let authority = LiveExecutionAuthority(mode: .background)
        let admitted = authority.admit(startMonitor: { nil })
        try #require(admitted)
        let executor = DesktopActionExecutor(ownerToken: "token", authority: authority)
        executor.isolatedBroker = broker
        executor.generalActions = general
        let action = try signed(kind, args: args, bundle: "com.example.fixture")
        return await executor.execute(action, sessionID: "ss", mode: .background, grant: grant)
    }

    @Test func olderClientCannotTypeThroughExecute() async throws {
        let result = try await execute("type", args: ["text": "Hello"], general: false)
        #expect(!result.ok)
        #expect(result.message == Self.refusal)
        #expect(result.dispatchCertainty == .notSent)
    }

    @Test(arguments: [true, false]) func unknownCommandsStopAtTheRoute(general: Bool) async throws {
        #expect(try await execute("paste_everything", args: [:], general: general).message == Self.refusal)
    }

    /// Shows that the test above reaches the route check and not an earlier one.
    @Test func generalSessionGetsPastTheRouteToTheMissingWindow() async throws {
        let result = try await execute("type", args: ["text": "Hello"], general: true)
        #expect(!result.ok)
        #expect(result.message == "Window or Accessibility unavailable")
    }

    @Test(arguments: [
        "move_read_ack_static", "move_read_ack_rebound", "move_read_ack_motion", "move_read_ack_during",
        "move_read_ack_session", "move_read_ack_newer", "move_read_ack_expired",
        "move_read_ack_focus_drift", "move_read_ack_focus_return", "move_read_ack_focus_stopped",
        "move_read_ack_focus_closed", "move_read_ack_focus_static",
        "move_read_ack", "move_read_ack_click", "move_read_ack_old", "move_read_ack_generated",
        "move_read_ack_duplicate", "move_read_ack_early", "move_read_ack_wrong", "move_read_ack_revoked",
        "move_read_relocated", "move_read_closed", "move_read_late_stop", "move_read_late_consent",
        "move_read_wrong_session", "move_read_duplicate", "move_read_rebound", "move_read_newer",
        "move_read_cancel", "move_read_takeover", "move_read_same", "move_read_changed", "move_read_ambiguous", "move_read_stop",
        "move_read_revoked", "move_read_stale", "move_read_again", "move_read_pixels", "move_read_superseded",
        "move_scope_step", "move_scope_arrival",
        "move_hidden_step", "move_hidden_arrival", "move_hidden_disjoint",
        "move_pixels_step", "move_pixels_arrival",
        "move_consent_step", "move_consent_arrival",
        "move_lookup_fresh", "move_lookup_step", "move_lookup_arrival",
        "move_static", "move_noise", "move_unrelated", "move_preflight", "move_motion", "move_arrival",
        "move_consent", "move_expired", "move_pause", "move_during_scan", "move_takeover", "move_refresh", "move_refresh_hidden",
        "move_budget", "move_stale", "move_scan", "move_wait_stop", "move_no_identity",
        "move_drift", "move_stop", "move_replaced", "move_recover", "move_stalled",
        "move", "click", "double", "triple", "right", "middle", "drag", "scroll", "display_click",
        "display_ax", "display_local", "display_normalized", "display_backing_pixel",
        "draw", "resize", "marquee", "zoom", "pan_space", "pan_middle", "pan_scroll",
        "cross_window", "cross_app", "unverified_drop", "display_focus", "open_url", "open_folder",
        "stop", "stop_before_button", "display_drift", "ax_first", "image_drift", "wrong_display", "decline", "unsafe_url",
        "handwriting", "handwriting_stop", "handwriting_cancel", "handwriting_covered", "handwriting_declined",
        "handwriting_off_canvas", "handwriting_too_long", "bench_triangle", "bench_wave",
        "draw_late", "draw_off_path", "draw_partial", "draw_shortened", "draw_covered_at_end", "draw_stopped_at_end",
        "draw_capture_refused", "draw_moved", "draw_resized", "draw_lost", "draw_scrolled", "draw_verify_stop"
    ])
    func signedManipulationUsesProductionDispatch(_ primitive: String) async throws {
        try await dispatchFixture(primitive)
    }

    func dispatchFixture(_ primitive: String, loopback: MotionLoopback? = nil) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let grant: ExecutionBroker.Grant
        if loopback != nil {
            grant = try broker.local("Move the pointer")
        } else if case .accepted(let accepted) = try broker.admit(caller: "test", request: "r", body: "b") {
            grant = accepted
        } else {
            throw ExecutionBroker.Failure.unavailable
        }
        let authority = loopback?.authority ?? LiveExecutionAuthority(mode: .drive)
        if loopback == nil { #expect(authority.admit { { true } }) }
        let executor = DesktopActionExecutor(ownerToken: loopback?.token ?? "token", authority: authority)
        executor.isolatedBroker = broker
        executor.generalActions = true
        executor.generalConsent = { true }
        let bundle = "com.example.fixture"
        let left = WindowDisplay(cocoaBounds: CGRect(x: -500, y: 0, width: 500, height: 400),
                                 visible: CGRect(x: -500, y: 0, width: 500, height: 400), primaryTop: 400,
                                 id: 101, scale: 2)
        let right = WindowDisplay(cocoaBounds: CGRect(x: 0, y: 0, width: 600, height: 400),
                                  visible: CGRect(x: 0, y: 0, width: 600, height: 400), primaryTop: 400,
                                  id: 102, scale: 1, isPrimary: true)
        var displays = [left, right]
        let geometry = DisplayGeometry(id: 101, widthPt: 500, heightPt: 400, scale: 2, originX: -500)
        let bounds = CGRect(x: -450, y: 50, width: 300, height: 250)
        let scope = WindowCaptureScope(pid: 100, bundle: bundle, windowID: 51, bounds: bounds, display: geometry)
        let generation = executor.bindObservationScope(scope, mediaRequirement: .imageRequired)
        let trajectory = primitive.hasPrefix("move_")
        var consent = true
        var simulatedTime: Double?
        var lookupPending = false
        var lookupRan = false
        var duringConsent: (() -> Void)?
        let consentCheck: @MainActor @Sendable () -> Bool = {
            if let change = duringConsent {
                duringConsent = nil
                lookupRan = true
                change()
            }
            if lookupPending {
                lookupPending = false
                lookupRan = true
                simulatedTime? += primitive == "move_lookup_fresh" ? 0.05 : 0.2
            }
            return consent
        }
        let stream = trajectory || primitive == "move"
            ? try LocalMotionDetectorTests().makeStream(scope: scope, authorized: consentCheck) : nil
        defer { stream?.close() }
        var stamp = Date().timeIntervalSince1970 - 0.2
        let pixels = [UInt8](repeating: 80, count: 256)
        let frame = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: stream?.currentGeneration ?? generation,
            scope: scope, sample: stream == nil ? [] : pixels, timestamp: stream == nil ? Date().timeIntervalSince1970 : stamp,
            imageSizePx: CGSize(width: 600, height: 500))
        let image = VisualFrameBinding(frame, layoutRevision: stream?.currentLayoutRevision ?? 3)
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: -410, y: 100))
        let origin = CGPoint(x: -218, y: 100)
        let goal = CGPoint(x: -410, y: 100)
        if trajectory { transport.cursorLocation = origin }

        // Vary only detector input. The signed preview, matching timestamp source,
        // AX identity and cursor path stay identical across the paired runs.
        if primitive == "move_expired" { stamp -= WindowFrameCache.maxAge }
        func sample(at column: Int? = nil, delta: UInt8 = 100, changedPixels: Bool = false, time: Double? = nil) {
            guard let cache = stream?.activeMotionCache else { return }
            var grid = [UInt8](repeating: 80, count: 1024)
            if let column {
                for row in 4...8 {
                    for x in column..<(column + 5) { grid[row * 32 + x] += delta }
                }
            }
            stamp = time ?? (stamp + 1.0 / 30)
            let observed = changedPixels
                ? LocalMotionGridExtractor.downsample16x16(from: grid, width: 32, height: 32) : pixels
            let admitted = cache.admit(timestamp: stamp, sample: observed,
                                       motionGrid: grid, gridWidth: 32, gridHeight: 32, now: stamp)
            if changedPixels {
                #expect(admitted && observed != pixels)
                #expect(cache.latestMotionSignal?.windowPointBounds?.contains(goal) == false)
                #expect(!cache.matches(image, now: stamp))
            } else if admitted {
                // Keep appearance valid when testing the detector veto in isolation.
                let publication = CapturedObservationFrame(seq: frame.seq, jpeg: frame.jpeg,
                    captureGeneration: frame.captureGeneration, scope: scope, sample: observed,
                    timestamp: stamp, imageSizePx: frame.imageSizePx)
                #expect(cache.publish(publication))
            }
        }
        func targetChange() {
            sample(at: 2)
            #expect(stream?.latestLocalMotionSignal?.windowPointBounds?.contains(goal) == true)
        }
        if let stream {
            let output = stream.makeOutput(for: scope)
            stream.deliver(from: output, scope: scope)
            if !trajectory { #expect(output.cache.publishStill(frame)) }
            if trajectory {
                sample()
                sample()
                if primitive == "move_expired" {
                    #expect(stream.latestLocalMotionSignal?.kind == .invalidated)
                } else {
                    #expect(stream.latestLocalMotionSignal?.kind == .staticScene)
                }
                if primitive == "move_preflight" { targetChange() }
            }
        }
        var injected = false
        var distances: [Double] = []
        var previous = origin
        let opens = RecordingOpenTargetTransport()
        var approved = 0
        let reread = primitive.hasPrefix("move_read_")
        var requestedFrame = false
        var freshHits = 0
        var refreshed = 0
        var drop = false
        var focused = false
        var covered = false
        var penDowns = 0
        var execution: Task<DesktopResult, Never>?
        executor.confirmAction = { confirmation, valid in
            #expect(valid())
            approved += 1
            if reread { targetChange() }
            if primitive.hasPrefix("handwriting") { #expect(confirmation.detail.contains("Hi!")) }
            return primitive != "decline" && primitive != "handwriting_declined"
        }
        transport.onPost = { event, _ in
            if case .mouseMoved(let point, _) = event, trajectory {
                distances.append(hypot(point.x - previous.x, point.y - previous.y))
                if distances.count == 1 {
                    switch primitive {
                    case "move_motion": targetChange()
                    case "move_consent": consent = false
                    case "move_pause": stream?.pause()
                    case "move_takeover": transport.cursorLocation.x += 9
                    case "move_noise":
                        sample(at: 2, delta: 1)
                        #expect(stream?.latestLocalMotionSignal?.kind == .staticScene)
                    case "move_unrelated":
                        sample(at: 24)
                        #expect(stream?.latestLocalMotionSignal?.windowPointBounds?.contains(goal) == false)
                    default: break
                    }
                }
                if primitive == "move_arrival", point == goal { targetChange() }
                if primitive == "move_stop" { authority.revoke() }
                if primitive == "move_budget", point == goal { transport.cursorLocation.x += 8 }
                if primitive == "move_stalled" { transport.cursorLocation = origin }
                if primitive == "move_drift", point == goal, !injected {
                    transport.cursorLocation.x += 4
                    injected = true
                }
                previous = transport.cursorLocation
            }
            if case .mouseDown = event { penDowns += 1 }
            if case .mouseDragged = event, primitive == "draw_shortened" {
                #expect(authority.strokePlan?.apply(.stopHere) == .applied)
            }
            if case .mouseDragged = event, primitive == "draw_partial" { authority.revoke() }
            if case .mouseDragged = event, penDowns == 2 {
                if primitive == "handwriting_stop" { authority.revoke() }
                if primitive == "handwriting_cancel" { execution?.cancel() }
                if primitive == "handwriting_covered" { covered = true }
            }
            switch event {
            case .mouseDown, .mouseDownModified:
                if primitive == "stop" { authority.revoke() }
                if primitive == "display_drift" { displays.removeLast() }
            case .mouseUp, .mouseUpModified:
                drop = true
                if primitive == "draw_covered_at_end" { covered = true }
                if primitive == "draw_stopped_at_end" { authority.revoke() }
            case .keyDown:
                if primitive == "stop_before_button" { authority.revoke() }
            default: break
            }
        }
        var reviewingMove = false, reviewHits = 0
        var movedFrame = false
        let source = ManipulationBoundary.Window(
            identity: InputTargetIdentity(bundleID: bundle, pid: 100, windowID: 51, windowBounds: bounds,
                                          displayID: 101, captureGeneration: generation),
            title: "Source", current: { !drop || !["draw_lost", "draw_moved", "draw_resized"].contains(primitive) },
            hit: { point in
                if reviewingMove {
                    reviewHits += 1
                    #expect(MotionComparison.deadline != nil && reviewHits <= 3)
                    if reviewHits == 3 {
                        if loopback?.scenario == "moveHitStop" { authority.recordStopRequested() }
                        if loopback?.scenario == "moveHitStall" { Thread.sleep(forTimeInterval: 0.76) }
                    }
                }
                if covered || (primitive == "handwriting_off_canvas" && point.y > 140) { return nil }
                if primitive == "move_during_scan", distances.count == 1 { targetChange() }
                if requestedFrame {
                    freshHits += 1
                    if primitive == "move_read_ambiguous" { return nil }
                    if primitive == "move_read_superseded" {
                        let replacement = CapturedObservationFrame(seq: 3, jpeg: Data([3]),
                            captureGeneration: frame.captureGeneration, scope: scope, sample: pixels,
                            timestamp: Date().timeIntervalSince1970, imageSizePx: frame.imageSizePx)
                        #expect(stream?.activeMotionCache?.publishStill(replacement) == true)
                    }
                    if primitive == "move_read_again" {
                        sample(at: 2, time: Date().timeIntervalSince1970)
                        #expect(stream?.latestLocalMotionSignal?.windowPointBounds?.contains(goal) == true)
                    }
                }
                let replaced = (primitive == "move_replaced" && !distances.isEmpty) ||
                    (primitive == "move_read_changed" && requestedFrame)
                let relocated = movedFrame || (primitive == "move_read_relocated" && requestedFrame)
                let identity = ManipulationBoundary.MotionIdentity(element: replaced ? 2 : 1, role: "AXCanvas",
                    frame: relocated ? bounds.offsetBy(dx: 1, dy: 0) : bounds, parents: [51])
                return .init(motionIdentity: primitive == "move_no_identity" ? nil : identity,
                             namedControl: primitive == "ax_first", canvas: bounds.insetBy(dx: 10, dy: 10),
                             scroll: { drop && primitive == "draw_scrolled" ? [0.3] : [] })
            },
            containsLabel: { _ in false }, focus: { false }, motionScan: { primitive != "move_scan" || distances.isEmpty })
        let destination = ManipulationBoundary.Window(
            identity: InputTargetIdentity(bundleID: primitive == "cross_app" ? "com.example.destination" : bundle,
                                          pid: primitive == "cross_app" ? 200 : 100, windowID: 77,
                                          windowBounds: CGRect(x: 20, y: 40, width: 300, height: 200),
                                          displayID: 102, captureGeneration: generation),
            title: "Destination", current: { true },
            hit: { _ in .init() }, containsLabel: { _ in drop && primitive != "unverified_drop" }, focus: { focused = true; return focused })
        let blank = CanvasVerificationTests.frame()
        // Keep synthetic raster generation outside the bounded verification retries.
        let offPath = primitive == "draw_off_path" ? CanvasVerificationTests.frame { x, _ in x == 400 } : nil
        var reads = 0
        var scopeChecksAfterLoss = 0
        func currentImage() -> Bool {
            guard let stream else { return true }
            if lookupRan && primitive.hasPrefix("move_scope_") { scopeChecksAfterLoss += 1 }
            if !lookupRan && ((primitive == "move_scope_step" && distances.count == 1) ||
                              (primitive == "move_scope_arrival" && distances.count == 5)) {
                // Only this scope check fails. The next consent read would succeed.
                lookupRan = true
                consent = false
                defer { consent = true }
                return stream.consentIsCurrent
            }
            return stream.consentIsCurrent
        }
        executor.isolatedManipulation = ManipulationBoundary(source: source,
            image: .init(binding: image, preview: frame, current: currentImage, matchingTimestamp: {
                             // After a post, matchingTimestamp runs at the final checkpoint.
                             // Keep the frame fresh while the capture queue changes the goal.
                             if primitive.hasPrefix("move_hidden_"), !lookupRan,
                                distances.count == (primitive == "move_hidden_arrival" ? 5 : 1) {
                                 duringConsent = {
                                     let disjoint = primitive == "move_hidden_disjoint"
                                     sample(at: disjoint ? 24 : 2)
                                     #expect(stream?.activeMotionCache?.latestMotionSignal?.windowPointBounds?.contains(goal) == !disjoint)
                                     sample()
                                     sample()
                                     #expect(stream?.activeMotionCache?.latestMotionSignal?.kind == .staticScene)
                                     #expect(stream?.activeMotionCache?.matches(image, now: stamp) == true)
                                 }
                             }
                             if !lookupRan && ((primitive == "move_consent_step" && distances.count == 1) ||
                                               (primitive == "move_consent_arrival" && distances.count == 5)) {
                                 duringConsent = targetChange
                             }
                             if !lookupRan && ((primitive == "move_pixels_step" && distances.count == 1) ||
                                               (primitive == "move_pixels_arrival" && distances.count == 5)) {
                                 #expect(stream?.activeMotionCache?.matches(image, now: Date().timeIntervalSince1970) == true)
                                 duringConsent = { sample(at: 24, changedPixels: true) }
                             }
                             if let now = simulatedTime, !lookupRan {
                                 // Scan begins 0.5s after capture and takes 0.9s. Only the
                                 // frame crosses 1.5s during the final consent lookup.
                                 simulatedTime = now + 0.9
                                 lookupPending = true
                                 return now - 0.5
                             }
                             return primitive == "move_stale" && !distances.isEmpty
                                 ? frame.timestamp : (simulatedTime ?? Date().timeIntervalSince1970)
                         },
                         refresh: {
                             refreshed += 1
                             if primitive.hasPrefix("move_lookup_"), !lookupRan,
                                distances.count == (primitive == "move_lookup_arrival" ? 5 : 1) {
                                 simulatedTime = Date().timeIntervalSince1970 + 0.5
                             }
                             if primitive.hasPrefix("move_refresh"), !distances.isEmpty, !injected {
                                 injected = true
                                 targetChange()
                                 if primitive == "move_refresh_hidden" {
                                     sample()
                                     sample()
                                     #expect(stream?.latestLocalMotionSignal?.kind == .staticScene)
                                 }
                                 return false
                             }
                             if primitive == "move_refresh", injected { sample() }
                             if primitive == "move_wait_stop", !distances.isEmpty { authority.recordStopRequested() }
                             if primitive == "move_recover", !distances.isEmpty, !injected {
                                 injected = true
                                 return false
                             }
                             return primitive != "image_drift" || refreshed == 1
                         },
                         motionStream: stream, now: {
                             let now = simulatedTime ?? Date().timeIntervalSince1970
                             if reread && approved > 0 && !requestedFrame {
                                 requestedFrame = true
                                 // Publish only after the motion veto, while the original cache waits.
                                 Task { @MainActor in
                                     if primitive == "move_read_stale" { return }
                                     sample()
                                     sample()
                                     let fresh = CapturedObservationFrame(seq: 2,
                                         jpeg: primitive == "move_read_pixels" ? Data([2]) : frame.jpeg,
                                         captureGeneration: frame.captureGeneration, scope: scope, sample: pixels,
                                         timestamp: Date().timeIntervalSince1970, imageSizePx: frame.imageSizePx)
                                     #expect(stream?.activeMotionCache?.publishStill(fresh) == true)
                                     if primitive == "move_read_cancel" { execution?.cancel() }
                                     if primitive == "move_read_takeover" { authority.revoke() }
                                     if primitive == "move_read_stop" { authority.recordStopRequested() }
                                     if primitive == "move_read_revoked" { consent = false }
                                 }
                             }
                             return now
                         },
                         captureCanvas: { _ in
                             reads += 1
                             if reads == 1 { return blank }
                             if primitive == "draw_capture_refused" { return nil }
                             if primitive == "draw_verify_stop" {
                                 #expect(drop)
                                 authority.revoke()
                             }
                             if primitive == "draw_late", reads > 2 {
                                 return CanvasVerificationTests.frame { x, y in
                                     (80...100).contains(x) && y == 100 + (x - 80) * 25 / 20 ||
                                     (100...230).contains(x) && y == 125 + (x - 100) * 115 / 130
                                 }
                             }
                             return offPath ?? blank
                         }, cachedCanvas: { _, _ in
                             (blank, CanvasVerificationTests.frame { x, y in
                                 (80...100).contains(x) && y == 100 + (x - 80) * 25 / 20
                             })
                         }),
            displays: { displays }, windowAt: { _, point in point.x < 0 ? source : destination },
            windowOn: { _, _ in destination }, driver: LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false),
            opener: SafeTargetOpener(transport: opens,
                fileSystem: InMemoryFolderValidationFileSystem(directories: ["/Users/fixture", "/Users/fixture/Projects"]),
                homeDirectory: "/Users/fixture"), canPost: { true })

        var args: [String: Any] = ["x": 80, "y": 100, "dx": 230, "dy": 240, "target": "Custom surface"]
        let kind: String
        switch primitive {
        case "open_url", "open_folder", "unsafe_url":
            kind = primitive == "open_folder" ? "open_folder" : "open_url"
            args = ["target": primitive == "open_folder" ? "~/Projects" :
                        primitive == "unsafe_url" ? "https://127.0.0.1" : "https://example.com/"]
        case "cross_window", "cross_app", "unverified_drop", "display_drift":
            kind = "cross_drag"
            args = ["x": -410, "y": 100, "dx": 90, "dy": 150, "app": bundle, "dest_app": destination.identity.bundleID,
                    "display": "display 1", "dest_display": "display 2", "expect": "New item", "modifiers": "alt"]
        case "display_focus":
            kind = "display_focus"
            args = ["app": bundle, "display": "display 2"]
        case let name where name.hasPrefix("draw") || name.hasPrefix("pan_") ||
            ["resize", "marquee", "zoom", "stop", "stop_before_button"].contains(name):
            kind = "canvas"
            args["canvas_op"] = primitive.hasPrefix("pan_") || primitive.hasPrefix("stop") ? "pan"
                : primitive.hasPrefix("draw") ? "draw" : primitive
            args["value"] = primitive.hasPrefix("stop") ? "space" : primitive.replacingOccurrences(of: "pan_", with: "")
            if primitive.hasPrefix("draw") { args["points"] = "80,100;100,125;230,240" }
            if primitive == "zoom" { args["dy"] = 100; args["modifiers"] = "cmd" }
        case let name where name.hasPrefix("handwriting"):
            kind = "canvas"
            args = ["canvas_op": "handwriting", "x": 80, "y": 100, "dx": 230, "dy": 240,
                    "value": name == "handwriting_too_long" ? String(repeating: "Hi! many words ", count: 12) : "Hi!"]
        case "bench_triangle", "bench_wave":
            // The two drawings from the paired benchmark, scaled into this window.
            kind = "canvas"
            let points = primitive == "bench_triangle" ? [(110, 240), (185, 115), (260, 240), (110, 240)]
                : [(50, 170), (110, 120), (170, 190), (230, 120)]
            args = ["canvas_op": "draw", "x": points[0].0, "y": points[0].1, "dx": points[3].0, "dy": points[3].1,
                    "points": points.map { "\($0.0),\($0.1)" }.joined(separator: ";")]
        default:
            kind = "visual_act"
            args["operation"] = ["drag", "scroll", "move", "double", "triple", "right", "middle"].contains(primitive)
                ? primitive : "click"
            args["button"] = ["right", "middle"].contains(primitive) ? primitive : "left"
            args["count"] = primitive == "double" ? 2 : primitive == "triple" ? 3 : 1
            if trajectory { args["operation"] = "move" }
            if primitive != "move", !trajectory { args["modifiers"] = "shift" }
            if primitive.hasPrefix("display_") || primitive == "wrong_display" {
                args["display"] = primitive == "wrong_display" ? "display 2" : "display 1"
            }
            switch primitive {
            case "display_ax": args["value"] = "ax"; args["x"] = -410
            case "display_local": args["value"] = "display_local"; args["x"] = 90
            case "display_normalized": args["value"] = "normalized"; args["x"] = 1800; args["y"] = 2500
            case "display_backing_pixel": args["value"] = "backing_pixel"; args["x"] = 180; args["y"] = 200
            default: break
            }
        }
        let receiptCase = primitive.hasPrefix("move_read_ack")
        let command = try loopback?.action ?? signed(kind, args: args, bundle: bundle, bound: true,
                                 id: receiptCase ? "move-task_12345678-c" : "c")
        execution = Task { await executor.execute(command, sessionID: loopback?.session ?? "ss", mode: .drive, grant: grant) }
        let result = try #require(await execution?.value)
        // Everything is up before the call returns, which P0.5 waits for.
        let ups = transport.events.count { if case .mouseUp = $0 { true } else { false } }
        if primitive.hasPrefix("handwriting") || primitive.hasPrefix("bench") { #expect(ups == penDowns) }
        // Only a gesture that began and did not finish is a partial change. It never reopens input.
        let partial = ["draw_partial", "draw_shortened", "stop", "display_drift", "handwriting_stop", "handwriting_cancel", "handwriting_covered"].contains(primitive)
        #expect(result.partialChange == partial, "\(result)")
        if partial { #expect(!result.retryable && authority.hasUnresolvedWrite) }
        if reread {
            #expect(!result.ok && !result.verified && !result.canLookAgain && !result.retryable)
            #expect(result.dispatchCertainty == .notSent && !authority.hasUnresolvedWrite)
            #expect(transport.events.isEmpty && approved == 1 && refreshed == 1 && requestedFrame, "\(result)")
            let cancelled = ["move_read_cancel", "move_read_takeover", "move_read_stop", "move_read_revoked"].contains(primitive)
            #expect(result.message.contains("Movement cancelled") == cancelled)
            let scanned = !cancelled && !["move_read_stale", "move_read_pixels"].contains(primitive)
            #expect(freshHits == (scanned ? 1 : 0))
            let same = receiptCase || ["move_read_same", "move_read_closed", "move_read_late_stop", "move_read_late_consent",
                        "move_read_wrong_session", "move_read_duplicate", "move_read_rebound", "move_read_newer"].contains(primitive)
            #expect(result.message.contains("same accessible element") == same)
            if primitive == "move_read_closed" { broker.finish(grant) }
            if primitive == "move_read_late_stop" { authority.recordStopRequested() }
            if primitive == "move_read_late_consent" { consent = false }
            if primitive == "move_read_rebound" { executor.bindObservationScope(scope, mediaRequirement: .imageRequired) }
            if primitive == "move_read_newer" {
                let newer = CapturedObservationFrame(seq: 3, jpeg: frame.jpeg,
                    captureGeneration: frame.captureGeneration, scope: scope, sample: pixels,
                    timestamp: Date().timeIntervalSince1970, imageSizePx: frame.imageSizePx)
                #expect(stream?.activeMotionCache?.publishStill(newer) == true)
            }
            if primitive == "move_read_duplicate" {
                let duplicate = await executor.execute(command, sessionID: "ss", mode: .drive, grant: grant)
                #expect(!duplicate.ok && duplicate.dispatchCertainty == .notSent)
            }
            if let loopback {
                reviewingMove = true
                try await loopback.settle(result, executor: executor, broker: broker, grant: grant,
                                          stream: try #require(stream), reviewHits: { reviewHits }) {
                    movedFrame = loopback.scenario == "moveGeometry"
                    covered = loopback.scenario == "moveCovered"
                }
                if loopback.scenario.hasPrefix("moveHit") { #expect(reviewHits == 3) }
                #expect(transport.events.isEmpty && approved == 1)
                return
            }
            if receiptCase {
                let refusal = try #require(MotionRefusal(executor: executor, action: command, result: result,
                                                         session: "ss", grant: grant))
                #expect(executor.takeMotionVeto(command, sessionID: "ss", grant: grant) == nil)
                let raw = MotionReceiptTests.raw
                let event = try #require(BrainServerEvent.parse(jsonString: raw, expectedSession: "ss"))
                let old = UUID(), next = UUID()
                let text = "Move the pointer to that same target"
                if primitive == "move_read_ack_early" {
                    let reused = refusal.request(text, typed: true, draft: next, authorityCurrent: { true }, compare: { _ in true })
                    #expect(!reused)
                }
                let wrong = try #require(BrainServerEvent.parse(jsonString: raw.replacingOccurrences(
                    of: "12345678-c", with: "12345678-d"), expectedSession: "ss"))
                let other = try #require(BrainServerEvent.parse(jsonString: raw.replacingOccurrences(
                    of: #""session":"ss""#, with: #""session":"other""#), expectedSession: "other"))
                let callback = primitive == "move_read_ack_wrong" ? wrong : primitive == "move_read_ack_session" ? other : event
                let acknowledged = refusal.acknowledge(callback, draft: old)
                #expect(acknowledged == !["move_read_ack_wrong", "move_read_ack_early", "move_read_ack_session"].contains(primitive))
                broker.finish(grant)
                if primitive == "move_read_ack_duplicate" {
                    #expect(!refusal.acknowledge(event, draft: old))
                }
                if primitive == "move_read_ack_expired" || primitive == "move_read_ack_static" {
                    try await Task.sleep(until: refusal.frameDeadline + .milliseconds(20))
                    #expect((refusal.editorDeadline ?? .now) > .now)
                }
                if primitive == "move_read_ack_static" {
                    sample(time: Date().timeIntervalSince1970)
                    #expect(stream?.latest()?.seq == frame.seq)
                }
                if primitive == "move_read_ack_revoked" { consent = false }
                if primitive == "move_read_ack_rebound" {
                    executor.bindObservationScope(scope, mediaRequirement: .imageRequired)
                }
                if primitive == "move_read_ack_motion" {
                    sample(at: 2, time: Date().timeIntervalSince1970)
                    sample(time: Date().timeIntervalSince1970 + 0.01)
                }
                if primitive == "move_read_ack_newer" {
                    let newer = CapturedObservationFrame(seq: 3, jpeg: frame.jpeg,
                        captureGeneration: frame.captureGeneration, scope: scope, sample: pixels,
                        timestamp: Date().timeIntervalSince1970, imageSizePx: frame.imageSizePx)
                    #expect(stream?.activeMotionCache?.publishStill(newer) == true)
                }
                var scans = 0
                let duringFocus = primitive.hasPrefix("move_read_ack_focus_")
                var finalReads = 0
                let matched = refusal.request(primitive == "move_read_ack_click" ? "Click that same target" : text,
                                              typed: primitive != "move_read_ack_generated",
                                              draft: primitive == "move_read_ack_old" ? old : next,
                                              authorityCurrent: {
                    // The foreground lookup can block while the output queue admits
                    // samples. Keep the original focused window and gate unchanged.
                    if duringFocus && scans == 1 {
                        finalReads += 1
                        guard let cache = stream?.activeMotionCache, let before = cache.comparisonRevision else {
                            Issue.record("Missing comparison cache"); return false
                        }
                        switch primitive {
                        case "move_read_ack_focus_stopped": cache.stop()
                        case "move_read_ack_focus_closed": stream?.close()
                        default:
                            let time = max(stamp + 0.01, Date().timeIntervalSince1970)
                            var observed = pixels
                            if primitive != "move_read_ack_focus_static" { observed[0] += 1 }
                            let grid = [UInt8](repeating: 80, count: 1024)
                            _ = cache.admit(timestamp: time, sample: observed, motionGrid: grid,
                                            gridWidth: 32, gridHeight: 32, now: time)
                            if primitive == "move_read_ack_focus_return" {
                                _ = cache.admit(timestamp: time + 0.01, sample: pixels, motionGrid: grid,
                                                gridWidth: 32, gridHeight: 32, now: time + 0.01)
                            }
                        }
                        #expect((cache.comparisonRevision == before) == (primitive == "move_read_ack_focus_static"))
                        #expect(authority.isActive)
                    }
                    return authority.isActive
                }) { reference in
                    scans += 1
                    if primitive == "move_read_ack_during" { consent = false }
                    return reference.matches(window: 51, limit: 2, current: { true },
                        readRole: { $0 == 51 ? "AXWindow" : "AXCanvas" }, parent: { _ in 51 },
                        children: { node, _ in (node == 51 ? [1] : [], .complete) })
                }
                let expected = ["move_read_ack", "move_read_ack_expired", "move_read_ack_static",
                                "move_read_ack_focus_static"].contains(primitive)
                #expect(matched == expected)
                #expect(finalReads == (duringFocus ? 1 : 0))
                #expect(scans == (expected || duringFocus || primitive == "move_read_ack_during" ? 1 : 0))
                #expect(!refusal.acknowledge(event, draft: next))
                let reused = refusal.request(text, typed: true, draft: UUID(), authorityCurrent: { true }, compare: { _ in true })
                #expect(!reused)
                #expect(transport.events.isEmpty && approved == 1)
                return
            }
            let session = primitive == "move_read_wrong_session" ? "other" : "ss"
            let pin = executor.takeMotionVeto(command, sessionID: session, grant: grant)
            if primitive == "move_read_same" {
                let proof = try #require(pin)
                #expect(proof.target.element == AnyHashable(1) && proof.target.frame == bounds)
                #expect(proof.goal == goal && proof.frame.seq == 2 && proof.frame.scope == scope)
                #expect(executor.takeMotionVeto(command, sessionID: "ss", grant: grant) == nil)
                let replay = try signed(kind, args: args, bundle: bundle, bound: true, id: "new-id")
                let refused = await executor.execute(replay, sessionID: "ss", mode: .drive, grant: grant)
                #expect(!refused.ok && refused.dispatchCertainty == .notSent)
            } else {
                #expect(pin == nil)
            }
            #expect(executor.takeMotionVeto(command, sessionID: "ss", grant: grant) == nil)
            #expect(transport.events.isEmpty && approved == 1)
            return
        }
        #expect(executor.takeMotionVeto(command, sessionID: "ss", grant: grant) == nil)
        if ["move_motion", "move_arrival", "move_hidden_step", "move_refresh_hidden", "move_preflight"].contains(primitive) {
            #expect(result.message.contains("Motion at the target") && !result.retryable)
            if !distances.isEmpty { #expect(broker.hasBlockingReceipts) }
        } else if ["move_stop", "move_expired", "move_consent", "move_pause", "move_takeover", "move_replaced"].contains(primitive) {
            #expect(!result.message.contains("Motion at the target"))
        }
        switch primitive {
        case "handwriting":
            #expect(result.dispatchCertainty == .possiblySent && !result.ok && !result.verified && !result.retryable
                    && authority.hasUnresolvedWrite && broker.hasBlockingReceipts && approved == 1, "\(result)")
            // JPEG (80, 100)-(230, 240) is this rectangle in desktop points, less a 1 pt edge.
            let area = CGRect(x: -410, y: 100, width: 75, height: 70).insetBy(dx: 0.99, dy: 0.99)
            let strokes = try CanvasStrokePlanner.handwriting("Hi!", in: area.insetBy(dx: 0.01, dy: 0.01))
            let starts = transport.events.compactMap { event -> CGPoint? in
                if case .mouseDown(_, let point, _, _) = event { return point }
                return nil
            }
            #expect(starts.count == strokes.count && zip(starts, strokes).allSatisfy {
                hypot($0.x - $1[0].x, $0.y - $1[0].y) < 0.01
            })
            #expect(transport.events.allSatisfy {
                if case .mouseDragged(_, let point, _) = $0 { return area.contains(point) }
                return true
            })
        case "handwriting_stop", "handwriting_cancel", "handwriting_covered":
            #expect(result.dispatchCertainty == .possiblySent && !result.verified && penDowns == 2, "\(result)")
            let count = transport.events.count
            if case .mouseUp = transport.events[count - 1] {} else { Issue.record("The pen must lift last.") }
            try await Task.sleep(for: .milliseconds(40))
            #expect(transport.events.count == count)
        case "draw_late":
            #expect(result.verified && reads >= 3 && penDowns == 1, "\(result), reads \(reads)")
        case "draw_partial", "draw_shortened":
            #expect(result.message.contains("%") && !result.message.contains("100%") && !result.verified && ups == 1)
        case "draw", "draw_off_path":
            #expect(result.dispatchCertainty == .possiblySent && !result.ok && !result.verified && !result.retryable)
            #expect(authority.hasUnresolvedWrite && broker.hasBlockingReceipts)
            #expect(result.message.contains("couldn’t verify"), "\(result), reads \(reads)")
            #expect(penDowns == 1)
        case "draw_covered_at_end", "draw_stopped_at_end",
             "draw_capture_refused", "draw_moved", "draw_resized", "draw_lost", "draw_scrolled", "draw_verify_stop":
            // The last mouse-up was sent. The result is unknown, not partway.
            #expect(result.dispatchCertainty == .possiblySent && !result.ok && !result.verified, "\(result)")
            #expect(!result.retryable && authority.hasUnresolvedWrite && penDowns == 1 && ups == 1)
        case "handwriting_declined", "handwriting_off_canvas", "handwriting_too_long":
            #expect(result.dispatchCertainty == .notSent && transport.events.isEmpty, "\(result)")
            #expect(approved == (primitive == "handwriting_declined" ? 1 : 0))
        case "bench_triangle", "bench_wave":
            #expect(result.dispatchCertainty == .possiblySent && !result.ok && !result.verified
                    && authority.hasUnresolvedWrite && broker.hasBlockingReceipts && approved == 1 && penDowns == 1, "\(result)")
            let drawn = transport.events.count { if case .mouseDragged = $0 { true } else { false } }
            #expect(drawn == 3)
        case "move_hidden_step", "move_hidden_arrival",
             "move_lookup_step", "move_lookup_arrival", "move_consent_step", "move_consent_arrival",
             "move_pixels_step", "move_pixels_arrival", "move_scope_step", "move_scope_arrival":
            #expect(lookupRan && !result.ok && !result.verified && !result.retryable)
            #expect(result.dispatchCertainty == .possiblySent && authority.hasUnresolvedWrite)
            #expect(distances.count == (primitive.hasSuffix("_arrival") ? 5 : 1))
            if primitive.hasPrefix("move_scope_") {
                #expect(stream?.consentIsCurrent == true && scopeChecksAfterLoss == 0)
                #expect(transport.events.count == distances.count)
            }
        case "move_static", "move_noise", "move_unrelated", "move_lookup_fresh", "move_hidden_disjoint":
            if primitive == "move_lookup_fresh" || primitive == "move_hidden_disjoint" { #expect(lookupRan) }
            #expect(result.dispatchCertainty == .dispatched && approved == 1 && transport.cursorLocation == goal)
            #expect(distances.count == 5 && transport.events.count == distances.count)
        case "move_preflight", "move_expired":
            #expect(result.dispatchCertainty == .notSent && transport.events.isEmpty && !authority.hasUnresolvedWrite)
        case "move_motion", "move_arrival", "move_consent", "move_pause", "move_during_scan", "move_takeover",
             "move_refresh", "move_refresh_hidden":
            #expect(result.dispatchCertainty == .possiblySent && !result.ok && !result.retryable && authority.hasUnresolvedWrite)
            #expect(distances.count == (primitive == "move_arrival" ? 5 : 1))
            #expect(transport.events.count == distances.count && approved == 1)
        case "move_drift", "move_recover":
            #expect(result.dispatchCertainty == .dispatched && approved == 1 && injected)
            #expect(transport.cursorLocation == goal)
            #expect(distances.allSatisfy { $0 <= 48 })
            #expect(distances.reduce(0, +) == (primitive == "move_drift" ? 196 : 192))
        case "move_budget":
            #expect(!result.ok && result.dispatchCertainty == .possiblySent)
            let corrections = distances.count - 5
            #expect(corrections > 0 && distances.count < 32)
            #expect(distances.reduce(0, +) + Double(corrections) * 8 <= 600)
        case "move_stop", "move_replaced", "move_stalled", "move_stale", "move_scan", "move_wait_stop":
            #expect(result.dispatchCertainty == .possiblySent && !result.ok && !result.retryable)
            #expect(!distances.isEmpty && distances.reduce(0, +) <= 600)
            if primitive != "move_stalled" { #expect(distances.count == 1) }
        case "move_no_identity", "ax_first", "image_drift", "wrong_display", "decline", "unsafe_url":
            #expect(result.dispatchCertainty == .notSent, "\(result)")
            #expect(transport.events.isEmpty && opens.openedURLs.isEmpty && opens.openedFolders.isEmpty)
        case "stop_before_button":
            #expect(result.dispatchCertainty == .possiblySent, "\(result)")
            #expect(transport.events.contains { if case .keyUp = $0 { true } else { false } })
            #expect(!transport.events.contains { if case .mouseDown = $0 { true } else { false } })
        case "stop", "display_drift":
            #expect(result.dispatchCertainty == .possiblySent, "\(result)")
            #expect(transport.events.contains { if case .mouseUp = $0 { true } else { false } })
            #expect(transport.events.contains { if case .keyUp = $0 { true } else { false } })
            #expect(!transport.events.contains { if case .mouseDragged = $0 { true } else { false } })
        case "cross_window", "cross_app":
            #expect(result.verified && approved == 1, "\(result)")
            #expect(drop)
        case "unverified_drop":
            #expect(result.dispatchCertainty == .possiblySent && !result.verified && drop, "\(result)")
        case "display_focus":
            #expect(result.verified && focused, "\(result)")
        case "open_url", "open_folder":
            #expect(result.dispatchCertainty == .dispatched && approved == 1, "\(result)")
            #expect(opens.openedURLs.count + opens.openedFolders.count == 1)
        case "scroll", "pan_scroll", "zoom":
            #expect(result.dispatchCertainty == .dispatched, "\(result)")
            let anchors = transport.events.compactMap { event -> CGPoint? in
                switch event {
                case .scrollWheel(_, _, let anchor, _), .scrollWheelModified(_, _, let anchor, _, _): anchor
                default: nil
                }
            }
            #expect(anchors.count > 1 && anchors.allSatisfy { $0 == CGPoint(x: -410, y: 100) })
        case "click", "double", "triple", "right", "middle", "display_click",
             "display_ax", "display_local", "display_normalized", "display_backing_pixel":
            #expect(result.dispatchCertainty == .dispatched && approved == 1, "\(result)")
            let clicks = transport.events.filter {
                if case .mouseDownModified(let button, let point, _, let flags, _) = $0 {
                    return button == (["right", "middle"].contains(primitive) ? primitive : "left") &&
                        abs(point.x + 410) < 0.01 && abs(point.y - 100) < 0.01 &&
                        flags == CGEventFlags.maskShift.rawValue
                }
                return false
            }
            #expect(clicks.count == (args["count"] as? Int))
        default:
            #expect(result.dispatchCertainty == .dispatched && !transport.events.isEmpty, "\(result)")
        }
    }

    @Test func unverifiedDrawingKeepsWriteFenceUntilExplicitReconciliation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        guard case .accepted(let grant) = try broker.admit(caller: "test", request: "r1", body: "draw1") else {
            throw ExecutionBroker.Failure.unavailable
        }
        let authority = LiveExecutionAuthority(mode: .drive)
        #expect(authority.admit { { true } })
        let executor = DesktopActionExecutor(ownerToken: "token", authority: authority)
        executor.isolatedBroker = broker
        executor.generalActions = true
        executor.generalConsent = { true }
        executor.confirmAction = { _, _ in true }

        let bundle = "com.figma.Desktop"
        let display = WindowDisplay(cocoaBounds: CGRect(x: -500, y: 0, width: 500, height: 400),
                                    visible: CGRect(x: -500, y: 0, width: 500, height: 400), primaryTop: 400,
                                    id: 101, scale: 2, isPrimary: true)
        let geometry = DisplayGeometry(id: 101, widthPt: 500, heightPt: 400, scale: 2, originX: -500)
        let bounds = CGRect(x: -450, y: 50, width: 300, height: 250)
        let scope = WindowCaptureScope(pid: 100, bundle: bundle, windowID: 51, bounds: bounds, display: geometry)
        let generation = executor.bindObservationScope(scope, mediaRequirement: .imageRequired)
        let frame = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: generation,
                                             scope: scope, imageSizePx: CGSize(width: 600, height: 500))
        let image = VisualFrameBinding(frame, layoutRevision: 3)
        let source = ManipulationBoundary.Window(
            identity: InputTargetIdentity(bundleID: bundle, pid: 100, windowID: 51, windowBounds: bounds,
                                          displayID: 101, captureGeneration: generation),
            title: "Canvas", current: { true }, hit: { _ in .init(canvas: bounds.insetBy(dx: 10, dy: 10)) },
            containsLabel: { _ in false }, focus: { true }
        )
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: -410, y: 100))
        let opens = RecordingOpenTargetTransport()
        let blank = CanvasVerificationTests.frame { _, _ in false }
        var emitVerified = false
        var reads = 0
        func makeBoundary(for targetGen: UInt64) -> ManipulationBoundary {
            let genScope = WindowCaptureScope(pid: 100, bundle: bundle, windowID: 51, bounds: bounds, display: geometry)
            let genFrame = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: targetGen,
                                                    scope: genScope, imageSizePx: CGSize(width: 600, height: 500))
            let genSource = ManipulationBoundary.Window(
                identity: InputTargetIdentity(bundleID: bundle, pid: 100, windowID: 51, windowBounds: bounds,
                                              displayID: 101, captureGeneration: targetGen),
                title: "Canvas", current: { true }, hit: { _ in .init(canvas: bounds.insetBy(dx: 10, dy: 10)) },
                containsLabel: { _ in false }, focus: { true }
            )
            return ManipulationBoundary(
                source: genSource,
                image: .init(binding: VisualFrameBinding(genFrame, layoutRevision: 3), preview: genFrame,
                             current: { true }, matchingTimestamp: { genFrame.timestamp }, refresh: { true },
                             captureCanvas: { _ in
                                 reads += 1
                                 if !emitVerified || reads == 1 { return blank }
                                 return CanvasVerificationTests.frame { x, y in
                                     (80...100).contains(x) && y == 100 + (x - 80) * 25 / 20 ||
                                     (100...230).contains(x) && y == 125 + (x - 100) * 115 / 130
                                 }
                             }),
                displays: { [display] }, windowAt: { _, _ in genSource }, windowOn: { _, _ in genSource },
                driver: LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false),
                opener: SafeTargetOpener(transport: opens,
                                         fileSystem: InMemoryFolderValidationFileSystem(), homeDirectory: "/Users/fixture"),
                canPost: { true }
            )
        }
        _ = (image, source)
        executor.isolatedManipulation = makeBoundary(for: generation)

        // 1. Unverified drawing stroke leaves BOTH authority and broker fenced.
        let stroke1 = try signed("canvas", args: [
            "canvas_op": "draw", "x": 80, "y": 100, "dx": 230, "dy": 240, "points": "80,100;100,125;230,240"
        ], bundle: bundle, bound: true, id: "draw-1")
        let firstResult = await executor.execute(stroke1, sessionID: "ss", mode: .drive, grant: grant)
        #expect(!firstResult.ok && !firstResult.verified && firstResult.dispatchCertainty == .possiblySent)
        #expect(authority.hasUnresolvedWrite)
        #expect(broker.hasBlockingReceipts)

        // 2. Changed second stroke is refused while the write fence is up.
        let stroke2 = try signed("canvas", args: [
            "canvas_op": "draw", "x": 90, "y": 110, "dx": 220, "dy": 230, "points": "90,110;220,230"
        ], bundle: bundle, bound: true, id: "draw-2")
        let blocked = await executor.execute(stroke2, sessionID: "ss", mode: .drive, grant: grant)
        #expect(!blocked.ok && blocked.dispatchCertainty == .notSent)

        // 3. Finishing the grant still leaves the broker fenced until explicit human acknowledgement.
        broker.finish(grant)
        #expect(broker.hasBlockingReceipts)
        do {
            _ = try broker.admit(caller: "test", request: "r2", body: "draw2")
            Issue.record("Broker must reject new write admission before explicit reconciliation")
        } catch ExecutionBroker.Failure.unavailable {
            // Expected while unresolved drawing receipt is unacknowledged.
        }

        // 4. Explicit manual inspection clears the broker fence; a fresh verified stroke then settles cleanly.
        let review = try #require(broker.beginUnresolvedIntentReview())
        try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
        #expect(!broker.hasBlockingReceipts)

        guard case .accepted(let grant2) = try broker.admit(caller: "test", request: "r2", body: "draw2") else {
            throw ExecutionBroker.Failure.unavailable
        }
        let authority2 = LiveExecutionAuthority(mode: .drive)
        #expect(authority2.admit { { true } })
        let executor2 = DesktopActionExecutor(ownerToken: "token", authority: authority2)
        executor2.isolatedBroker = broker
        executor2.generalActions = true
        executor2.generalConsent = { true }
        executor2.confirmAction = { _, _ in true }
        let generation2 = executor2.bindObservationScope(scope, mediaRequirement: .imageRequired)
        executor2.isolatedManipulation = makeBoundary(for: generation2)
        emitVerified = true
        reads = 0

        let verifiedStroke = try signed("canvas", args: [
            "canvas_op": "draw", "x": 80, "y": 100, "dx": 230, "dy": 240, "points": "80,100;100,125;230,240"
        ], bundle: bundle, bound: true, id: "draw-3")
        let verifiedResult = await executor2.execute(verifiedStroke, sessionID: "ss", mode: .drive, grant: grant2)
        #expect(verifiedResult.ok && verifiedResult.verified && verifiedResult.dispatchCertainty == .observedEffect)
        #expect(!authority2.hasUnresolvedWrite && !broker.hasBlockingReceipts)
    }

    // MARK: - A dialog that appears after the observation

    /// Before the dialog appeared the layer was nil. The press is refused only
    /// if the recheck now returns something else or an incomplete result.
    private func notices(_ graph: [String: [String]], focus: [String] = ["window/Tab", "window"],
                         attached: [String] = []) -> Bool {
        let now = AXActiveLayer.recheck("window", focusPath: focus, attached: attached,
                                        children: { node, _ in (graph[node] ?? [], .complete) },
                                        isTransient: { $0.hasSuffix("dialog") }, visible: { _ in true },
                                        contains: { $1.hasPrefix($0 + "/") })
        return now.0 != nil || now.1 != .complete
    }

    @Test func unchangedWindowStaysUsable() {
        #expect(!notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/text"]]))
    }

    @Test func lateSheetIsNoticed() {
        #expect(notices(["window": ["window/Tab"]], attached: ["window/dialog"]))
    }

    @Test func lateDirectDialogIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/dialog"]]))
    }

    @Test func lateNestedDialogWithFocusIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/dialog"]],
                        focus: ["window/group/dialog/OK", "window/group/dialog", "window/group", "window"]))
    }

    /// `observe` finds this dialog by scanning the whole window. The recheck must too.
    @Test func lateNestedDialogWithoutFocusIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/dialog"]]))
    }

    @Test func partialLayerChecksBlock() {
        for status in [AXScanStatus.unavailable, .truncated] {
            let result = AXActiveLayer.recheck(0, focusPath: [], attached: [],
                children: { node, _ in node == 0 ? ([1], .complete) : ([], status) },
                isTransient: { _ in false }, visible: { _ in true }, contains: { _, _ in false })
            #expect(result.1 == status)
        }
        var budget = true
        let timed = AXActiveLayer.recheck(0, focusPath: [], attached: [], withinBudget: { budget },
            children: { _, _ in ([], .complete) }, isTransient: { _ in budget = false; return false },
            visible: { _ in true }, contains: { _, _ in false })
        #expect(timed.1 == .truncated)
    }

    @Test func largeWindowRecheckCost() {
        // Compare routing + final write on the same tree. No AX IPC in this fixture.
        var visits = 0
        func children(_ node: Int) -> [Int] {
            visits += 1
            return [2 * node + 1, 2 * node + 2].filter { $0 < 400 }
        }
        func measure(_ check: () -> Bool) -> Duration {
            let start = ContinuousClock.now
            for _ in 0..<100 {
                let allowed = check() && check()
                #expect(allowed)
            }
            return start.duration(to: .now) / 100
        }
        let old = measure {
            let direct = children(0).filter { $0 == 400 }
            return AXActiveLayer.select(direct, contains: { _, _ in false }).1 == .complete
        }
        #expect(visits == 200)
        visits = 0
        let new = measure {
            let result = AXActiveLayer.recheck(0, focusPath: [], attached: [], limit: 400,
                children: { node, _ in (children(node), .complete) },
                isTransient: { $0 == 400 }, visible: { _ in true }, contains: { _, _ in false })
            return result.1 == .complete && result.0 == nil
        }
        #expect(visits == 80_000)
        print("400-node fixture per action before", old, "after", new, "added", new - old)
    }
}
