import Foundation

/// Process-local only. A reconnect must acknowledge exactly the revocations
/// it was sent, without dropping a Stop that arrived during the handshake.
struct DrivePause {
    static let lifetime: Duration = .seconds(1800)
    private(set) var id: UUID?
    private(set) var reviewing = false
    private(set) var revoked: Set<UUID> = []
    private var started: ContinuousClock.Instant?
    private var resuming: UUID?
    var isResuming: Bool { resuming != nil }

    mutating func stop() {
        if let id { revoked.insert(id) }
        if let resuming { revoked.insert(resuming) }
        id = nil
        resuming = nil
        started = nil
        reviewing = false
    }

    mutating func hold(_ token: UUID, now: ContinuousClock.Instant = .now) {
        stop()
        guard !revoked.contains(token) else { return }
        id = token
        started = now
    }

    mutating func allowsResume(confirmed: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        guard let started, id != nil else { return false }
        if now - started >= Self.lifetime { stop(); return false }
        if now - started < .seconds(300) { return true }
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
