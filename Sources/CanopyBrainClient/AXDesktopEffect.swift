import Foundation

/// Called after grant consumption and permit verification. The only retry here
/// is a bounded read, never the input itself.
@MainActor
enum AXDesktopEffect {
    static func apply(_ action: DesktopAction, authority: LiveExecutionAuthority, evidence: String,
                      reviewDeadline: ContinuousClock.Instant? = nil,
                      pace: CursorSpeedPreset = .quick,
                      sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                      current: () -> Bool, ready: () -> Bool, hold: () -> DesktopResult? = { nil },
                      write: () -> Bool, readback: () -> Bool) async -> DesktopResult {
        guard let turn = authority.activeRevision, !authority.hasUnresolvedWrite,
              current(), ready(), reviewDeadline.map({ ContinuousClock.now < $0 }) ?? true else {
            return .refused("Action expired, stopped or target changed. Review the current target.")
        }
        guard await pace.pauseBeforeAction(using: sleep), authority.activeRevision == turn,
              !authority.hasUnresolvedWrite, current(), ready(),
              reviewDeadline.map({ ContinuousClock.now < $0 }) ?? true else {
            return .refused("Action expired, stopped or target changed. Review the current target.")
        }
        if let refusal = hold() { return refusal }
        guard let permit = action.permit,
              permit.cmdID == action.id, permit.expiresAt > Date().timeIntervalSince1970,
              authority.activeRevision == turn, authority.commitWrite() else {
            return .refused("Action expired, stopped or target changed. Review the current target.")
        }
        guard write() else { return .failure("Delivery uncertain. Inspect the target before retrying.") }
        let written = ContinuousClock.now
        let deadline = written + .milliseconds(600)
        while !Task.isCancelled, authority.activeRevision == turn, .now < deadline, current() {
            let matched = readback()
            guard current(), authority.activeRevision == turn, !Task.isCancelled, .now < deadline else { break }
            if matched {
                var result = DesktopResult.success(evidence)
                result.appResponseMs = (ContinuousClock.now - written) / .milliseconds(1)
                return result
            }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { break }
        }
        return .failure("Effect unverified. Inspect the target before retrying.")
    }

    static func scroll(_ action: DesktopAction, authority: LiveExecutionAuthority,
                       pace: CursorSpeedPreset = .quick,
                       sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                       current: () -> Bool, hold: () -> DesktopResult? = { nil },
                       read: () -> Double?, write: (Double) -> Bool) async -> DesktopResult {
        guard action.kind == "scroll", let dy = action.args.dy, dy != 0,
              (-4000...4000).contains(dy), action.args.dx == 0,
              current(), let old = read(), (0...1).contains(old) else {
            return .refused("A readable vertical scrollbar in the intended window is required")
        }
        let value = min(1, max(0, old - Double(dy) / 2000))
        guard value != old else { return .refused("Already at the scroll boundary") }
        return await apply(action, authority: authority, evidence: "AX scrollbar moved in requested direction",
                           pace: pace, sleep: sleep,
                           current: current, ready: { read() == old }, hold: hold, write: { write(value) }) {
            guard let actual = read(), (0...1).contains(actual) else { return false }
            return dy > 0 ? actual < old : actual > old
        }
    }
}
