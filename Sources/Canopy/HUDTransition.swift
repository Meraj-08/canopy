import Foundation

/// Positive offsets move the HUD down in screen space.
struct HUDTransition {
    enum Direction {
        case reveal, dismiss

        var duration: TimeInterval { self == .reveal ? 0.22 : 0.11 }
        var end: Pose { self == .reveal ? .rest : .lowered }
    }

    struct Pose: Equatable {
        var offset: CGFloat
        var scale: CGFloat
        var opacity: Double

        static let rest = Self(offset: 0, scale: 1, opacity: 1)
        static let lowered = Self(offset: 60, scale: 0.94, opacity: 0)
        static let arrival = Self(offset: lowered.offset, scale: lowered.scale, opacity: 0.82)

        func windowFrame(at rest: CGRect, downwardRoom: CGFloat = 60) -> CGRect {
            let travel = min(Self.lowered.offset, max(0, downwardRoom))
            let displacement = offset > 0 ? offset * travel / Self.lowered.offset : offset
            return rest.offsetBy(dx: 0, dy: -displacement)
        }
    }

    let direction: Direction
    let start: Pose

    func pose(at elapsed: TimeInterval) -> Pose {
        let progress = min(1, max(0, elapsed / direction.duration))
        if direction == .dismiss {
            let travel = progress * progress
            let fade = max(0, (progress - 0.58) / 0.42)
            return interpolate(from: start, to: .lowered, travel: travel, fade: fade)
        }
        if progress < 0.72 {
            let t = progress / 0.72
            let travel = 1 - pow(1 - t, 3)
            let overshoot = Pose(offset: -2, scale: 1.005, opacity: 1)
            return interpolate(from: start, to: overshoot, travel: travel, fade: min(1, 3 * t))
        }
        let t = (progress - 0.72) / 0.28
        let overshoot = Pose(offset: -2, scale: 1.005, opacity: 1)
        return interpolate(from: overshoot, to: .rest, travel: t * t * (3 - 2 * t), fade: 1)
    }

    /// Returns false if replaced. Cancellation never applies a terminal pose.
    @MainActor
    func play(reduceMotion: () -> Bool, update: (Pose) -> Void) async -> Bool {
        let start = ContinuousClock.now
        while !Task.isCancelled {
            let elapsed = start.duration(to: .now).components
            let time = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            if reduceMotion() || time >= direction.duration {
                update(direction.end)
                return true
            }
            update(pose(at: time))
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return false }
        }
        return false
    }

    private func interpolate(from: Pose, to: Pose, travel: Double, fade: Double) -> Pose {
        Pose(offset: from.offset + (to.offset - from.offset) * travel,
             scale: from.scale + (to.scale - from.scale) * travel,
             opacity: from.opacity + (to.opacity - from.opacity) * fade)
    }
}
