import Foundation
import Testing
@testable import CanopyOverlay

@MainActor
private final class TestPanel: OverlayPanel {
    var visible = false
    var ignoresMouseEvents = true
    var frame: CGRect?
    var state: OverlayRenderState?
    var shows = 0
    var capabilities: OverlayPanelCapabilities {
        OverlayPanelCapabilities(ignoresMouseEvents: ignoresMouseEvents, isNonActivating: true,
                                 canBecomeKey: false, canBecomeMain: false)
    }
    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState) {
        self.state = state
        self.frame = frame
        if orderFront {
            shows += 1
            visible = true
        }
    }
    func hide() { visible = false }
    func close() { hide() }
}

@MainActor
private final class Fixture {
    let panel = TestPanel()
    var screens = [0, 800].map { x in
        let frame = CGRect(x: x, y: 0, width: 800, height: 600)
        return OverlayDisplay(id: UInt32(x + 1), frame: frame, visibleFrame: frame, safeTop: 0)
    }
    var identity = UUID()
    var frame: CGRect? = CGRect(x: 20, y: 20, width: 500, height: 400)
    var tick: (@MainActor () -> Void)?
    var scroll: (@MainActor () -> Void)?
    var store = AnnotationStore()
    lazy var controller = OverlayWindowController(
        target: { [unowned self] in frame.map { (identity, $0) } },
        invalidateGuidance: { [unowned self] in store.clearAll() },
        displays: { [unowned self] in screens }, panel: panel,
        schedule: { [unowned self] tick, scroll in
            self.tick = tick
            self.scroll = scroll
            return Task {}
        }
    )
    let unit = CGRect(x: 0.2, y: 0.2, width: 0.25, height: 0.25)

    func bindAndDraw() throws -> UUID {
        controller.show(on: nil)
        let revision = try #require(controller.beginGuidance())
        #expect(revision != identity)
        let rect = try #require(controller.annotationRect(unit, revision: revision))
        store.add(ScreenAnnotation(kind: .box, rect: rect, targetRevision: revision))
        controller.update(annotations: store.items, companion: CompanionModel())
        return revision
    }
}

@MainActor
struct GuidanceLifetimeTests {
    @Test func freshRevisionAndScrollRetirePublishedMarkersAndTheProducerStore() throws {
        let f = Fixture()
        let old = try f.bindAndDraw()
        let oldItems = f.store.items
        let fresh = try #require(f.controller.beginGuidance())
        #expect(f.store.items.isEmpty)
        f.controller.update(annotations: oldItems, companion: CompanionModel())
        #expect(f.panel.state?.annotations.isEmpty == true)

        let target = CGRect(x: 75, y: 100, width: 80, height: 30)
        #expect(f.controller.showGuidePip(nearAXFrame: target, revision: fresh))
        #expect(f.controller.isGuidePipCurrent(nearAXFrame: target, revision: fresh))
        #expect(!f.controller.isGuidePipCurrent(nearAXFrame: target.offsetBy(dx: 0.1, dy: 0), revision: fresh))
        #expect(f.controller.panelCapabilities.isStrictlyNonFocusStealingClickThrough)
        f.scroll?()
        #expect(f.panel.state?.guidePip == nil)
        #expect(!f.controller.isGuidePipCurrent(nearAXFrame: target, revision: fresh))
        #expect(!f.controller.showGuidePip(nearAXFrame: target, revision: old))
    }

    @Test func rejectsDisplayAnnotationsOutsideTheObservedWindow() throws {
        let f = Fixture()
        let revision = try f.bindAndDraw()
        let elsewhere = CGRect(x: 0.75, y: 0.75, width: 0.1, height: 0.1)
        #expect(f.controller.annotationRect(elsewhere, revision: revision) == nil)
    }

    @Test func neverShowsAGuideCueOnAPanelThatInterceptsClicks() throws {
        let f = Fixture()
        let revision = try f.bindAndDraw()
        f.panel.ignoresMouseEvents = false
        let target = CGRect(x: 75, y: 100, width: 80, height: 30)
        #expect(!f.controller.showGuidePip(nearAXFrame: target, revision: revision))
        #expect(f.panel.state?.guidePip == nil)
    }
    @Test func elementGuidanceIsDisplayLocalAndRevisionBound() throws {
        let f = Fixture()
        f.frame = CGRect(x: 850, y: 30, width: 400, height: 300)
        let revision = try f.bindAndDraw()
        let frame = CGRect(x: 900, y: 80, width: 50, height: 20)
        #expect(f.controller.elementRect(frame, revision: revision) == CGRect(x: 100, y: 80, width: 50, height: 20))
        #expect(f.controller.elementRect(frame, revision: UUID()) == nil)
        #expect(f.controller.elementRect(frame.offsetBy(dx: -100, dy: 0), revision: revision) == nil)
        f.identity = UUID()
        #expect(f.controller.elementRect(frame, revision: revision) == nil)
    }

    @Test func replacedWindowSameFrame() throws {
        let f = Fixture()
        let old = try f.bindAndDraw()
        f.identity = UUID()
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
        #expect(f.store.items.isEmpty && f.panel.state?.annotations.isEmpty == true)
        let next = try #require(f.controller.beginGuidance())
        #expect(next != old)
        f.controller.clearGuidance(revision: old)
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
        #expect(f.controller.annotationRect(f.unit, revision: next) != nil)
    }

    @Test func passiveMovementWithoutAnotherObservation() throws {
        let f = Fixture()
        let old = try f.bindAndDraw()
        f.frame?.origin.x = 850
        f.tick?()
        #expect(f.panel.frame == f.screens[1].frame)
        #expect(f.panel.shows == 1)
        #expect(f.store.items.isEmpty && f.panel.state?.annotations.isEmpty == true)
        f.frame?.origin.x = 20
        f.tick?()
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
    }

    @Test func failedObservationStillDisplaysStatusBeforeMicrophone() throws {
        let f = Fixture()
        f.frame = nil
        var model = CompanionModel()
        model.transition(to: .listening, text: "Listening")
        var starts = 0
        func start() throws {
            try f.controller.startWhileListening {
                #expect(f.panel.visible && f.panel.state?.companion.state == .listening)
                starts += 1
            }
        }
        #expect(throws: (any Error).self) { try start() }
        f.controller.update(annotations: [], companion: model)
        f.controller.show(on: nil)
        f.controller.refreshTarget()
        #expect(f.controller.beginGuidance() == nil)
        try start()
        f.screens = []
        f.tick?()
        #expect(throws: (any Error).self) { try start() }
        #expect(starts == 1)
    }

    @Test func fallbackShowsTypedErrorAndCannotRestoreClearedMarkers() throws {
        let f = Fixture()
        _ = try f.bindAndDraw()
        let previous = f.store.items
        f.frame = nil
        var model = CompanionModel()
        model.transition(to: .thinking, text: "Test")
        f.controller.show(on: nil)
        f.controller.update(annotations: [], companion: model)
        f.controller.refreshTarget()
        model.transition(to: .stopped, text: "Observation failed")
        f.controller.update(annotations: previous, companion: model)
        #expect(f.panel.visible)
        #expect(f.panel.state?.companion == model)
        #expect(f.panel.state?.annotations.isEmpty == true)
        #expect(throws: (any Error).self) { try f.controller.startWhileListening { Issue.record("Unexpected start") } }
    }

    @Test func missingTargetMustNotAuthorizeDraw() throws {
        let f = Fixture()
        let old = try f.bindAndDraw()
        for frame: CGRect? in [nil, .zero, .null, .infinite, CGRect(x: 3000, y: 0, width: 80, height: 80)] {
            f.frame = frame
            f.tick?()
            #expect(f.panel.visible)
            #expect(f.controller.beginGuidance() == nil)
            #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
        }
    }

    @Test func expiryWithoutAnotherDrawOrWallClockSleep() throws {
        let f = Fixture()
        _ = try f.bindAndDraw()
        let state = try #require(f.panel.state)
        let now = ContinuousClock.now
        let revision = try #require(state.beginGuidance(now: now))
        #expect(state.annotationRect(f.unit, revision: revision, now: now) != nil)
        let deadline = now + .seconds(6)
        #expect(state.annotationRect(f.unit, revision: revision, now: deadline) == nil)
        state.refresh(on: f.screens, primaryTop: 600, axWindow: f.frame, identity: f.identity,
                      now: deadline) { f.store.clearAll() }
        #expect(state.annotations.isEmpty && f.store.items.isEmpty)
    }

    @Test func stopDrainAndObservationOnlyRecoveryCannotReplayGuidance() throws {
        let f = Fixture()
        let old = try f.bindAndDraw()
        let queued = try #require(f.tick)
        f.controller.hide()
        queued()
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
        #expect(!f.panel.visible && f.panel.shows == 1)
        // Recovery obtains a fresh binding but sends no new goal or guidance revision.
        f.controller.show(on: nil)
        f.identity = UUID()
        f.frame?.origin.x = 900
        f.tick?()
        #expect(f.panel.frame == f.screens[1].frame)
        #expect(f.controller.annotationRect(f.unit, revision: old) == nil)
        let next = try f.bindAndDraw()
        f.controller.clearGuidance()
        #expect(f.controller.annotationRect(f.unit, revision: next) == nil)
        #expect(f.store.items.isEmpty)
        f.controller.close()
        f.tick?()
        #expect(!f.panel.visible)
    }

    @Test func crossSessionRevisionsAndModeSwitchCannotCrossOrReplay() throws {
        let guideSession = Fixture()
        let otherSession = Fixture()
        let guideRevision = try guideSession.bindAndDraw()
        let otherRevision = try otherSession.bindAndDraw()
        #expect(guideRevision != otherRevision)

        // Foreign revision cannot resolve coordinates or clear another session's guidance.
        #expect(otherSession.controller.annotationRect(otherSession.unit, revision: guideRevision) == nil)
        #expect(guideSession.controller.annotationRect(guideSession.unit, revision: otherRevision) == nil)
        otherSession.controller.clearGuidance(revision: guideRevision)
        #expect(otherSession.controller.annotationRect(otherSession.unit, revision: otherRevision) != nil)

        // Transitioning Guide session to hidden clears its markers without disturbing other session.
        guideSession.controller.hide()
        #expect(guideSession.controller.annotationRect(guideSession.unit, revision: guideRevision) == nil)
        #expect(guideSession.store.items.isEmpty)
        #expect(otherSession.controller.annotationRect(otherSession.unit, revision: otherRevision) != nil)
        #expect(throws: (any Error).self) {
            try guideSession.controller.startWhileListening { Issue.record("Hidden session must not start listening") }
        }
    }
}

extension GuidanceLifetimeTests {
    @Test func interactiveHUDOwnsOnlyFaceWhileGuideRemainsClickThrough() throws {
        let fixture = Fixture()
        fixture.controller.showsCompanion = false
        _ = try fixture.bindAndDraw()
        #expect(fixture.panel.state?.showsCompanion == false)
        #expect(fixture.panel.state?.annotations.count == 1)
        #expect(fixture.controller.panelCapabilities.isStrictlyNonFocusStealingClickThrough)
        fixture.controller.handleTakeover()
        #expect(fixture.panel.state?.annotations.isEmpty == true)
        #expect(fixture.panel.state?.showsCompanion == false)
    }
}
