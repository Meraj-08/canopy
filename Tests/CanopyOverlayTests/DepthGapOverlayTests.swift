import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import CanopyOverlay

@MainActor
private final class MockOverlayPanel: OverlayPanel {
    var visible = false
    var frame: CGRect?
    var state: OverlayRenderState?
    var presentCount = 0
    var hideCount = 0
    var capabilities = OverlayPanelCapabilities(
        ignoresMouseEvents: true,
        isNonActivating: true,
        canBecomeKey: false,
        canBecomeMain: false,
        drivesHumanInput: false,
        hidesOnDeactivate: false
    )

    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState) {
        self.frame = frame
        self.state = state
        presentCount += 1
        if orderFront {
            visible = true
        }
    }

    func hide() {
        visible = false
        hideCount += 1
    }

    func close() {
        hide()
    }
}

@MainActor
private final class MixedDPIGuidanceFixture {
    let panel = MockOverlayPanel()
    // Mixed-DPI 3-display layout:
    // - Primary: 1512x982 @ 2.0x Retina with 38pt notch inset
    // - Left external: 1920x1080 @ 1.0x
    // - Right 4K scaled: 2560x1440 @ 1.5x extending above primary
    let primary = OverlayDisplay(
        id: 10,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 64, width: 1512, height: 880),
        safeTop: 38,
        scale: 2.0,
        rotationDegrees: 0
    )
    let leftExternal = OverlayDisplay(
        id: 11,
        frame: CGRect(x: -1920, y: -98, width: 1920, height: 1080),
        visibleFrame: CGRect(x: -1920, y: -98, width: 1920, height: 1055),
        safeTop: 0,
        scale: 1.0,
        rotationDegrees: 0
    )
    let rightScaled = OverlayDisplay(
        id: 12,
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 0, width: 2490, height: 1415),
        safeTop: 0,
        scale: 1.5,
        rotationDegrees: 0
    )

    lazy var screens: [OverlayDisplay] = [primary, leftExternal, rightScaled]
    var identity = UUID()
    var windowFrame: CGRect? = CGRect(x: 100, y: 80, width: 900, height: 600)
    var store = AnnotationStore()
    var tick: (@MainActor () -> Void)?

    lazy var controller = OverlayWindowController(
        target: { [unowned self] in windowFrame.map { (identity, $0) } },
        invalidateGuidance: { [unowned self] in store.clearAll(reason: .targetInvalidated) },
        displays: { [unowned self] in screens },
        panel: panel,
        schedule: { [unowned self] tick, _ in self.tick = tick; return Task {} }
    )
}

@MainActor
struct DepthGapOverlayTests {
    @Test func mixedDPIDisplayTransformsAcrossScalesAndRotations() throws {
        // 1. Primary 2.0x Retina (primaryTop = 982)
        let f = MixedDPIGuidanceFixture()
        f.controller.show(on: nil)
        let revPrimary = try #require(f.controller.beginGuidance())
        #expect(f.controller.activeDisplayID == f.primary.id)
        #expect(f.controller.activeDisplayScale == 2.0)

        // Backing pixel rect inside target window (100, 80, 900, 600) on 2.0x Retina:
        // AX (200, 140, 120, 44) -> local (200, 140, 120, 44) -> 2x pixels (400, 280, 240, 88)
        let spotlight = try #require(f.controller.makeSpotlight(
            id: "sp-1",
            backingPixelRect: CGRect(x: 400, y: 280, width: 240, height: 88),
            label: "Save Button",
            stepNumber: 1,
            revision: revPrimary
        ))
        #expect(spotlight.rect == CGRect(x: 200, y: 140, width: 120, height: 44))
        #expect(spotlight.displayID == f.primary.id)
        #expect(spotlight.displayScale == 2.0)
        #expect(spotlight.targetRevision == revPrimary)

        // Pointer from 2.0x Retina pixels with crop origin
        let pointer = try #require(f.controller.makePointer(
            backingPixelPoint: CGPoint(x: 120, y: 84),
            cropOriginPx: CGPoint(x: 400, y: 240),
            caption: "Click Save",
            stepNumber: 1,
            style: .chevron,
            revision: revPrimary
        ))
        #expect(pointer.targetPoint == CGPoint(x: 260, y: 162))
        #expect(pointer.displayScale == 2.0)

        // 2. Move target window to right 1.5x 4K display extending above primary (cocoa maxY=1440 -> AX minY=-458)
        f.windowFrame = CGRect(x: 1700, y: -300, width: 1000, height: 700)
        f.tick?()
        // Old revision is immediately invalidated by display/frame change
        #expect(f.controller.spotlightRect(axFrame: CGRect(x: 1750, y: -200, width: 100, height: 40), revision: revPrimary) == nil)
        #expect(f.controller.lastClearReason == .displayChanged)

        let revRight = try #require(f.controller.beginGuidance())
        #expect(revRight != revPrimary)
        #expect(f.controller.activeDisplayID == f.rightScaled.id)
        #expect(f.controller.activeDisplayScale == 1.5)

        // On right display (AX top = 982 - 1440 = -458), AX y = -200 is 258pt from display top.
        // AX x = 1750 is 1750 - 1512 = 238pt from display left.
        let rightAXRect = CGRect(x: 1750, y: -200, width: 120, height: 40)
        let rightSpotlight = try #require(f.controller.makeSpotlight(
            id: "sp-right",
            axFrame: rightAXRect,
            label: "Publish",
            stepNumber: 2,
            revision: revRight
        ))
        #expect(abs(rightSpotlight.rect.minX - 238) < 0.7)
        #expect(abs(rightSpotlight.rect.minY - 258) < 0.7)
        #expect(rightSpotlight.displayScale == 1.5)

        // 1.5x backing pixel conversion with fractional snapping
        let scaledPxRect = try #require(f.controller.spotlightRect(
            backingPixelRect: CGRect(x: 357, y: 387, width: 180, height: 60),
            revision: revRight
        ))
        #expect(scaledPxRect == CGRect(x: 238, y: 258, width: 120, height: 40))

        // 3. Rotated display (90, 180, 270 degrees) pixel -> display-local conversion
        for rotation in [90, 180, 270] {
            let rotated = OverlayDisplay(
                id: 77,
                frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                safeTop: 0,
                scale: 2.0,
                rotationDegrees: rotation
            )
            let pt = try #require(rotated.backingPixelPointToDisplayLocal(CGPoint(x: 200, y: 100)))
            #expect(pt.x >= 0 && pt.x <= 800)
            #expect(pt.y >= 0 && pt.y <= 600)
        }
    }

    @Test func stepBadgesClampSafelyBelowNotchAndScreenEdges() throws {
        let f = MixedDPIGuidanceFixture()
        f.windowFrame = CGRect(x: 0, y: 0, width: 1512, height: 900)
        f.controller.show(on: nil)
        let rev = try #require(f.controller.beginGuidance())

        // Element right near top-left edge under the 38pt notch
        let topLeftBadge = try #require(f.controller.makeStepBadge(
            id: "b-top",
            stepNumber: 1,
            label: "File Menu",
            axFrame: CGRect(x: 4, y: 4, width: 80, height: 22),
            revision: rev
        ))
        #expect(topLeftBadge.badgeOrigin.x >= 12)
        #expect(topLeftBadge.badgeOrigin.y >= f.primary.topInset + 12)

        // Element near bottom-right corner
        let bottomRightBadge = try #require(f.controller.makeStepBadge(
            id: "b-bot",
            stepNumber: 2,
            label: "Submit",
            axFrame: CGRect(x: 1450, y: 860, width: 60, height: 30),
            revision: rev
        ))
        #expect(bottomRightBadge.badgeOrigin.x <= f.primary.frame.width - 140)
        #expect(bottomRightBadge.badgeOrigin.y <= f.primary.frame.height - 28)
    }

    @Test func instantClearOnTargetInvalidationStopAndHumanTakeover() throws {
        let f = MixedDPIGuidanceFixture()
        f.controller.show(on: nil)
        let rev = try #require(f.controller.beginGuidance())

        let spotlight = try #require(f.controller.makeSpotlight(
            id: "sp",
            axFrame: CGRect(x: 150, y: 120, width: 160, height: 40),
            label: "Target",
            stepNumber: 1,
            revision: rev
        ))
        let badge = try #require(f.controller.makeStepBadge(
            id: "bd",
            stepNumber: 1,
            label: "Click Target",
            axFrame: CGRect(x: 150, y: 120, width: 160, height: 40),
            revision: rev
        ))
        let pointer = try #require(f.controller.makePointer(
            axTargetFrame: CGRect(x: 150, y: 120, width: 160, height: 40),
            caption: "Click Target",
            stepNumber: 1,
            revision: rev
        ))

        f.store.beginSession(revision: rev)
        #expect((try? f.store.addSpotlight(spotlight).get()) != nil)
        #expect((try? f.store.addStepBadge(badge).get()) != nil)
        #expect((try? f.store.setPointer(pointer).get()) != nil)

        var model = CompanionModel()
        model.transition(to: .guiding, text: "Click Target")
        f.controller.updateGuidance(
            spotlights: f.store.spotlights,
            stepBadges: f.store.stepBadges,
            pointer: f.store.pointer,
            companion: model,
            pipState: .pointing,
            captionDetail: "Click Target"
        )
        #expect(f.panel.visible)
        #expect(f.panel.state?.spotlights.count == 1)
        #expect(f.panel.state?.stepBadges.count == 1)
        #expect(f.panel.state?.pointer != nil)
        #expect(f.controller.currentCaption.state == .pointing)

        // 1. User Stop clears everything immediately and auto-hides panel
        f.controller.stopAndClear(reason: .userStopped, detail: "Stopped by user", autoHide: true)
        #expect(!f.panel.visible)
        #expect(f.store.isEmpty)
        #expect(f.panel.state?.spotlights.isEmpty == true)
        #expect(f.panel.state?.stepBadges.isEmpty == true)
        #expect(f.panel.state?.pointer == nil)
        #expect(f.controller.currentCaption.state == .stopped)
        #expect(f.controller.lastClearReason == .userStopped)
        #expect(f.controller.spotlightRect(axFrame: CGRect(x: 150, y: 120, width: 160, height: 40), revision: rev) == nil)

        // 2. Re-show and trigger human takeover -> instant clear & hide
        f.controller.show(on: nil)
        let rev2 = try #require(f.controller.beginGuidance())
        let sp2 = try #require(f.controller.makeSpotlight(
            id: "sp2",
            axFrame: CGRect(x: 150, y: 120, width: 160, height: 40),
            revision: rev2
        ))
        f.store.beginSession(revision: rev2)
        _ = f.store.addSpotlight(sp2)
        f.controller.updateGuidance(spotlights: f.store.spotlights, companion: model, pipState: .pointing)
        #expect(f.panel.state?.spotlights.count == 1)

        f.controller.handleTakeover()
        #expect(!f.panel.visible)
        #expect(f.store.isEmpty)
        #expect(f.panel.state?.spotlights.isEmpty == true)
        #expect(f.controller.lastClearReason == .humanTakeover)
        #expect(f.controller.currentCaption.state == .stopped)
    }

    private func rejectReason(_ result: Result<Void, AnnotationRejectReason>) -> AnnotationRejectReason? {
        if case .failure(let reason) = result { return reason }
        return nil
    }

    @Test func storeEnforcesPausedSecureFieldAndRevisionInvariants() {
        var store = AnnotationStore()
        let revA = UUID()
        let revB = UUID()
        store.beginSession(revision: revA)

        let secureFrame = CGRect(x: 100, y: 100, width: 220, height: 34)
        let blockedSpotlight = GuidanceSpotlight(
            id: "sec-sp",
            rect: CGRect(x: 110, y: 105, width: 80, height: 24),
            targetRevision: revA,
            displayID: 1
        )
        #expect(rejectReason(store.addSpotlight(blockedSpotlight, secureFieldFrames: [secureFrame])) == .secureFieldBlocked)

        let blockedPointer = ClickThroughPointer(
            targetPoint: CGPoint(x: 150, y: 115),
            targetRevision: revA,
            displayID: 1
        )
        #expect(rejectReason(store.setPointer(blockedPointer, secureFieldFrames: [secureFrame])) == .secureFieldBlocked)

        let staleSpotlight = GuidanceSpotlight(
            id: "stale",
            rect: CGRect(x: 20, y: 20, width: 80, height: 30),
            targetRevision: revB,
            displayID: 1
        )
        #expect(rejectReason(store.addSpotlight(staleSpotlight)) == .staleRevision)

        // Foreign invalidation does not disturb active revision A
        #expect(store.invalidate(revision: revB) == false)

        let validSpotlight = GuidanceSpotlight(
            id: "ok",
            rect: CGRect(x: 20, y: 20, width: 80, height: 30),
            targetRevision: revA,
            displayID: 1
        )
        #expect(rejectReason(store.addSpotlight(validSpotlight)) == nil)

        // Stop/takeover pauses store so late additions fail
        store.stopOrTakeover(reason: .humanTakeover)
        #expect(store.isEmpty)
        #expect(store.lastClearReason == .humanTakeover)
        #expect(rejectReason(store.addSpotlight(validSpotlight)) == .paused)
    }

    @Test func everyPipStateHasAccessibleWrittenCaptionAndRendersCleanly() throws {
        let allCaptions = PipAccessibleCaption.allStateCaptions()
        #expect(allCaptions.count == 7)
        for state in PipState.allCases {
            let cap = try #require(allCaptions[state])
            #expect(!cap.headline.isEmpty)
            #expect(!cap.caption.isEmpty)
            #expect(!cap.accessibilityLabel.isEmpty)
            #expect(cap.accessibilityLabel.contains(cap.headline))
            #expect(cap.accessibilityLabel.contains(cap.caption))
        }

        // Verify mapping from CompanionState
        #expect(PipState(companionState: .listening) == .listening)
        #expect(PipState(companionState: .thinking) == .thinking)
        #expect(PipState(companionState: .guiding) == .pointing)
        #expect(PipState(companionState: .acting) == .working)
        #expect(PipState(companionState: .confirming) == .waiting)
        #expect(PipState(companionState: .stopped) == .stopped)
        #expect(PipState(companionState: .idle, isCompleted: true) == .finished)

        // Render GuidanceSpotlight, GuidanceStepBadge, ClickThroughPointerView, and PipCaptionBannerView offscreen
        let rev = UUID()
        let spotlight = GuidanceSpotlight(
            id: "s1",
            rect: CGRect(x: 80, y: 90, width: 140, height: 48),
            label: "Export PDF",
            stepNumber: 1,
            targetRevision: rev,
            displayID: 1
        )
        let badge = GuidanceStepBadge(
            id: "b1",
            stepNumber: 1,
            anchorRect: spotlight.rect,
            displaySize: CGSize(width: 640, height: 480),
            topInset: 24,
            label: "Export PDF",
            isActive: true,
            targetRevision: rev,
            displayID: 1
        )
        let pointer = ClickThroughPointer(
            targetPoint: CGPoint(x: 150, y: 114),
            targetRect: spotlight.rect,
            caption: "Click Export",
            stepNumber: 1,
            style: .beacon,
            targetRevision: rev,
            displayID: 1
        )
        let view = AnnotationOverlayView(
            annotations: [],
            spotlights: [spotlight],
            stepBadges: [badge],
            pointer: pointer,
            pipCaption: PipAccessibleCaption(state: .pointing, detail: "Pointing to Export PDF"),
            showAccessibleCaptionBanner: true
        ).frame(width: 640, height: 480)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let cgImage = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        // Pointer beacon center (150, 114) should have rendered visible pixels
        let centerColor = try #require(rep.colorAt(x: 150, y: 114))
        #expect(centerColor.alphaComponent > 0.5)
    }

    @Test func realOverlayPanelNeverStealsFocusOrInterceptsMouseEvents() {
        let controller = OverlayWindowController(target: { (UUID(), CGRect(x: 50, y: 50, width: 400, height: 300)) })
        defer { controller.close() }

        let beforeCaps = controller.panelCapabilities
        #expect(beforeCaps.isStrictlyNonFocusStealingClickThrough)

        controller.show(on: nil)
        let rev = controller.beginGuidance()
        var model = CompanionModel()
        model.transition(to: .guiding, text: "Pointing to Save")
        if let rev,
           let sp = controller.makeSpotlight(axFrame: CGRect(x: 100, y: 100, width: 120, height: 40), revision: rev),
           let ptr = controller.makePointer(axTargetFrame: CGRect(x: 100, y: 100, width: 120, height: 40), caption: "Save", revision: rev) {
            controller.updateGuidance(
                spotlights: [sp],
                pointer: ptr,
                companion: model,
                pipState: .pointing
            )
        } else {
            controller.setPipState(.pointing, detail: "Pointing to Save")
        }

        let liveCaps = controller.panelCapabilities
        #expect(liveCaps.ignoresMouseEvents == true)
        #expect(liveCaps.isNonActivating == true)
        #expect(liveCaps.canBecomeKey == false)
        #expect(liveCaps.canBecomeMain == false)
        #expect(liveCaps.drivesHumanInput == false)
        #expect(liveCaps.hidesOnDeactivate == false)
        #expect(liveCaps.isStrictlyNonFocusStealingClickThrough)
        #expect(controller.currentCaption.state == .pointing)

        controller.stopAndClear(reason: .userStopped)
        #expect(controller.currentCaption.state == .stopped)
    }
}
