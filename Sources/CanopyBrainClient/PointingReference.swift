import Foundation

/// Local, explicit pointing only. A model coordinate or an incidental hover is not a gesture.
package enum PointingReference: String, Sendable {
    case that
    case thisOne = "this one"
    case moveItHere = "move it here"

    /// Ordered mentions only. Leave command interpretation and app aliases alone.
    package static func cues(in text: String) -> [Self] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }.compactMap {
            switch $0 {
            case "that": .that
            case "this", "यह", "इसे", "इसको", "yeh", "ise", "isko": .thisOne
            case "here", "यहाँ", "यहां", "yahan", "yaha": .moveItHere
            default: nil
            }
        }
    }

    package init?(phrase: String) {
        let words = phrase.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        self.init(rawValue: words.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }
}

/// Opaque to callers. Even a re-scan of the same frame retires the previous revision.
package struct ReferenceRevision: Equatable, Sendable {
    let observation: UUID
    let generation: UInt64
    let sequence: UInt32
    let turn: UInt64
}

/// Ephemeral evidence in global AX points for clarification or local review.
/// Never a permit, a command, or evidence of the effect of a gesture.
package struct ReferenceEvidence: Equatable, Sendable {
    package struct Target: Equatable, Sendable {
        package let ref: Int
        package let point: CGPoint
    }

    package let revision: ReferenceRevision
    package let source: Target
    package let destination: Target?
}

/// Keep just the two endpoints, with offsets relative to their own controls.
/// Recheck every intervening AX scan, including ones with no pointing event.
struct PointingHistory {
    typealias Instant = ContinuousClock.Instant
    private struct Anchor {
        let ref: Int
        let offset: CGPoint
        let time: Instant

        func target(in scan: DesktopObservation) throws -> ReferenceEvidence.Target {
            guard let control = scan.elements.first(where: { $0.ref == ref }),
                  let rect = control.pointingBounds else { throw TargetRefusal.missing }
            let point = CGPoint(x: rect.minX + offset.x * rect.width, y: rect.minY + offset.y * rect.height)
            guard try PointingHistory.uniqueHit(point, in: scan).ref == ref else { throw TargetRefusal.covered }
            return .init(ref: ref, point: point)
        }
    }

    private var points: [Anchor] = []
    private var lastCue: Instant?
    private var turn: UInt64?
    private var priorFrame: VisualFrameBinding?

    var isEmpty: Bool { points.isEmpty }

    /// Called after observe() and before the new picture is bound. No AX text survives here.
    mutating func rescan(from before: DesktopObservation?, to after: DesktopObservation?,
                         frame: VisualFrameBinding?, currentScope: WindowCaptureScope?, now: Instant = .now) {
        guard !isEmpty else { return }
        guard let before, let after, let frame, let currentScope, valid(at: now),
              !WindowCaptureScope.containsSecureControl(in: after.elements) else {
            self = Self()
            return
        }
        for anchor in points {
            guard case .success = VerifiedTarget.reidentify(
                ref: anchor.ref, from: before, in: after, originalScope: frame.scope, currentScope: currentScope
            ), (try? anchor.target(in: after)) != nil else {
                self = Self()
                return
            }
        }
        priorFrame = frame
    }

    mutating func bind(_ frame: CapturedObservationFrame, layout: UInt64, sameStream: Bool) {
        guard !isEmpty else { return }
        guard sameStream, priorFrame?.canAdvance(to: frame, layoutRevision: layout) == true,
              frame.display == frame.scope.display else {
            self = Self()
            return
        }
        priorFrame = nil
    }

    private func valid(at now: Instant) -> Bool {
        guard let first = points.first else { return false }
        return (.zero ... .seconds(3)).contains(first.time.duration(to: now))
    }

    mutating func record(_ point: CGPoint, at time: Instant, now: Instant, revision: ReferenceRevision,
                         scan: DesktopObservation, scope: WindowCaptureScope) throws -> Int {
        if !valid(at: now) || turn != revision.turn { self = Self() }
        guard time <= now, time.duration(to: now) <= .milliseconds(1500),
              points.last.map({ time > $0.time }) ?? true,
              lastCue.map({ time > $0 }) ?? true else { throw TargetRefusal.staleFrame }
        guard points.count < 2 else { throw TargetRefusal.ambiguous }
        guard scope.bounds.contains(point) else { throw TargetRefusal.outsideWindow }
        let hit = try PointingHistory.uniqueHit(point, in: scan)
        let verified = try VerifiedTarget.reidentify(ref: hit.ref, from: scan, in: scan,
            originalScope: scope, currentScope: scope).get()
        guard let rect = verified.pointingBounds else { throw TargetRefusal.outsideWindow }
        let offset = CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
        points.append(Anchor(ref: hit.ref, offset: offset, time: time))
        turn = revision.turn
        return hit.ref
    }

    mutating func resolve(_ cue: PointingReference, at time: Instant, now: Instant,
                          revision: ReferenceRevision, scan: DesktopObservation) throws -> ReferenceEvidence {
        // Transcription may finish after a subsequent point. It cannot change what
        // the user was pointing at when they said the earlier word.
        guard let first = points.first else { throw TargetRefusal.missing }
        let eligible = points.prefix { $0.time <= time }
        guard let last = eligible.last, valid(at: now), turn == revision.turn, time <= now,
              last.time.duration(to: time) <= .milliseconds(1500),
              lastCue.map({ time > $0 }) ?? true else { throw TargetRefusal.staleFrame }
        let source = try first.target(in: scan)
        switch cue {
        case .that, .thisOne:
            guard eligible.count == 1 else { throw TargetRefusal.ambiguous }
            // A follow-up "move it here" may refer back to this source.
            lastCue = time
            return ReferenceEvidence(revision: revision, source: source, destination: nil)
        case .moveItHere:
            guard eligible.count == 2 else { throw TargetRefusal.missing }
            guard first.ref != last.ref else { throw TargetRefusal.ambiguous }
            let destination = try last.target(in: scan)
            self = Self()
            return ReferenceEvidence(revision: revision, source: source, destination: destination)
        }
    }

    private static func uniqueHit(_ point: CGPoint, in scan: DesktopObservation) throws -> AXElementSnapshot {
        guard point.x.isFinite, point.y.isFinite else { throw TargetRefusal.outsideWindow }
        let hits = scan.elements.filter { $0.pointingBounds?.contains(point) == true }
        guard let hit = hits.first else { throw TargetRefusal.missing }
        guard hits.count == 1 else { throw TargetRefusal.ambiguous }
        return hit
    }
}

extension AXElementSnapshot {
    var pointingBounds: CGRect? {
        guard frame.count == 4, frame.allSatisfy(\.isFinite), frame[2] > 0, frame[3] > 0 else { return nil }
        return CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
    }
}
