import Foundation

/// Process-local only. A reconnect must acknowledge exactly the revocations
/// it was sent, without dropping a Stop that arrived during the handshake.
struct DrivePause {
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

    mutating func allowsResume(confirmed: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        guard let started, id != nil else { return false }
        if now - started >= Self.lifetime { stop(); return false }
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
    }

    mutating func resumed() { resuming = nil }
    mutating func acknowledge(_ sent: Set<UUID>) { revoked.subtract(sent) }
}
