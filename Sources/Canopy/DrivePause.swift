import Foundation
import CanopyBrainClient

/// Process-local only. A reconnect must acknowledge exactly the revocations
/// it was sent, without dropping a Stop that arrived during the handshake.
struct DrivePause {
    struct PlacementReview: Equatable {
        let checkpoint: UUID
        let target: TaskStep.Placement
        let request: String

        init?(checkpoint: UUID?, steps: [TaskStep], correction: String?) {
            guard let checkpoint, steps.count == 2, steps[0].state == "verified", steps[0].done,
                  !steps[1].done, let target = steps[1].placement, target.window > 0,
                  correction != nil || target.redirected else { return nil }
            self.checkpoint = checkpoint
            self.target = target
            request = correction ?? steps[1].request
        }
    }

    private(set) var placementReview: PlacementReview?
    private static let reviewAfter: Duration = .seconds(300)
    static let lifetime: Duration = .seconds(1800)
    private(set) var id: UUID?
    private(set) var needsCanvasProof = false
    private(set) var reviewing = false
    private(set) var revoked: Set<UUID> = []
    private var started: ContinuousClock.Instant?
    private var resuming: UUID?
    var isResuming: Bool { resuming != nil }

    mutating func stop() {
        if let id { revoked.insert(id) }
        if let resuming { revoked.insert(resuming) }
        needsCanvasProof = false
        id = nil
        resuming = nil
        started = nil
        reviewing = false
        placementReview = nil
    }

    mutating func hold(_ token: UUID, needsCanvasProof: Bool = false, now: ContinuousClock.Instant = .now) {
        stop()
        guard !revoked.contains(token) else { return }
        self.needsCanvasProof = needsCanvasProof
        id = token
        started = now
    }

    var acceptsSpokenResume: Bool {
        guard let started, id != nil else { return false }
        return !needsCanvasProof && !reviewing && ContinuousClock.now - started < Self.reviewAfter
    }

    mutating func allowsResume(confirmed: Bool, placement: PlacementReview? = nil,
                               now: ContinuousClock.Instant = .now) -> Bool {
        guard let started, id != nil else { return false }
        if now - started >= Self.lifetime { stop(); return false }
        if let placement {
            guard placement.checkpoint == id else { return false }
            if confirmed && reviewing && placementReview == placement { return true }
            reviewing = true
            placementReview = placement
            return false
        }
        guard placementReview == nil else { return false }
        if now - started < Self.reviewAfter { return true }
        if confirmed && reviewing { return true }
        reviewing = true
        return false
    }

    mutating func beginResume() {
        resuming = id
        id = nil
        started = nil
        reviewing = false
        placementReview = nil
    }

    mutating func resumed() { resuming = nil }
    mutating func acknowledge(_ sent: Set<UUID>) { revoked.subtract(sent) }
}
