import Foundation

/// Positive offsets move the HUD down in screen space.
struct HUDTransition {
    enum Direction {
        case reveal, dismiss

        var duration: TimeInterval { self == .reveal ? 0.24 : 0.12 }
        var end: Pose { self == .reveal ? .rest : .lowered }
    }

    struct Pose: Equatable {
        var offset: CGFloat
        var scale: CGFloat
        var opacity: Double

        static let rest = Self(offset: 0, scale: 1, opacity: 1)
        static let lowered = Self(offset: 14, scale: 0.96, opacity: 0)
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
            let overshoot = Pose(offset: -0.8, scale: 1.003, opacity: 1)
            return interpolate(from: start, to: overshoot, travel: travel, fade: min(1, 3 * t))
        }
        let t = (progress - 0.72) / 0.28
        let overshoot = Pose(offset: -0.8, scale: 1.003, opacity: 1)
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
