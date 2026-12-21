import AppKit

struct AssistantDockFlight {
    struct Pose: Equatable {
        let center: CGPoint
        let scale: CGFloat

        var frame: CGRect {
            CGRect(x: center.x - 36, y: center.y - 28.5, width: 72, height: 57)
        }
    }

    let start: Pose
    let end: Pose
    let revealing: Bool

    var duration: TimeInterval {
        let distance = hypot(end.center.x - start.center.x, end.center.y - start.center.y)
        return min(0.38, max(0.09, 0.10 + distance / 4_800))
    }

    func pose(at elapsed: TimeInterval) -> Pose {
        let t = min(1, max(0, elapsed / duration))
        let travel = revealing ? 1 - pow(1 - t, 1.8) : pow(t, 1.65)
        return Pose(center: CGPoint(x: start.center.x + (end.center.x - start.center.x) * travel,
                                    y: start.center.y + (end.center.y - start.center.y) * travel),
                    scale: start.scale + (end.scale - start.scale) * travel)
    }

    @MainActor
    func play(reduceMotion: () -> Bool, update: (Pose) -> Void) async -> Bool {
        let startTime = ContinuousClock.now
        while !Task.isCancelled {
            if reduceMotion() { return true }
            let elapsed = startTime.duration(to: .now).components
            let time = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            if time >= duration {
                update(end)
                // Keep the converged tile visible for one compositing interval.
                do { try await Task.sleep(for: .milliseconds(17)) } catch { return false }
                return !Task.isCancelled
            }
            update(pose(at: time))
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return false }
        }
        return false
    }
}

/// A decorative panel has no Dock tile and can overlap the real Dock tile.
@MainActor
final class AssistantFlightPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
