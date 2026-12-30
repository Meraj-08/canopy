import CoreGraphics
import CryptoKit
import Foundation
import os

/// Random handle to one local post-decision observation. No AX or image data on the wire.
struct MotionEvidence: Sendable {
    let id = UUID()
    let window: UInt32
    let generation: UInt64
    let deadline: ContinuousClock.Instant
}

/// The connection invalidates the response on the next frame or disconnect.
/// Take the signature and commit under one fence, without holding it over AX or input.
final class SignedMotion: Sendable {
    let evidence: MotionEvidence
    private let command = OSAllocatedUnfairLock<(UUID, Double)?>(initialState: nil)

    private let scope: String

    init(_ evidence: MotionEvidence, scope: String) {
        self.evidence = evidence
        self.scope = scope
    }

    func accept(_ data: [String: Any], receipt: MotionReceipt, token: String) -> Bool {
        guard !token.isEmpty, let check = receipt.request, data.count == 3,
              let id = data["command"] as? String, let uuid = UUID(uuidString: id),
              id == uuid.uuidString.lowercased(), let until = data["until"] as? String,
              let ms = Int64(until), String(ms) == until, Double(ms) / 1000 > Date().timeIntervalSince1970,
              let proof = data["proof"] as? String else { return false }
        let payload = ["canopy move once v1", receipt.session, receipt.task, receipt.command, check, scope,
                       evidence.id.uuidString.lowercased(), String(evidence.window), String(evidence.generation),
                       id, until].joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: SymmetricKey(data: Data(token.utf8)))
        guard mac.map({ String(format: "%02x", $0) }).joined() == proof else { return false }
        command.withLock { $0 = (uuid, Double(ms) / 1000) }
        return true
    }

    func invalidate() { command.withLock { $0 = nil } }
    var id: UUID? { command.withLock { $0?.0 } }

    func commit(_ id: UUID, gate: LiveExecutionAuthority, revision: UInt64, original: String) -> Bool {
        command.withLock { pending in
            defer { pending = nil }
            guard let (active, expiry) = pending, active == id else { return false }
            return gate.commitOnce(id, revision: revision, deadline: evidence.deadline,
                                   expiresAt: expiry, replacing: original)
        }
    }
}

@MainActor
struct MotionDestination {
    let goal: CGPoint
    let scope: WindowCaptureScope
    let generation: UInt64
    let sameHit: @MainActor (MotionAXReader) -> Bool

    var question: ActionConfirmation {
        let x = Int(goal.x - scope.bounds.minX), y = Int(goal.y - scope.bounds.minY)
        let maximum = Int(BoundedMotionPolicy.maxAllowedStepDeltaPt)
        return ActionConfirmation(app: scope.bundle, title: MotionPointer.title,
            detail: "Target (\(x), \(y)) points from the top left of this shared window. Move up to \(maximum) points once. No click.",
            reason: "Take one more local screenshot to verify the target. No image or target details are shared.",
            everyday: true)
    }
}

@MainActor
package struct MotionPointer {
    package nonisolated static let title = "Move the pointer to the rechecked target"
    let transport: any NativeEventTransport
    let permitted: () -> Bool

    package init() {
        transport = LiveCGEventTransport()
        permitted = { CGPreflightPostEventAccess() }
    }

    #if DEBUG
    init(simulated: RecordingEventTransport) {
        transport = simulated
        permitted = { true }
    }
    #endif

    func post(_ destination: MotionDestination, commit: () -> Bool) -> CGPoint? {
        let goal = destination.goal
        guard permitted(), let start = transport.currentCursorLocation(),
              hypot(start.x - goal.x, start.y - goal.y) > 0.5,
              LocalMovementDecisionEngine.permitsStep(from: start, to: goal, traveled: 0,
                  bounds: destination.scope.bounds, policy: BoundedMotionPolicy()),
              commit() else { return nil }
        transport.post(.mouseMoved(point: goal, tag: LiveCGEventDriver.defaultMagicTag))
        return start
    }

    /// HID delivery can lag the post. Only an unchanged cursor is evidence
    /// that the event may still be queued. Never correct an unexpected move.
    func arrived(_ destination: MotionDestination, from start: CGPoint, until deadline: ContinuousClock.Instant,
                 current: () -> Bool) async -> Bool {
        let end = min(deadline, ContinuousClock.now + .milliseconds(100))
        while !Task.isCancelled && .now < end && current() {
            guard let point = transport.currentCursorLocation(), .now < end,
                  destination.scope.bounds.contains(point) else { return false }
            if hypot(point.x - destination.goal.x, point.y - destination.goal.y) <= 0.5 { return true }
            guard point == start else { return false }
            do { try await Task.sleep(until: min(end, .now + .milliseconds(8)), clock: .continuous) }
            catch { return false }
        }
        return false
    }
}

/// All rectangles are in top-left screen points, except the button, relative to the card.
package struct MotionPlacement {
    package let goal: CGPoint
    let bounds: CGRect

    package func origin(size: CGSize, button: CGRect, visible: CGRect) -> CGPoint? {
        guard visible.width >= size.width, visible.height >= size.height,
              CGRect(origin: .zero, size: size).contains(button), button.width > 12, button.height > 12,
              bounds.contains(goal) else { return nil }
        // Prefer the middle of the real click surface. At the edge of a display
        // a smaller part of the button may still be reachable inside the window.
        let inner = button.insetBy(dx: 6, dy: 6)
        for x in [button.midX, inner.minX, inner.maxX] {
            for y in [button.midY, inner.minY, inner.maxY] {
                let reachable = CGRect(x: visible.minX + x, y: visible.minY + y,
                                       width: visible.width - size.width, height: visible.height - size.height)
                    .intersection(bounds.insetBy(dx: 2, dy: 2))
                guard !reachable.isNull else { continue }
                // Leave a small real displacement even for a click at the center.
                let desired = goal.y < bounds.midY ? goal.y + 8 : goal.y - 8
                let click = CGPoint(x: min(max(goal.x, reachable.minX), reachable.maxX),
                                    y: min(max(desired, reachable.minY), reachable.maxY))
                guard hypot(click.x - goal.x, click.y - goal.y) > 1,
                      LocalMovementDecisionEngine.permitsStep(from: click, to: goal, traveled: 0,
                          bounds: bounds, policy: BoundedMotionPolicy()) else { continue }
                return CGPoint(x: click.x - x, y: click.y - y)
            }
        }
        return nil
    }
}
