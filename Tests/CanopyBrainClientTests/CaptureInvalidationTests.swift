import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Gap B · Capture invalidation & observation contract")
struct CaptureInvalidationTests {
    private let bundle = "com.apple.TextEdit"
    private let retinaDisplay = DisplayGeometry(id: 2, widthPt: 1512, heightPt: 982, scale: 2.0, originX: 0, originY: 0)
    private let standardDisplay = DisplayGeometry(id: 3, widthPt: 1920, heightPt: 1080, scale: 1.0, originX: -1920, originY: 0)

    private func makeTestImage(luma: UInt8) -> CGImage? {
        let width = 32
        let height = 32
        var bytes = [UInt8](repeating: luma, count: width * height * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        return bytes.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
    }

    @Test func micAndScreenAuthorizationsAreIndependentAndAXOnlyRequiresNeither() {
        let axOnly = PermissionSnapshot(screenRecording: false, accessibility: true, microphone: false, inputMonitoring: false)
        #expect(axOnly.axOnlyReady)
        #expect(!axOnly.visualReady)
        #expect(!axOnly.voiceReady)
        #expect(axOnly.mediaAuthorization.authorizes(mediaRequirement: .axSufficient, requiresMicrophone: false))
        #expect(!axOnly.mediaAuthorization.authorizes(mediaRequirement: .imageRequired, requiresMicrophone: false))
        #expect(!axOnly.mediaAuthorization.authorizes(mediaRequirement: .axSufficient, requiresMicrophone: true))

        let voiceOnly = MediaAuthorization(accessibility: true, screenCapture: false, microphone: true)
        #expect(voiceOnly.authorizes(mediaRequirement: .axSufficient, requiresMicrophone: true))
        #expect(!voiceOnly.authorizes(mediaRequirement: .imageRequired, requiresMicrophone: true))

        let screenOnly = MediaAuthorization(accessibility: true, screenCapture: true, microphone: false)
        #expect(screenOnly.authorizes(mediaRequirement: .imageRequired, requiresMicrophone: false))
        #expect(!screenOnly.authorizes(mediaRequirement: .imageRequired, requiresMicrophone: true))
    }

    @Test func mixedScaleDisplayMoveInvalidatesCaptureWithoutDisplayFallback() async throws {
        let capturer = LiveScreenCapturer()
        let initialBounds = CGRect(x: 100, y: 120, width: 700, height: 500)
        let boundScope = WindowCaptureScope(pid: 42, bundle: bundle, windowID: 404, bounds: initialBounds, display: retinaDisplay)
        let gen1 = await capturer.authorizeScope(boundScope)

        let image = makeTestImage(luma: 180)
        let matchedCandidate = WindowCaptureScope.Candidate(
            pid: 42, bundle: bundle, bounds: initialBounds, layer: 0,
            windowID: 404, display: retinaDisplay, title: "Draft.rtf"
        )
        let initialOutcome = try await capturer.captureIfAuthorized(
            scope: boundScope,
            candidates: [matchedCandidate],
            hasScreenAccess: true,
            imageProvider: { image }
        )
        guard case .captured(let frame1) = initialOutcome else {
            Issue.record("Expected initial capture on retina display")
            return
        }
        #expect(frame1.captureGeneration == gen1)
        #expect(frame1.display == retinaDisplay)

        // Move window onto a mixed-scale secondary display (1.0x vs 2.0x) and ensure zero fallback.
        let movedBounds = CGRect(x: -1600, y: 140, width: 700, height: 500)
        let movedScope = WindowCaptureScope(pid: 42, bundle: bundle, windowID: 404, bounds: movedBounds, display: standardDisplay)
        let movedCandidate = WindowCaptureScope.Candidate(
            pid: 42, bundle: bundle, bounds: movedBounds, layer: 0,
            windowID: 404, display: standardDisplay, title: "Draft.rtf"
        )
        let unrelatedSameDisplay = WindowCaptureScope.Candidate(
            pid: 99, bundle: "com.apple.Notes", bounds: initialBounds, layer: 0,
            windowID: 505, display: retinaDisplay, title: "Notes"
        )

        #expect(boundScope.match([movedCandidate, unrelatedSameDisplay], filter: CapturePrivacyFilter()) == nil)
        #expect(boundScope.invalidationReason(comparedTo: movedScope) == .displayScaleChanged)

        let afterMove = try await capturer.captureIfAuthorized(
            scope: movedScope,
            candidates: [movedCandidate, unrelatedSameDisplay],
            hasScreenAccess: true,
            imageProvider: { image }
        )
        #expect(afterMove == .blocked(.displayScaleChanged))
        #expect(await capturer.generation > gen1)
        #expect(await capturer.activeScope == nil)
    }

    @Test func captureHoldRejectsPreHoldFrameAndAcceptsFreshPostHoldFrame() async throws {
        let capturer = LiveScreenCapturer()
        let bounds = CGRect(x: 80, y: 90, width: 640, height: 480)
        let scope = WindowCaptureScope(pid: 42, bundle: bundle, windowID: 404, bounds: bounds, display: retinaDisplay)
        let preHoldGen = await capturer.authorizeScope(scope)

        let img1 = makeTestImage(luma: 90)
        let candidate = WindowCaptureScope.Candidate(
            pid: 42, bundle: bundle, bounds: bounds, layer: 0,
            windowID: 404, display: retinaDisplay, title: "Draft.rtf"
        )
        let preHoldOutcome = try await capturer.captureIfAuthorized(
            scope: scope, candidates: [candidate], hasScreenAccess: true, imageProvider: { img1 }
        )
        guard case .captured(let preHoldFrame) = preHoldOutcome else {
            Issue.record("Expected pre-hold frame")
            return
        }

        // Hold capture during approval.
        let holdGen = await capturer.beginHold(reason: .captureHeld)
        #expect(holdGen > preHoldGen)
        let duringHold = try await capturer.captureIfAuthorized(
            scope: scope, candidates: [candidate], hasScreenAccess: true, imageProvider: { img1 }
        )
        #expect(duringHold == .blocked(.captureHeld))

        // Clear hold -> generation advances; old frame from preHoldGen or holdGen must be rejected.
        let postHoldGen = await capturer.releaseHold()
        #expect(postHoldGen > holdGen)

        let oldRejected = await capturer.acceptFrame(
            seq: preHoldFrame.seq,
            jpeg: preHoldFrame.jpeg,
            captureGeneration: preHoldFrame.captureGeneration,
            scope: scope
        )
        #expect(oldRejected == .blocked(.staleGeneration))

        let img2 = makeTestImage(luma: 220)
        let freshOutcome = try await capturer.captureIfAuthorized(
            scope: scope, candidates: [candidate], hasScreenAccess: true, imageProvider: { img2 }
        )
        guard case .captured(let freshFrame) = freshOutcome else {
            Issue.record("Expected fresh frame after hold cleared")
            return
        }
        #expect(freshFrame.captureGeneration == postHoldGen)
        #expect(freshFrame.seq != preHoldFrame.seq)
    }

    @Test func secureControlAndRevokedScopeSuppressCaptureAndActions() async throws {
        let capturer = LiveScreenCapturer()
        let bounds = CGRect(x: 40, y: 60, width: 600, height: 420)
        let scope = WindowCaptureScope(pid: 42, bundle: bundle, windowID: 404, bounds: bounds, display: retinaDisplay)
        _ = await capturer.authorizeScope(scope)

        let secureElement = AXElementSnapshot(
            ref: 1, role: "AXTextField", label: "Password", frame: [50, 100, 200, 24],
            enabled: true, focused: true, secure: true, value: "super-secret"
        )
        #expect(secureElement.value == nil)
        #expect(WindowCaptureScope.containsSecureControl(in: [secureElement]))

        let candidate = WindowCaptureScope.Candidate(
            pid: 42, bundle: bundle, bounds: bounds, layer: 0,
            windowID: 404, display: retinaDisplay, title: "Draft.rtf"
        )
        let secureOutcome = try await capturer.captureIfAuthorized(
            scope: scope, candidates: [candidate], elements: [secureElement],
            hasScreenAccess: true, imageProvider: { makeTestImage(luma: 120) }
        )
        #expect(secureOutcome == .blocked(.secureControlDetected))
        #expect(await capturer.activeScope == nil)

        // Re-authorize then revoke scope.
        _ = await capturer.authorizeScope(scope)
        _ = await capturer.invalidate(reason: .scopeRevoked)
        let revokedOutcome = try await capturer.captureIfAuthorized(
            scope: scope, candidates: [candidate], hasScreenAccess: true,
            imageProvider: { makeTestImage(luma: 120) }
        )
        #expect(revokedOutcome == .blocked(.scopeRevoked))
        let binding = await capturer.currentBinding(mediaRequirement: .imageRequired)
        #expect(!binding.isActionable)
        #expect(binding.omissionReason == .scopeRevoked)
    }

    @Test func nativeGrantBindsCaptureGenerationWindowDisplayScaleAndRejectsBlockedVisual() throws {
        // Cross-language HMAC fixture generated by Python PermitIssuer(secret=b"token")
        let visualEnvelope = #"{"type":"action.execute","session":"ss","data":{"action_proof":"343f6944b43e064642f8af3a31c63f4211e6850b2c86ca42f19cae23945b1d02","kind":"focus","element":1,"cmd_id":"c","args":{},"permit":{"session_id":"ss","permit_id":"35d42eea34c5cf9996037358","cmd_id":"c","target_app":"com.apple.TextEdit","issued_at":1990,"expires_at":2005.0,"frame_seq":4,"capture_generation":7,"window_id":404,"display_id":2,"display_scale":2.0,"signature":"b218cd32cb2fbfe453fadae411eb0070b00b94c321f624aaa9a0e51620a4ecae"}}}"#
        guard case .execute(let visualAction) = BrainServerEvent.parse(jsonString: visualEnvelope) else {
            Issue.record("Failed to parse bound visual action")
            return
        }

        var guarder = LocalPermitGuard()
        func authorize(_ action: DesktopAction, binding: CaptureGrantBinding) -> Bool {
            guarder.authorize(action, ownerToken: "token", sessionID: "ss", bundleID: bundle, now: 1995, binding: binding)
        }
        let mismatchedGen = CaptureGrantBinding(
            captureGeneration: 8, windowID: 404, displayID: 2, displayScale: 2.0, mediaRequirement: .imageRequired
        )
        #expect(!authorize(visualAction, binding: mismatchedGen))

        let mixedScaleChanged = CaptureGrantBinding(
            captureGeneration: 7, windowID: 404, displayID: 3, displayScale: 1.0, mediaRequirement: .imageRequired
        )
        #expect(!authorize(visualAction, binding: mixedScaleChanged))

        let heldBinding = CaptureGrantBinding(
            captureGeneration: 7, windowID: 404, displayID: 2, displayScale: 2.0, isHeld: true, mediaRequirement: .imageRequired
        )
        #expect(!authorize(visualAction, binding: heldBinding))

        let revokedBinding = CaptureGrantBinding(
            captureGeneration: 7, windowID: 404, displayID: 2, displayScale: 2.0, isRevoked: true, mediaRequirement: .imageRequired
        )
        #expect(!authorize(visualAction, binding: revokedBinding))

        let secureBinding = CaptureGrantBinding(
            captureGeneration: 7, windowID: 404, displayID: 2, displayScale: 2.0, hasSecureControl: true, mediaRequirement: .imageRequired
        )
        #expect(!authorize(visualAction, binding: secureBinding))

        let validVisualBinding = CaptureGrantBinding(
            captureGeneration: 7, windowID: 404, displayID: 2, displayScale: 2.0, mediaRequirement: .imageRequired
        )
        #expect(authorize(visualAction, binding: validVisualBinding))

        // Authorized AX-only turn (frame_seq == 0) succeeds without image or mic, while blocked visual (frame_seq == 0 with imageRequired) fails.
        let axEnvelope = #"{"type":"action.execute","session":"ss","data":{"action_proof":"547601f491ba318c4e292ed0cb0d5593ba76728a47fe384c80c145b246c36711","kind":"focus","element":1,"cmd_id":"ax1","args":{},"permit":{"session_id":"ss","permit_id":"073f09634b40ed679d35c1ef","cmd_id":"ax1","target_app":"com.apple.TextEdit","issued_at":1990,"expires_at":2005.0,"frame_seq":0,"capture_generation":3,"window_id":404,"display_id":1,"display_scale":1.0,"signature":"06eea20e72b915821deba10e9113931a9e0fee395a1de183885e017df7ff4a5d"}}}"#
        guard case .execute(let axAction) = BrainServerEvent.parse(jsonString: axEnvelope) else {
            Issue.record("Failed to parse bound AX action")
            return
        }
        let blockedVisual = CaptureGrantBinding(
            captureGeneration: 3, windowID: 404, displayID: 1, displayScale: 1.0, mediaRequirement: .imageRequired
        )
        #expect(!authorize(axAction, binding: blockedVisual))

        let intentionalAX = CaptureGrantBinding(
            captureGeneration: 3, windowID: 404, displayID: 1, displayScale: 1.0, mediaRequirement: .axSufficient
        )
        #expect(authorize(axAction, binding: intentionalAX))
    }

    @Test @MainActor func executorHoldRevocationAndMixedScaleInvalidation() async {
        let executor = DesktopActionExecutor(ownerToken: "token")
        let scope1 = WindowCaptureScope(
            pid: 42, bundle: bundle, windowID: 404,
            bounds: CGRect(x: 100, y: 100, width: 640, height: 480),
            display: retinaDisplay
        )
        let g1 = executor.bindObservationScope(scope1, mediaRequirement: .imageRequired)
        #expect(executor.currentCaptureBinding.isActionable)
        #expect(executor.currentCaptureBinding.captureGeneration == g1)

        // Hold during review invalidates actionability.
        let gHold = executor.holdCapture()
        #expect(gHold > g1)
        #expect(!executor.currentCaptureBinding.isActionable)
        #expect(executor.currentCaptureBinding.omissionReason == .captureHeld)

        // Release onto fresh scope.
        let g2 = executor.releaseCaptureHold(freshScope: scope1)
        #expect(g2 > gHold)
        #expect(executor.currentCaptureBinding.isActionable)

        // Mixed-scale display move invalidates bound scope.
        let movedScope = WindowCaptureScope(
            pid: 42, bundle: bundle, windowID: 404,
            bounds: CGRect(x: -1500, y: 100, width: 640, height: 480),
            display: standardDisplay
        )
        #expect(executor.invalidateIfScopeChanged(currentScope: movedScope) == .displayScaleChanged)
        #expect(executor.boundScope == nil)
        #expect(executor.captureGeneration > g2)

        // Revoked scope blocks binding.
        _ = executor.bindObservationScope(scope1, mediaRequirement: .imageRequired)
        _ = executor.revokeCaptureScope()
        #expect(!executor.currentCaptureBinding.isActionable)
        #expect(executor.currentCaptureBinding.omissionReason == .scopeRevoked)
    }

    @Test func deterministicAuditClosureStress100Rounds() async throws {
        let capturer = LiveScreenCapturer()
        let bounds1 = CGRect(x: 50, y: 50, width: 600, height: 400)
        let bounds2 = CGRect(x: -1400, y: 50, width: 600, height: 400)
        let scope1 = WindowCaptureScope(pid: 42, bundle: bundle, windowID: 404, bounds: bounds1, display: retinaDisplay)
        let scope2 = WindowCaptureScope(pid: 42, bundle: bundle, windowID: 404, bounds: bounds2, display: standardDisplay)
        let cand1 = WindowCaptureScope.Candidate(pid: 42, bundle: bundle, bounds: bounds1, layer: 0, windowID: 404, display: retinaDisplay)
        let cand2 = WindowCaptureScope.Candidate(pid: 42, bundle: bundle, bounds: bounds2, layer: 0, windowID: 404, display: standardDisplay)

        for round in 0..<100 {
            let lumaA = UInt8((round * 7 + 20) % 240)
            let lumaB = UInt8((round * 11 + 100) % 240)
            let gen1 = await capturer.authorizeScope(scope1)
            let first = try await capturer.captureIfAuthorized(
                scope: scope1, candidates: [cand1], hasScreenAccess: true, imageProvider: { makeTestImage(luma: lumaA) }
            )
            guard case .captured(let oldFrame) = first else {
                Issue.record("Round \(round): initial capture failed")
                return
            }
            _ = await capturer.beginHold(reason: .captureHeld)
            let genPost = await capturer.releaseHold()
            // Old frame from gen1 must always be rejected.
            #expect(await capturer.acceptFrame(seq: oldFrame.seq, jpeg: oldFrame.jpeg, captureGeneration: gen1, scope: scope1) == .blocked(.staleGeneration))
            // Mixed-scale move must always fail with zero fallback.
            #expect(try await capturer.captureIfAuthorized(scope: scope2, candidates: [cand2], hasScreenAccess: true, imageProvider: { makeTestImage(luma: lumaB) }) == .blocked(.displayScaleChanged))
            // Re-authorize on display 2 succeeds at new generation.
            let gen2 = await capturer.authorizeScope(scope2)
            #expect(gen2 > genPost)
            guard case .captured(let newFrame) = try await capturer.captureIfAuthorized(
                scope: scope2, candidates: [cand2], hasScreenAccess: true, imageProvider: { makeTestImage(luma: lumaB) }
            ) else {
                Issue.record("Round \(round): capture after re-authorization failed")
                return
            }
            #expect(newFrame.captureGeneration == gen2)
        }
    }
}
