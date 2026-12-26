#if DEBUG
import Foundation
import Testing
@testable import CanopyBrainClient

/// Synthetic AX and published frames only. No stream startup, live input or broker.
@MainActor
struct PointingReferenceTests {
    private let id = UUID()
    private let window = SuppliedWindow()
    private let gate = LiveExecutionAuthority(mode: .guide)
    private let start = CGPoint(x: 40, y: 50)
    private let end = CGPoint(x: 320, y: 110)

    private func control(_ ref: Int = 1, _ label: String = "Card", x: Double = 20,
                         width: Double = 80, secure: Bool = false, enabled: Bool = true) -> AXElementSnapshot {
        .init(ref: ref, role: "AXButton", label: label, frame: [x, 30, width, 40],
              enabled: enabled, secure: secure)
    }

    private var drop: AXElementSnapshot {
        .init(ref: 2, role: "AXButton", label: "Tray", frame: [300, 90, 80, 40])
    }

    private func scan(_ elements: [AXElementSnapshot], scopeID: UUID? = nil,
                      status: String = "complete", layer: String? = nil) -> DesktopObservation {
        .init(bundleID: window.target.bundle, elements: elements, scopeID: scopeID ?? id,
              scanStatus: status, layer: layer)
    }

    private var scope: WindowCaptureScope {
        .init(pid: window.target.pid, bundle: window.target.bundle, windowID: window.id,
              bounds: window.bounds, display: SuppliedWindow.display)
    }

    private typealias Bind = (DesktopObservation) throws -> ReferenceRevision
    private func exercise(_ body: (DesktopActionExecutor, Bind, WindowStreamOutput) throws -> Void) throws {
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        try #require(gate.admit(detector: nil))
        let stream = window.stream()
        defer { stream.close() }
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)
        var seq: UInt32 = 0
        let base = Date().timeIntervalSince1970 - 0.5
        try body(executor, { scan in
            seq += 1
            let frame = CapturedObservationFrame(seq: seq, jpeg: Data([UInt8(seq)]),
                captureGeneration: stream.currentGeneration, scope: pinned,
                sample: Array(repeating: UInt8(seq), count: 256), timestamp: base + Double(seq) / 100)
            try #require(output.cache.publishStill(frame))
            executor.syntheticWindow = .init(target: window.target, scope: pinned, observation: scan)
            try #require(executor.observe(mediaRequirement: .imageRequired) != nil)
            executor.bindVisualFrame(frame, stream: stream)
            return try #require(executor.referenceRevision)
        }, output)
    }

    @Test func taskResetAndCaptureHoldRetirePointsAndQueuedEvents() throws {
        try exercise { executor, bind, _ in
            let clean = scan([control()])
            let original = try bind(clean)
            try executor.recordPoint(start, at: .now, revision: original)
            executor.clearNewDocumentBinding()
            let refreshed = try bind(scan([control(x: 120)]))
            let result = try executor.resolveReference(.thisOne, at: .now, revision: refreshed)
            #expect(result.source.point == CGPoint(x: 140, y: 50))
            executor.clearReferences()
            #expect(executor.referenceRevision == nil)
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.recordPoint(start, at: .now, revision: refreshed)
            }
            let next = try bind(clean)
            #expect(throws: TargetRefusal.missing) {
                try executor.resolveReference(.that, at: .now, revision: next)
            }
            try executor.recordPoint(start, at: .now, revision: next)
            executor.holdCapture()
            #expect(executor.referenceRevision == nil)
            executor.releaseCaptureHold()
            let newTask = try bind(clean)
            #expect(throws: TargetRefusal.missing) {
                try executor.resolveReference(.that, at: .now, revision: newTask)
            }
        }
    }

    @Test func phraseIsAnExactLocalCue() {
        #expect(PointingReference(phrase: " That? ") == .that)
        #expect(PointingReference(phrase: "this  one") == .thisOne)
        #expect(PointingReference(phrase: "Move it here.") == .moveItHere)
        #expect(PointingReference(phrase: "don't move it here") == nil)
        #expect(PointingReference(phrase: "that or this one") == nil)
    }

    @Test func tracksBothEndpointsThroughReflowWithoutReusingOldPixels() throws {
        try exercise { executor, bind, _ in
            let original = try bind(scan([control(), drop]))
            try executor.recordPoint(start, at: .now, revision: original)
            let cue = ContinuousClock.now
            let moved = try bind(scan([control(x: 140, width: 160), drop, control(3, "Other")]))
            let single = try executor.resolveReference(.that, at: cue, revision: moved)
            #expect(single.revision == moved)
            #expect(single.source.ref == 1)
            #expect(single.source.point == CGPoint(x: 180, y: 50))
            #expect(single.destination == nil)
            try executor.recordPoint(end, at: .now, revision: moved)
            let tray = AXElementSnapshot(ref: 2, role: "AXButton", label: "Tray", frame: [420, 130, 120, 80])
            let latest = try bind(scan([control(x: 200), tray, control(3, "Other")]))
            let pair = try executor.resolveReference(.moveItHere, at: .now, revision: latest)
            #expect(pair.source.point == CGPoint(x: 220, y: 50))
            #expect(pair.destination?.point == CGPoint(x: 450, y: 170))
            #expect(pair.destination?.ref == 2)
            #expect(throws: TargetRefusal.missing) {
                try executor.resolveReference(.moveItHere, at: .now, revision: latest)
            }
            #expect(!gate.hasUnresolvedWrite)
            #expect(gate.lastWriteTimestamp == nil)
        }
    }

    @Test func ambiguousOrLostInAnyIntermediateScanCannotReappear() throws {
        let changes = [
            scan([control(4), drop]), scan([drop]), scan([control(), drop, control(3)]),
            scan([control(), drop, control(3, "Сard", x: 170)]), // Cyrillic C
            scan([control(), drop, control(3, "Cover")]), scan([control(enabled: false), drop]),
            scan([control(), drop, control(3, "Other", secure: true)]),
            scan([control(), drop], status: "truncated"), scan([control(), drop], scopeID: UUID()),
            scan([control(), drop], layer: "AXSheet"), scan([control(x: 770), drop])
        ]
        try exercise { executor, bind, _ in
            let clean = scan([control(), drop])
            for change in changes {
                let first = try bind(clean)
                try executor.recordPoint(start, at: .now, revision: first)
                _ = try bind(change)
                let last = try bind(clean)
                #expect(throws: TargetRefusal.missing) {
                    try executor.resolveReference(.thisOne, at: .now, revision: last)
                }
            }
        }
    }

    @Test func competingPointsAndMissingOrIdenticalEndpointsNeedClarification() throws {
        try exercise { executor, bind, _ in
            let revision = try bind(scan([control(), drop]))
            try executor.recordPoint(start, at: .now, revision: revision)
            try executor.recordPoint(end, at: .now, revision: revision)
            #expect(throws: TargetRefusal.ambiguous) {
                try executor.resolveReference(.thisOne, at: .now, revision: revision)
            }
            try executor.recordPoint(start, at: .now, revision: revision)
            #expect(throws: TargetRefusal.missing) {
                try executor.resolveReference(.moveItHere, at: .now, revision: revision)
            }
            try executor.recordPoint(start, at: .now, revision: revision)
            try executor.recordPoint(start, at: .now, revision: revision)
            #expect(throws: TargetRefusal.ambiguous) {
                try executor.resolveReference(.moveItHere, at: .now, revision: revision)
            }
        }
    }

    @Test func retiredEventsCannotEraseTheCurrentPoint() throws {
        try exercise { executor, bind, _ in
            let clean = scan([control(), drop])
            let retired = try bind(clean)
            executor.clearReferences()
            let current = try bind(clean)
            try executor.recordPoint(start, at: .now, revision: current)
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.recordPoint(end, at: .now, revision: retired)
            }
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.resolveReference(.that, at: .now, revision: retired)
            }
            let result = try executor.resolveReference(.thisOne, at: .now, revision: current)
            #expect(result.revision == current)
            #expect(result.source.ref == 1)
            #expect(result.source.point == start)
            #expect(result.destination == nil)
        }
    }

    @Test func rejectsQueuedPointPreBindingCueAndUndeliveredRevision() throws {
        try exercise { executor, bind, output in
            let clean = scan([control()])
            let old = try bind(clean)
            let early = ContinuousClock.now
            let revision = try bind(clean)
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.recordPoint(start, at: .now, revision: old)
            }
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.recordPoint(start, at: early, revision: revision)
            }
            try executor.recordPoint(start, at: .now, revision: revision)
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.resolveReference(.that, at: early, revision: revision)
            }
            try executor.recordPoint(start, at: .now, revision: revision)
            let newer = CapturedObservationFrame(seq: 3, jpeg: Data([2]),
                captureGeneration: output.cache.generation, scope: scope, sample: Array(repeating: 2, count: 256))
            try #require(output.cache.publishStill(newer))
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.resolveReference(.that, at: .now, revision: revision)
            }
        }
    }

    @Test func laterPointCannotStealAnEarlierCue() throws {
        try exercise { executor, bind, _ in
            let first = try bind(scan([control(), drop]))
            try executor.recordPoint(start, at: .now, revision: first)
            let earlier = ContinuousClock.now
            let later = try bind(scan([control(x: 120), drop]))
            try executor.recordPoint(end, at: .now, revision: later)
            let thisOne = try executor.resolveReference(.thisOne, at: earlier, revision: later)
            #expect(thisOne.source.ref == 1)
            #expect(thisOne.destination == nil)
            let pair = try executor.resolveReference(.moveItHere, at: .now, revision: later)
            #expect(pair.source == thisOne.source)
            #expect(pair.destination?.ref == 2)
        }
    }

    @Test func monotonicTimeFencesDoNotDependOnTranscriptionDelay() throws {
        let revision = ReferenceRevision(observation: id, generation: 1, sequence: 1, turn: 0)
        let first = ContinuousClock.now
        let clean = scan([control(), drop])
        var history = PointingHistory()
        _ = try history.record(start, at: first, now: first, revision: revision, scan: clean, scope: scope)
        let cue = first + .milliseconds(400)
        let result = try history.resolve(.thisOne, at: cue, now: first + .seconds(2), revision: revision, scan: clean)
        #expect(result.source.point == start)
        #expect(throws: TargetRefusal.staleFrame) {
            try history.resolve(.thisOne, at: cue, now: first + .seconds(2), revision: revision, scan: clean)
        }
        #expect(throws: TargetRefusal.staleFrame) {
            try history.resolve(.that, at: first + .seconds(2), now: first + .seconds(2), revision: revision, scan: clean)
        }
        #expect(throws: TargetRefusal.staleFrame) {
            try history.resolve(.that, at: first + .seconds(1), now: first + .seconds(4), revision: revision, scan: clean)
        }
        #expect(throws: TargetRefusal.staleFrame) {
            try history.record(end, at: first + .seconds(3), now: first + .seconds(2),
                               revision: revision, scan: clean, scope: scope)
        }
    }

    @Test func layoutOrCaptureChangeRetiresTheWholePair() throws {
        let instant = ContinuousClock.now
        let revision = ReferenceRevision(observation: id, generation: 1, sequence: 1, turn: 0)
        let clean = scan([control(), drop])
        func frame(_ seq: UInt32, _ generation: UInt64) -> CapturedObservationFrame {
            .init(seq: seq, jpeg: Data([1]), captureGeneration: generation, scope: scope,
                  sample: Array(repeating: 0, count: 256), timestamp: Double(seq))
        }
        let original = VisualFrameBinding(frame(1, 1), layoutRevision: 1)
        for (frame, layout, sameStream) in [(frame(2, 2), UInt64(1), true), (frame(2, 1), 2, true),
                                          (frame(1, 1), 1, true), (frame(2, 1), 1, false)] {
            var history = PointingHistory()
            _ = try history.record(start, at: instant, now: instant, revision: revision, scan: clean, scope: scope)
            let later = instant + .milliseconds(100)
            _ = try history.record(end, at: later, now: later, revision: revision, scan: clean, scope: scope)
            history.rescan(from: clean, to: clean, frame: original, currentScope: scope, now: later)
            #expect(!history.isEmpty)
            history.bind(frame, layout: layout, sameStream: sameStream)
            #expect(history.isEmpty)
        }
    }

    @Test func noNearestControlFallbackOrHitThroughOverlaps() throws {
        try exercise { executor, bind, _ in
            let clean = try bind(scan([control()]))
            #expect(throws: TargetRefusal.missing) {
                try executor.recordPoint(CGPoint(x: 101, y: 32), at: .now, revision: clean)
            }
            #expect(throws: TargetRefusal.outsideWindow) {
                try executor.recordPoint(.zero, at: .now, revision: clean)
            }
            let overlap = try bind(scan([control(), control(2, "Cover")]))
            #expect(throws: TargetRefusal.ambiguous) {
                try executor.recordPoint(start, at: .now, revision: overlap)
            }
            let secure = try bind(scan([control(), control(2, "Password", x: 140)]))
            #expect(throws: TargetRefusal.protectedContent) {
                try executor.recordPoint(start, at: .now, revision: secure)
            }
        }
    }

    @Test func coverageAndPixelChangesDuringTheFinalHitTestVoidEvidence() throws {
        try exercise { executor, bind, output in
            let revision = try bind(scan([control(), drop]))
            try executor.recordPoint(start, at: .now, revision: revision)
            try executor.recordPoint(end, at: .now, revision: revision)
            executor.syntheticWindow?.hitTest = { ref, _ in ref != 2 }
            #expect(throws: TargetRefusal.covered) {
                try executor.resolveReference(.moveItHere, at: .now, revision: revision)
            }
            try executor.recordPoint(start, at: .now, revision: revision)
            var checked = false
            executor.syntheticWindow?.hitTest = { _, _ in
                checked = true
                var pixels = Array(repeating: UInt8(1), count: 256)
                pixels[1] = 90
                let now = Date().timeIntervalSince1970
                // Too small to trigger a new JPEG. It still invalidates the old point.
                #expect(!output.cache.admit(timestamp: now, sample: pixels, now: now))
                return true
            }
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.resolveReference(.thisOne, at: .now, revision: revision)
            }
            #expect(checked)
        }
    }

    @Test func sensitiveRescanInterruptionAndLostConsentVoidPoints() throws {
        try exercise { executor, bind, _ in
            let clean = scan([control()])
            let revision = try bind(clean)
            try executor.recordPoint(start, at: .now, revision: revision)
            executor.syntheticWindow?.sensitive = true
            #expect(throws: TargetRefusal.protectedContent) {
                try executor.resolveReference(.that, at: .now, revision: revision)
            }
            executor.syntheticWindow?.sensitive = false
            try executor.recordPoint(start, at: .now, revision: revision)
            gate.received(.taskUpdated(status: "stopped", summary: ""))
            gate.finishInterruption()
            let next = try #require(executor.referenceRevision)
            #expect(next != revision)
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.resolveReference(.that, at: .now, revision: next)
            }
            try executor.recordPoint(start, at: .now, revision: next)
            window.permitted = false
            #expect(throws: TargetRefusal.staleFrame) {
                try executor.resolveReference(.that, at: .now, revision: next)
            }
        }
    }
}
#endif
