import CoreMedia
import Foundation

/// Read-only local evidence for one authorized stream. No JPEG, AX handles or
/// authority leave this owner. Cache and wire timestamps remain wall time.
@MainActor
final class LocalWindowObservation {
    nonisolated static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private var tracker = LocalObservationTracker()
    private var source: (generation: UInt64, revision: UInt64, started: Double)?
    private var published: (sequence: UInt32, time: Double)?
    private var pendingRead: (id: UUID, started: Double, consent: UInt64)?
    private var paired = false
    private var cutoff = -Double.infinity

    /// Record the native source boundary before capture starts. The AX scope
    /// ID arrives later, but its frame must come from this exact source.
    func attach(generation: UInt64, revision: UInt64) {
        reset(.captureHeld(reason: .captureHeld))
        source = (generation, revision, cutoff)
    }

    func missedEvents(at stamp: Double) {
        let now = Self.now
        if let scope = tracker.boundScope {
            tracker.ingestWindowEvent(.init(kind: .eventsCoalescedOrMissed, timestamp: stamp,
                                            sourcePID: scope.pid, sourceWindowID: scope.windowID), now: now)
        }
        // A sample captured before delivery may still be in the encoder.
        cutoff = now
        published = nil
        pendingRead = nil
        paired = false
    }

    func reset(_ kind: ObservationWindowEvent.Kind) {
        if let scope = tracker.boundScope {
            let now = Self.now
            tracker.ingestWindowEvent(.init(kind: kind, timestamp: now, sourcePID: scope.pid,
                                            sourceWindowID: scope.windowID), now: now)
        }
        discardEvidence(through: Self.now)
    }

    /// A watch can be retired while a scan is running. Use its retirement time
    /// so a newer capture already in the encoder remains eligible.
    func discardEvidence(through stamp: Double) {
        guard stamp.isFinite, stamp > cutoff || (stamp == cutoff && published != nil) else { return }
        tracker = LocalObservationTracker()
        cutoff = stamp
        published = nil
        pendingRead = nil
        paired = false
    }

    func publish(_ frame: CapturedObservationFrame, time: Double, revision: UInt64) {
        let now = Self.now
        paired = false
        pendingRead = nil
        guard let source, frame.captureGeneration == source.generation, revision == source.revision,
              time.isFinite, time > cutoff, time <= now,
              frame.sample.count == 256 else {
            published = nil
            return
        }
        // Reject repeated and regressing samples even after a rejected publication.
        cutoff = time
        published = (frame.seq, time)
        // The first AX scan supplies the native surface ID. Subsequent stream
        // publications can update visual change tracking without another scan.
        if let id = tracker.boundScopeID {
            ingest(frame, time: time, revision: revision, id: id, now: now)
        }
    }

    private func ingest(_ frame: CapturedObservationFrame, time: Double, revision: UInt64,
                        id: UUID, now: Double) {
        tracker.ingestFrame(.init(scopeID: id, sequence: frame.seq, captureGeneration: frame.captureGeneration,
                                  layoutRevision: revision, timestamp: time, scope: frame.scope,
                                  gridWidth: 16, gridHeight: 16, luma: frame.sample), now: now)
    }

    func beginRead(consent: UInt64) -> UUID {
        paired = false
        let now = Self.now
        tracker.checkPendingVisualChange(now: now)
        let id = UUID()
        pendingRead = (id, now, consent)
        return id
    }

    func discardRead(_ read: UUID) {
        if pendingRead?.id == read { pendingRead = nil }
    }

    func finishRead(_ ax: DesktopObservation, read: UUID, frame: CapturedObservationFrame,
                    revision: UInt64, consent: UInt64) {
        guard let pending = pendingRead, pending.id == read else { return }
        pendingRead = nil
        // Cancellation belongs to this scan, never to its successor.
        guard !Task.isCancelled, pending.consent == consent else {
            reset(.consentRevoked)
            return
        }
        let started = pending.started
        guard !WindowCaptureScope.containsSecureControl(in: ax.elements) else {
            reset(.secureContentDetected(detail: "AX"))
            return
        }
        guard let source, frame.captureGeneration == source.generation, revision == source.revision,
              let published, published.sequence == frame.seq,
              published.time <= started, ax.bundleID == frame.scope.bundle,
              ax.scanStatus == "complete" else { return }
        let now = Self.now
        if tracker.boundScopeID != ax.scopeID {
            tracker = LocalObservationTracker()
            tracker.bind(scopeID: ax.scopeID, scope: frame.scope, captureGeneration: frame.captureGeneration,
                         layoutRevision: revision, now: source.started)
            ingest(frame, time: published.time, revision: revision, id: ax.scopeID, now: now)
        }
        guard tracker.lastFrameIdentity?.frameSeq == frame.seq else { return }
        tracker.ingestAXSnapshot(.init(scopeID: ax.scopeID, captureGeneration: frame.captureGeneration,
                                       layoutRevision: revision, timestamp: started, scope: frame.scope,
                                       elements: ax.elements, scanStatus: ax.scanStatus), now: now)
        paired = tracker.lastAXIdentity?.timestamp == started
    }

    func isFresh(sequence: UInt32) -> Bool {
        guard paired, published?.sequence == sequence else { return false }
        let state = tracker.freshness(now: Self.now)
        return state.pairing == .paired && state.freshForRereadOnly
    }
}
