import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Volatile task-bound handle lifecycle prototype (fake anchors, synthetic consent)")
@MainActor
struct VolatileTaskHandleRegistryTests {
    private final class FakeClock: @unchecked Sendable {
        private var current: ContinuousClock.Instant = .now
        func now() -> ContinuousClock.Instant { current }
        func advance(by duration: Duration) { current = current.advanced(by: duration) }
    }

    private let taskID = "task-proto-1"
    private let grant = UUID()
    private let browserScopeID = UUID()
    private let slidesScopeID = UUID()
    private let windowBrowser: UInt32 = 1001
    private let windowSlides: UInt32 = 2002
    private let displayMain: UInt32 = 1
    private let rootID = UUID()
    private let containerID = UUID()
    private let chartAnchorID = UUID()
    private let copyAnchorID = UUID()
    private let webAreaID = UUID()
    private let webChildID = UUID()
    private let tabID = UUID()

    private var browserScope: VolatileLiveScope {
        VolatileLiveScope(
            appID: "com.apple.Safari",
            windowID: windowBrowser,
            taskID: taskID,
            scopeID: browserScopeID,
            displayID: displayMain,
            provider: "openai:gpt-5"
        )
    }

    private var slidesScope: VolatileLiveScope {
        VolatileLiveScope(
            appID: "com.apple.iWork.Keynote",
            windowID: windowSlides,
            taskID: taskID,
            scopeID: slidesScopeID,
            displayID: displayMain,
            provider: "openai:gpt-5"
        )
    }

    private func fullConsent(
        company: SharingCompany? = .openai,
        text: Bool = true,
        pictures: Bool = false,
        requiresPictures: Bool = false,
        axTrusted: Bool = true,
        appAllowed: Bool = true,
        excluded: Bool = false,
        secure: Bool = false
    ) -> VolatileConsentSnapshot {
        var choices = SharingChoices()
        if let company {
            if text { choices.set(.text, company, true) }
            if pictures { choices.set(.pictures, company, true) }
        }
        return VolatileConsentSnapshot(
            axTrusted: axTrusted,
            appAllowedByPolicy: appAllowed,
            excludedBundle: excluded,
            privateOrSecureWindow: secure,
            sharingCompany: company,
            sharingChoices: choices,
            requiresPictures: requiresPictures
        )
    }

    private func nativeAnchor(
        id: UUID? = nil,
        bundle: String = "com.apple.Safari",
        windowID: UInt32 = 1001,
        displayID: UInt32 = 1,
        documentID: String = "doc-1",
        label: String = "Chart",
        ancestry: [UUID]? = nil,
        kind: VolatileFakeAnchor.Kind = .nativeAX,
        enabled: Bool = true,
        sensitive: Bool = false,
        ambiguous: Bool = false,
        lookAlike: Bool = false
    ) -> VolatileFakeAnchor {
        VolatileFakeAnchor(
            kind: kind,
            anchorID: id ?? chartAnchorID,
            pid: 501,
            bundle: bundle,
            windowID: windowID,
            displayID: displayID,
            documentID: documentID,
            ancestryIDs: ancestry ?? [rootID, containerID],
            role: "AXButton",
            label: label,
            enabled: enabled,
            sensitive: sensitive,
            ambiguous: ambiguous,
            lookAlikeConflict: lookAlike
        )
    }

    private func webPath(
        origin: String = "https://example.com",
        childID: UUID? = nil,
        tabSelected: Bool = true,
        loaded: Bool = true,
        busy: Bool = false,
        hidden: Bool = false
    ) -> VolatileFakeWebFramePath {
        VolatileFakeWebFramePath(
            areaChainIDs: [webAreaID],
            origins: [origin],
            layerURLs: [origin + "/chart"],
            bounds: [CGRect(x: 0, y: 0, width: 800, height: 600)],
            childRootIDs: [childID ?? webChildID],
            tabSelections: [tabID: tabSelected],
            loaded: loaded,
            busy: busy,
            hidden: hidden
        )
    }

    @Test func missingIdentityAndAXOnlyIncompleteScopesFailClosed() async {
        // AX-only scope missing windowID or displayID cannot initialize a registry.
        let noWindow = VolatileLiveScope(
            appID: "com.apple.Safari", windowID: nil, taskID: taskID,
            scopeID: browserScopeID, displayID: displayMain, provider: "openai:gpt-5"
        )
        let noDisplay = VolatileLiveScope(
            appID: "com.apple.Safari", windowID: windowBrowser, taskID: taskID,
            scopeID: browserScopeID, displayID: nil, provider: "openai:gpt-5"
        )
        let noProvider = VolatileLiveScope(
            appID: "com.apple.Safari", windowID: windowBrowser, taskID: taskID,
            scopeID: browserScopeID, displayID: displayMain, provider: " "
        )
        #expect(VolatileTaskHandleRegistry(scope: noWindow, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart") == nil)
        #expect(VolatileTaskHandleRegistry(scope: noDisplay, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart") == nil)
        #expect(VolatileTaskHandleRegistry(scope: noProvider, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart") == nil)

        // Switching to an AX-only scope missing displayID purges immediately.
        let reg = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        let anchor = nativeAnchor()
        let consent = fullConsent()
        let issued = await reg.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }
        #expect(issued.value != nil)
        #expect(reg.switchSurface(to: noDisplay, grant: grant, correctionEpoch: 0) == .missingWindowOrDisplayID)
        #expect(reg.isPurged)
        #expect(reg.entryCount == 0)

        // Motion tuple requirement (#299 delta) fails closed when capture/layout metadata is absent.
        let reg2 = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        let motionMissing = await reg2.issue(cmdID: "chart", anchor: anchor, requireMotionTuple: true) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }
        #expect(motionMissing.failureReason == .missingCaptureOrLayoutTupleForMotion)
    }

    @Test func sharingChoicesGranularityAndConsentRevocationFailClosed() async {
        let anchor = nativeAnchor()
        let noCompanyConsent = fullConsent(company: nil)
        let picsDeniedConsent = fullConsent(text: true, pictures: false, requiresPictures: true)
        let secureConsent = fullConsent(secure: true)
        // Unknown/local route (SharingCompany == nil) fails closed.
        let regUnknown = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        let unknownRes = await regUnknown.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: noCompanyConsent)
        }
        #expect(unknownRes.failureReason == .missingProviderRoute)
        #expect(regUnknown.isPurged)

        // Text allowed but pictures required and denied -> providerConsentDenied.
        let regPics = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        let picsRes = await regPics.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(
                observedSource: req.source, observedActiveScope: req.context.scope,
                observedAnchor: anchor,
                consent: picsDeniedConsent
            )
        }
        #expect(picsRes.failureReason == .providerConsentDenied)
        #expect(regPics.isPurged)

        // Secure/excluded window fails closed.
        let regSecure = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        let secureRes = await regSecure.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(
                observedSource: req.source, observedActiveScope: req.context.scope,
                observedAnchor: anchor,
                consent: secureConsent
            )
        }
        #expect(secureRes.failureReason == .excludedOrSecureContent)
        #expect(regSecure.isPurged)
    }

    @Test func scopeGrantChangesAndUnsupportedBackgroundCrossAppSource() async {
        let chartAnchor = nativeAnchor(id: chartAnchorID, label: "Chart")
        let browser = browserScope
        let slides = slidesScope
        let consent = fullConsent()
        let reg = VolatileTaskHandleRegistry(
            scope: browser, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart to slides",
            verifiedResults: ["chart": 1, "paste": 1]
        )!
        let chartIssued = await reg.issue(cmdID: "chart", anchor: chartAnchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }
        let chartHandle = try! #require(chartIssued.value)

        // Rotating surface scopeID under SAME grant/taskID/provider preserves lineage (conflict #1).
        #expect(reg.switchSurface(to: slides, grant: grant, correctionEpoch: 0) == nil)
        #expect(reg.entryCount == 1)

        // When source is readable across both scopes, resolve succeeds with exact issued handle.
        let crossOK = await reg.resolve(cmdID: "chart") { req in
            #expect(req.source == browser)
            #expect(req.context.scope == slides)
            return VolatileAnchorObservation(
                sourceReadable: true,
                observedSource: req.source,
                observedActiveScope: req.context.scope,
                observedAnchor: chartAnchor,
                consent: consent
            )
        }
        #expect(crossOK.value == chartHandle)

        // When background cross-app AX source is unreadable, fail closed with explicit unsupported reason.
        let crossUnsupported = await reg.resolve(cmdID: "chart") { req in
            VolatileAnchorObservation(
                sourceReadable: false,
                observedSource: req.source,
                observedActiveScope: req.context.scope,
                observedAnchor: chartAnchor,
                consent: consent
            )
        }
        #expect(crossUnsupported.failureReason == .unsupportedBackgroundCrossAppSource)
        #expect(reg.isPurged)

        // Grant change purges immediately.
        let regGrant = VolatileTaskHandleRegistry(
            scope: browser, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        _ = await regGrant.issue(cmdID: "chart", anchor: chartAnchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }
        #expect(regGrant.switchSurface(to: slides, grant: UUID(), correctionEpoch: 0) == .grantChanged)
        #expect(regGrant.isPurged)

        // Provider change purges immediately.
        let regProv = VolatileTaskHandleRegistry(
            scope: browser, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        _ = await regProv.issue(cmdID: "chart", anchor: chartAnchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }
        let otherProvider = VolatileLiveScope(
            appID: slides.appID, windowID: slides.windowID, taskID: taskID,
            scopeID: slidesScopeID, displayID: displayMain, provider: "anthropic:claude"
        )
        #expect(regProv.switchSurface(to: otherProvider, grant: grant, correctionEpoch: 0) == .authorityRevokedOrStopped)
        #expect(regProv.isPurged)
    }

    @Test func webFrameReloadOriginChildAndTabDriftFailClosed() async {
        let initialPath = webPath(origin: "https://example.com", childID: webChildID, tabSelected: true)
        let webAnchor = nativeAnchor(kind: .webControl(initialPath))
        let consent = fullConsent()

        let driftedPaths: [VolatileFakeWebFramePath] = [
            webPath(origin: "https://evil.example", childID: webChildID, tabSelected: true),
            webPath(origin: "https://example.com", childID: UUID(), tabSelected: true), // reload replaced child root
            webPath(origin: "https://example.com", childID: webChildID, tabSelected: false),
            webPath(origin: "https://example.com", childID: webChildID, tabSelected: true, loaded: false),
            webPath(origin: "https://example.com", childID: webChildID, tabSelected: true, busy: true),
            webPath(origin: "https://example.com", childID: webChildID, tabSelected: true, hidden: true)
        ]

        for badPath in driftedPaths {
            let reg = VolatileTaskHandleRegistry(
                scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Click export",
                verifiedResults: ["export": 1]
            )!
            let issued = await reg.issue(cmdID: "export", anchor: webAnchor) { req in
                VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: webAnchor, consent: consent)
            }
            #expect(issued.value != nil)

            let driftedAnchor = nativeAnchor(kind: .webControl(badPath))
            let resolved = await reg.resolve(cmdID: "export") { req in
                VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: driftedAnchor, consent: consent)
            }
            #expect(resolved.failureReason == .webFrameReloadOrDrift)
            #expect(reg.isPurged)
        }
    }

    @Test func ambiguityLookAlikeAncestryAndSensitiveReplacementFailClosed() async {
        let anchor = nativeAnchor()
        let consent = fullConsent()
        let cases: [(VolatileFakeAnchor, Int, VolatileHandleFailureReason)] = [
            (nativeAnchor(ambiguous: true), 1, .ambiguousOrLookAlike),
            (nativeAnchor(lookAlike: true), 1, .ambiguousOrLookAlike),
            (nativeAnchor(), 2, .ambiguousOrLookAlike),
            (nativeAnchor(ancestry: [rootID, UUID()]), 1, .ancestryMismatch),
            (nativeAnchor(sensitive: true), 1, .excludedOrSecureContent),
            (nativeAnchor(enabled: false), 1, .anchorMissingOrMismatched),
            (nativeAnchor(id: UUID()), 1, .anchorMissingOrMismatched) // CFEqual/ID drift
        ]

        for (badAnchor, count, expectedReason) in cases {
            let reg = VolatileTaskHandleRegistry(
                scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
                verifiedResults: ["chart": 1]
            )!
            let issued = await reg.issue(cmdID: "chart", anchor: anchor) { req in
                VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
            }
            #expect(issued.value != nil)

            let resolved = await reg.resolve(cmdID: "chart") { req in
                VolatileAnchorObservation(
                    observedSource: req.source,
                    observedActiveScope: req.context.scope,
                    observedAnchor: badAnchor,
                    siblingMatchCount: count,
                    consent: consent
                )
            }
            #expect(resolved.failureReason == expectedReason)
            #expect(reg.isPurged)
        }
    }

    @Test func waitOneUseTokenFenceExpiryAndOrdinaryReviseReground() async {
        let clock = FakeClock()
        let chartAnchor = nativeAnchor(id: chartAnchorID, label: "Chart")
        let copyAnchor = nativeAnchor(id: copyAnchorID, label: "Copy")
        let consent = fullConsent()
        let reg = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1, "copy": 1], receipts: ["chart": 1, "copy": 2],
            ttl: .seconds(120),
            now: { clock.now() }
        )!
        let chartHandle = try! #require(await reg.issue(cmdID: "chart", anchor: chartAnchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }.value)
        _ = try! #require(await reg.issue(cmdID: "copy", parent: "chart", anchor: copyAnchor) { req in
            let observed = req.cmdID == "chart" ? chartAnchor : copyAnchor
            return VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: observed, consent: consent)
        }.value)

        // Wait retires approvals with independent approvalEpoch, preserves entries, blocks resolve.
        let initialApprovalEpoch = reg.currentContext.approvalEpoch
        let waitToken = try! #require(reg.beginWait())
        #expect(reg.currentContext.approvalEpoch == initialApprovalEpoch + 1)
        #expect(reg.currentContext.planRevision == 1)
        #expect(reg.entryCount == 2)
        let whilePaused = await reg.resolve(cmdID: "chart") { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }
        #expect(whilePaused.failureReason == .paused)

        // Wrong Wait token rejected.
        #expect(reg.continueFromWait(token: UUID()) == .invalidOrReusedWaitToken)
        #expect(reg.currentContext.paused)

        // Fenced unresolved write blocks Continue even with valid Wait token.
        reg.setFenced(true)
        #expect(reg.continueFromWait(token: waitToken) == .fencedUnresolvedWrite)
        let replacement = try! #require(reg.currentContext.activeWaitToken)
        #expect(replacement != waitToken)
        #expect(reg.continueFromWait(token: waitToken) == .fencedUnresolvedWrite)
        #expect(reg.currentContext.activeWaitToken == replacement)
        reg.setFenced(false)
        #expect(reg.currentContext.paused) // Clearing fence never auto-resumes.

        // Valid one-use token resumes; reusing it fails closed.
        #expect(reg.continueFromWait(token: waitToken) == .invalidOrReusedWaitToken)
        #expect(reg.continueFromWait(token: replacement) == nil)
        #expect(reg.continueFromWait(token: replacement) == .invalidOrReusedWaitToken)

        // Ordinary revise() keeps dormant lineage until root-to-leaf reground.
        #expect(reg.updatePlan(revision: 2, goal: "Copy chart", verifiedResults: ["chart": 1, "copy": 1], receipts: ["chart": 1, "copy": 2]) == nil)
        let dormant = await reg.resolve(cmdID: "chart") { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }
        #expect(dormant.failureReason == .notGroundedForRevision)

        // Leaf cannot reground before root.
        let leafFirst = await reg.reground(cmdID: "copy") { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: copyAnchor, consent: consent)
        }
        #expect(leafFirst.failureReason == .parentMissingOrNotGrounded)

        // Root then leaf reground succeeds; original: true returns root handle.
        #expect((await reg.reground(cmdID: "chart") { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }).value == chartHandle)
        #expect((await reg.reground(cmdID: "copy") { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: copyAnchor, consent: consent)
        }).value != nil)
        let orig = await reg.resolve(cmdID: "copy", original: true) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: chartAnchor, consent: consent)
        }
        #expect(orig.value == chartHandle)

        // TTL keeps running during Wait and expires at 120s without renewal.
        let waitToken2 = try! #require(reg.beginWait())
        clock.advance(by: .seconds(120))
        #expect(reg.continueFromWait(token: waitToken2) == .expired)
        #expect(reg.isPurged)
    }

    @Test func staleAsyncValidationGoalChangeCorrectionStopAndStaleAdvice() async {
        let anchor = nativeAnchor()
        let consent = fullConsent()
        let deniedAppConsent = fullConsent(appAllowed: false)
        let slides = slidesScope
        let activeGrant = grant
        let reg = VolatileTaskHandleRegistry(
            scope: browserScope, grant: activeGrant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        _ = try! #require(await reg.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }.value)

        // STALE advice leaves active run and handles untouched.
        reg.applyStaleAdvice()
        #expect(!reg.isPurged && reg.entryCount == 1)

        // Positive async reply arriving after a goal change during await MUST be discarded and purged.
        let goalChangeDuringAwait = await reg.resolve(cmdID: "chart") { req in
            await MainActor.run {
                _ = reg.updatePlan(revision: 2, goal: "Different chart", verifiedResults: ["chart": 1])
            }
            return VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }
        #expect(goalChangeDuringAwait.failureReason == .staleValidationDiscarded)
        #expect(reg.isPurged)

        // Stale async failure after a newer surface switch does NOT purge the newer context.
        struct SyntheticFailure: Error {}
        let regStaleErr = VolatileTaskHandleRegistry(
            scope: browserScope, grant: activeGrant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        _ = try! #require(await regStaleErr.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }.value)
        let staleThrow = await regStaleErr.resolve(cmdID: "chart") { _ in
            await MainActor.run {
                _ = regStaleErr.switchSurface(to: slides, grant: activeGrant, correctionEpoch: 0)
            }
            throw SyntheticFailure()
        }
        #expect(staleThrow.failureReason == .staleValidationDiscarded)
        #expect(!regStaleErr.isPurged) // Newer slides surface stays intact.
        #expect(regStaleErr.entryCount == 1)

        // Same-goal correction still purges and bumps BOTH correctionEpoch and approvalEpoch.
        let priorCorrectionEpoch = regStaleErr.currentContext.correctionEpoch
        let priorApprovalEpoch = regStaleErr.currentContext.approvalEpoch
        regStaleErr.applyCorrection(newRevision: 1, newGoal: "Copy chart")
        #expect(regStaleErr.isPurged)
        #expect(regStaleErr.entryCount == 0)
        #expect(regStaleErr.currentContext.correctionEpoch == priorCorrectionEpoch + 1)
        #expect(regStaleErr.currentContext.approvalEpoch == priorApprovalEpoch + 1)

        // Stop is terminal and rejects subsequent operations.
        let regStop = VolatileTaskHandleRegistry(
            scope: browserScope, grant: activeGrant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        regStop.stop()
        #expect(regStop.isPurged)
        #expect(regStop.beginWait() == nil)
        let afterStop = await regStop.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }
        #expect(afterStop.failureReason == .authorityRevokedOrStopped)

        // Denied reground purges retained lineage (A3 dc51e56c).
        let regDeniedReground = VolatileTaskHandleRegistry(
            scope: browserScope, grant: activeGrant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        _ = try! #require(await regDeniedReground.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }.value)
        #expect(regDeniedReground.updatePlan(revision: 2, goal: "Copy chart", verifiedResults: ["chart": 1]) == nil)
        let denied = await regDeniedReground.reground(cmdID: "chart") { req in
            VolatileAnchorObservation(
                observedSource: req.source, observedActiveScope: req.context.scope,
                observedAnchor: anchor, consent: deniedAppConsent
            )
        }
        #expect(denied.failureReason == .appPermissionDenied)
        #expect(regDeniedReground.isPurged)
    }

    @Test func goalChangeWithoutEpochOrRevisionBumpPurgesAndDiscards() async {
        let anchor = nativeAnchor()
        let consent = fullConsent()
        let reg = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0, planRevision: 1, goal: "Copy chart",
            verifiedResults: ["chart": 1]
        )!
        _ = try! #require(await reg.issue(cmdID: "chart", anchor: anchor) { req in
            VolatileAnchorObservation(observedSource: req.source, observedActiveScope: req.context.scope, observedAnchor: anchor, consent: consent)
        }.value)
        // Same revision 1, different goal -> purges immediately.
        #expect(reg.updatePlan(revision: 1, goal: "Copy table", verifiedResults: ["chart": 1]) == .goalChanged)
        #expect(reg.isPurged)
        #expect(reg.entryCount == 0)
    }
}

extension VolatileTaskHandleRegistryTests {
    private func registry(receipts: [String: UInt64] = [:]) -> VolatileTaskHandleRegistry {
        VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 3, approvalEpoch: 8,
            planRevision: 1, goal: "Copy chart", verifiedResults: ["chart": 1, "copy": 1],
            receipts: receipts
        )!
    }

    private func reading(
        _ anchor: VolatileFakeAnchor, consent: VolatileConsentSnapshot? = nil
    ) -> VolatileTaskHandleRegistry.FakeAnchorResolver {
        let permission = consent ?? fullConsent()
        return { req in
            VolatileAnchorObservation(
                observedSource: req.source, observedActiveScope: req.context.scope,
                observedAnchor: anchor, consent: permission,
                captureGeneration: req.expectedCaptureGeneration, layoutRevision: req.expectedLayoutRevision
            )
        }
    }

    @Test func successorUsesOwnerEpochsAndRejectsInvalidGrantOrLifetime() {
        let old = registry()
        old.applyCorrection(newRevision: 2, newGoal: "Copy chart")
        let owner = old.currentContext
        let successor = VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: owner.correctionEpoch,
            approvalEpoch: owner.approvalEpoch, planRevision: 2, goal: "Copy chart"
        )!
        #expect(successor.currentContext.approvalEpoch == 9)
        #expect(successor.currentContext.correctionEpoch == 4)
        #expect(successor.switchSurface(to: slidesScope, grant: grant, correctionEpoch: 3) == .correctionEpochChanged)
        let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        for (candidate, ttl) in [(zero, Duration.seconds(120)), (grant, .seconds(120) + .nanoseconds(1))] {
            #expect(VolatileTaskHandleRegistry(
                scope: browserScope, grant: candidate, correctionEpoch: 0, approvalEpoch: 0,
                planRevision: 1, goal: "Copy chart", ttl: ttl
            ) == nil)
        }
    }

    @Test func consentSourceAndObservedKindMustMatch() async {
        let a = nativeAnchor()
        let wrong = reading(a, consent: fullConsent(company: .anthropic))
        let denied = await registry().issue(cmdID: "chart", anchor: a, resolve: wrong)
        #expect(denied.failureReason == .providerConsentDenied)
        #expect(denied.evidence?.providerConsent == false)
        for bad in [nativeAnchor(bundle: "other"), nativeAnchor(windowID: 42),
                    nativeAnchor(displayID: 2), nativeAnchor(documentID: "  ")] {
            let result = await registry().issue(cmdID: "chart", anchor: bad, resolve: reading(bad))
            #expect(result.failureReason == .anchorMissingOrMismatched)
        }
        for kind: VolatileFakeAnchor.Kind in [.backgroundCrossAppUnsupported, .webControl(webPath())] {
            let r = registry()
            let issued = await r.issue(cmdID: "chart", anchor: a, resolve: reading(a))
            #expect(issued.value != nil)
            let changed = await r.resolve(cmdID: "chart", resolve: reading(nativeAnchor(kind: kind)))
            #expect(changed.value == nil && r.isPurged)
        }
    }

    @Test func copyNeedsDistinctIdentityAndOrderedImmutableReceipts() async {
        let a = nativeAnchor(), b = nativeAnchor(id: copyAnchorID)
        for receipts: [String: UInt64] in [[:], ["chart": 2], ["chart": 2, "copy": 1], ["chart": 2, "copy": 2], ["chart": 2, "copy": 3]] {
            let r = registry(receipts: receipts)
            let issued = await r.issue(cmdID: "chart", anchor: a, resolve: reading(a))
            #expect(issued.value != nil)
            let copy = receipts["copy"] == 3 ? a : b
            let result = await r.issue(cmdID: "copy", parent: "chart", anchor: copy, resolve: reading(a))
            let expected: VolatileHandleFailureReason = copy == a ? .duplicateCommandOrHandle : .resultMissingOrRevisionMismatch
            #expect(result.failureReason == expected)
            #expect(r.updatePlan(revision: 2, goal: "Copy chart", verifiedResults: ["chart": 1],
                                 receipts: ["chart": 7]) == .resultMissingOrRevisionMismatch)
            #expect(r.isPurged)
        }
    }

    private func copyRegistry() -> VolatileTaskHandleRegistry {
        VolatileTaskHandleRegistry(
            scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0,
            planRevision: 1, goal: "Copy chart", verifiedResults: ["a": 1, "b": 1, "c": 1],
            receipts: ["a": 1, "b": 2, "c": 3]
        )!
    }

    @Test func copyCannotReuseGrandparentBeforeValidation() async {
        let registry = copyRegistry()
        let a = nativeAnchor(), b = nativeAnchor(id: copyAnchorID), c = nativeAnchor(id: UUID())
        let anchors = ["a": a, "b": b, "c": c]
        let consent = fullConsent()
        let read: VolatileTaskHandleRegistry.FakeAnchorResolver = { request in
            .init(observedSource: request.source, observedActiveScope: request.context.scope,
                  observedAnchor: anchors[request.cmdID], consent: consent)
        }
        let root = await registry.issue(cmdID: "a", anchor: a, resolve: read)
        #expect(root.value != nil)
        let child = await registry.issue(cmdID: "b", parent: "a", anchor: b, resolve: read)
        #expect(child.value != nil)
        let duplicate = await registry.issue(cmdID: "c", parent: "b", anchor: a) { _ in
            Issue.record("A duplicate copy must be rejected before either resolver call")
            return nil
        }
        #expect(duplicate.failureReason == .duplicateCommandOrHandle)
        let distinct = await registry.issue(cmdID: "c", parent: "b", anchor: c, resolve: read)
        #expect(distinct.value != nil && registry.entryCount == 3)
        let original = await registry.resolve(cmdID: "c", original: true, resolve: read)
        #expect(original.value == root.value)
    }

    @Test func copyRechecksIdentityAfterConcurrentInsertion() async {
        let a = nativeAnchor(), b = nativeAnchor(id: copyAnchorID)
        let consent = fullConsent()
        for sameObject in [true, false] {
            let registry = copyRegistry()
            let c = sameObject ? b : nativeAnchor(id: UUID())
            let anchors = ["a": a, "b": b, "c": c]
            let read: VolatileTaskHandleRegistry.FakeAnchorResolver = { request in
                .init(observedSource: request.source, observedActiveScope: request.context.scope,
                      observedAnchor: anchors[request.cmdID], consent: consent)
            }
            let root = await registry.issue(cmdID: "a", anchor: a, resolve: read)
            #expect(root.value != nil)
            let pending = await registry.issue(cmdID: "b", parent: "a", anchor: b) { request in
                // Finish the competing copy after both prechecks, before b can commit.
                if request.cmdID == "b" {
                    let competing = await registry.issue(cmdID: "c", parent: "a", anchor: c, resolve: read)
                    #expect(competing.value != nil)
                }
                return try await read(request)
            }
            #expect(pending.failureReason == (sameObject ? .duplicateCommandOrHandle : nil))
            #expect(registry.entryCount == (sameObject ? 2 : 3))
            #expect(!registry.isPurged)
        }
    }

    @Test func overlappingIssuancePreservesWinnerUnlessConsentIsDenied() async {
        struct TransportError: Error {}
        enum Reply { case transport, empty, cancelled, success, permissionDenied, consentDenied }
        let a = nativeAnchor(), b = nativeAnchor(id: copyAnchorID)
        let allowed = fullConsent()
        for (parent, suspended) in [(nil as String?, "b"), ("a", "a"), ("a", "b")] {
            for reply: Reply in [.transport, .empty, .cancelled, .success, .permissionDenied, .consentDenied] {
                let registry = copyRegistry()
                let consent = fullConsent(text: reply != .consentDenied, appAllowed: reply != .permissionDenied)
                let read: VolatileTaskHandleRegistry.FakeAnchorResolver = { request in
                    .init(observedSource: request.source, observedActiveScope: request.context.scope,
                          observedAnchor: request.cmdID == "a" ? a : b, consent: allowed)
                }
                let original = await registry.issue(cmdID: "a", anchor: a, resolve: read)
                #expect(original.value != nil)
                let loser = await registry.issue(cmdID: "b", parent: parent, anchor: b) { request in
                    guard request.cmdID == suspended else { return try await read(request) }
                    // Commit the other call before this resolver returns.
                    let winner = await registry.issue(cmdID: "b", parent: parent, anchor: b, resolve: read)
                    #expect(winner.value != nil)
                    switch reply {
                    case .transport: throw TransportError()
                    case .empty: return nil
                    case .cancelled: throw CancellationError()
                    case .success: return try await read(request)
                    case .permissionDenied, .consentDenied:
                        return .init(observedSource: request.source, observedActiveScope: request.context.scope,
                                     observedAnchor: request.cmdID == "a" ? a : b, consent: consent)
                    }
                }
                #expect(loser.value == nil)
                if reply == .permissionDenied || reply == .consentDenied {
                    #expect(registry.isPurged)
                    #expect(loser.failureReason == (reply == .permissionDenied ? .appPermissionDenied : .providerConsentDenied))
                } else {
                    #expect(registry.entryCount == 2)
                    #expect(await registry.resolve(cmdID: "a", resolve: read).value == original.value)
                    #expect(await registry.resolve(cmdID: "b", resolve: read).value != nil)
                }
            }
        }
    }

    @Test func supersededCandidateCannotPurgeDifferentWinner() async {
        let root = nativeAnchor(), candidate = nativeAnchor(id: UUID()), winner = nativeAnchor(id: copyAnchorID)
        let allowed = fullConsent()
        let sensitive = nativeAnchor(id: candidate.anchorID, sensitive: true)
        let mismatched = nativeAnchor(id: UUID())
        for (parent, suspended) in [(nil as String?, "b"), ("a", "a"), ("a", "b")] {
            for stale in [nil, mismatched, sensitive] {
                let registry = copyRegistry()
                let read: VolatileTaskHandleRegistry.FakeAnchorResolver = { request in
                    .init(observedSource: request.source, observedActiveScope: request.context.scope,
                          observedAnchor: request.cmdID == "a" ? root : winner, consent: allowed)
                }
                let original = await registry.issue(cmdID: "a", anchor: root, resolve: read)
                let loser = await registry.issue(cmdID: "b", parent: parent, anchor: candidate) { request in
                    guard request.cmdID == suspended else { return try await read(request) }
                    let committed = await registry.issue(cmdID: "b", parent: parent, anchor: winner, resolve: read)
                    #expect(committed.value != nil)
                    return .init(observedSource: request.source, observedActiveScope: request.context.scope,
                                 observedAnchor: stale, consent: allowed)
                }
                if stale?.sensitive == true {
                    #expect(registry.isPurged && loser.failureReason == .excludedOrSecureContent)
                } else {
                    #expect(loser.value == nil && !registry.isPurged)
                    #expect(await registry.resolve(cmdID: "a", resolve: read).value == original.value)
                    #expect(await registry.resolve(cmdID: "b", resolve: read).value != nil)
                }
            }
        }
        for stale in [nil, mismatched] {
            let registry = copyRegistry()
            let current = await registry.issue(cmdID: "b", anchor: candidate) { request in
                .init(observedSource: request.source, observedActiveScope: request.context.scope,
                      observedAnchor: stale, consent: allowed)
            }
            #expect(current.failureReason == .anchorMissingOrMismatched && registry.isPurged)
        }
    }

    @Test func currentIssueFailurePurgesAndCancellationAllowsRetry() async {
        struct TransportError: Error {}
        let anchor = nativeAnchor()
        for empty in [true, false] {
            let registry = copyRegistry()
            let failed = await registry.issue(cmdID: "a", anchor: anchor) { _ in
                if empty { return nil }
                throw TransportError()
            }
            #expect(failed.value == nil && registry.isPurged)
        }
        let registry = copyRegistry()
        let cancelled = await registry.issue(cmdID: "a", anchor: anchor) { _ in throw CancellationError() }
        #expect(cancelled.value == nil && !registry.isPurged)
        #expect(await registry.issue(cmdID: "a", anchor: anchor, resolve: reading(anchor)).value != nil)
    }

    @Test func motionRequiresCompleteBoundTuple() async {
        let a = nativeAnchor()
        let r = registry()
        for (gen, rev) in [(UInt64?(1), UInt64?.none), (nil, 2)] {
            let partial = await r.issue(cmdID: "chart", anchor: a, captureGeneration: gen,
                                        layoutRevision: rev, resolve: reading(a))
            #expect(partial.failureReason == .missingCaptureOrLayoutTupleForMotion)
        }
        let plain = await r.issue(cmdID: "chart", anchor: a, resolve: reading(a))
        #expect(plain.evidence?.motionEligible == false)
        let denied = await r.resolve(cmdID: "chart", requireMotionTuple: true, resolve: reading(a))
        #expect(denied.failureReason == .missingCaptureOrLayoutTupleForMotion)
        let bound = await r.issue(cmdID: "copy", anchor: nativeAnchor(id: copyAnchorID),
                                  captureGeneration: 2, layoutRevision: 3, resolve: reading(nativeAnchor(id: copyAnchorID)))
        #expect(bound.evidence?.motionEligible == true)
    }

    @Test func cancelledValidationCannotReturnOrPurgeHandles() async {
        let r = registry(), a = nativeAnchor()
        let read = reading(a)
        let issued = await r.issue(cmdID: "chart", anchor: a, resolve: read)
        #expect(issued.value != nil)
        let thrown = await r.resolve(cmdID: "chart") { _ in throw CancellationError() }
        #expect(thrown.failureReason == .staleValidationDiscarded)
        let cancelled = await Task {
            await r.resolve(cmdID: "chart") { request in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await read(request)
            }
        }.value
        #expect(cancelled.failureReason == .staleValidationDiscarded)
        let retry = await r.resolve(cmdID: "chart", resolve: read)
        #expect(retry.value == issued.value && !r.isPurged)
    }
}

extension VolatileTaskHandleRegistryTests {
    @Test func sameOriginNavigationRequiresExactURLAtEveryLayer() async {
        let areas = [webAreaID, UUID()]
        let roots = [webChildID, UUID()]
        let origin = "https://example.com"
        let initial = [origin + "/chart", origin + "/café?view=1#data"]
        func anchor(_ urls: [String]) -> VolatileFakeAnchor {
            let path = VolatileFakeWebFramePath(
                areaChainIDs: areas, origins: [origin, origin], layerURLs: urls,
                bounds: Array(repeating: CGRect(x: 0, y: 0, width: 800, height: 600), count: 2),
                childRootIDs: roots, tabSelections: [tabID: true]
            )
            return nativeAnchor(kind: .webControl(path))
        }
        for urls in [[initial[0]], [initial[0], ""], [origin + "/other", initial[1]], [initial[0], origin + "/other"],
                     [initial[0], origin + "/café?view=2#data"], [initial[0], origin + "/café?view=1#other"],
                     [initial[0], origin + "/cafe\u{301}?view=1#data"]] {
            let r = registry()
            let original = anchor(initial)
            let issued = await r.issue(cmdID: "chart", anchor: original, resolve: reading(original))
            #expect(issued.value != nil)
            let same = await r.resolve(cmdID: "chart", resolve: reading(anchor(initial)))
            #expect(same.value == issued.value)
            let changed = await r.resolve(cmdID: "chart", resolve: reading(anchor(urls)))
            #expect(changed.failureReason == .webFrameReloadOrDrift)
            #expect(r.isPurged)
        }
    }

    @Test func resolverExpiryPurgesImmediatelyAndPreservesStopAndNewContext() async {
        enum Reply: CaseIterable, Sendable { case before, boundary, after, failure, cancelled, stop, switched }
        struct Failed: Error {}
        let a = nativeAnchor(), read = reading(a), slides = slidesScope, ownerGrant = grant
        for reply in Reply.allCases {
            let clock = FakeClock()
            let r = VolatileTaskHandleRegistry(
                scope: browserScope, grant: grant, correctionEpoch: 0, approvalEpoch: 0,
                planRevision: 1, goal: "chart", verifiedResults: ["chart": 1],
                receipts: ["chart": 1], now: { clock.now() }
            )!
            let issued = await r.issue(cmdID: "chart", anchor: a, resolve: read)
            #expect(issued.value != nil)
            clock.advance(by: .seconds(120) - .nanoseconds(1))
            let result = await r.resolve(cmdID: "chart") { request in
                if reply == .switched {
                    _ = await r.switchSurface(to: slides, grant: ownerGrant, correctionEpoch: 0)
                } else if reply == .stop {
                    await r.stop()
                }
                if reply != .before && reply != .switched {
                    clock.advance(by: .nanoseconds(reply == .after ? 2 : 1))
                }
                if reply == .failure { throw Failed() }
                if reply == .cancelled { throw CancellationError() }
                return try await read(request)
            }
            switch reply {
            case .before:
                #expect(result.value == issued.value && !r.isPurged)
            case .stop:
                #expect(result.value == nil && r.lastFailureReason == .authorityRevokedOrStopped)
            case .switched:
                #expect(result.failureReason == .staleValidationDiscarded)
                #expect(!r.isPurged && r.entryCount == 1 && r.currentContext.scope == slides)
            default:
                #expect(result.failureReason == .expired)
                #expect(r.lastFailureReason == .expired && r.isPurged && r.entryCount == 0)
            }
        }
    }
}
