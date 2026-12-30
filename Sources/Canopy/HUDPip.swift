import CanopyCore
import SwiftUI

/// Pip moving on its own: short looks around with long rests between them.
/// Holds one still pose with Reduce Motion.
struct MovingPip: View {
    let motion: PipMotion
    var width: CGFloat = 56
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias ClockState = SwiftUI.State<TimeInterval>
    @ClockState private var elapsed: TimeInterval = 0

    var body: some View {
        PipMotionPortrait(motion: motion, pose: motion.pose(at: elapsed, reduceMotion: reduceMotion), width: width)
            .task(id: reduceMotion) {
                guard !reduceMotion else { return }
                let start = ContinuousClock.now
                while !Task.isCancelled {
                    let elapsedTime = start.duration(to: .now).components
                    let time = Double(elapsedTime.seconds) + Double(elapsedTime.attoseconds) / 1e18
                    elapsed = time
                    let delay = motion.pose(at: time).nextUpdate
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
            }
    }
}

/// The look never changes on this clock. Only the pose changes.
struct PipMotion {
    let look: MascotExpression
    private let turn: CGFloat
    private let tilt: CGFloat
    private let dip: CGFloat
    /// The pose it starts in and holds when still: 0 ahead, 1 turned, 2 down.
    private let first: Int
    private let pace: Double

    /// Nil for listening and thinking, which move with the sound and the bubbles.
    init?(look: MascotExpression) {
        self.look = look
        switch look {
        case .idle:            (turn, tilt, dip, first, pace) = (0.41, 5, 0.43, 0, 1.18)
        case .working:         (turn, tilt, dip, first, pace) = (-0.56, -6, 0.64, 0, 0.89)
        case .guiding:         (turn, tilt, dip, first, pace) = (-0.52, -6, -0.34, 1, 1.02)
        case .watching:        (turn, tilt, dip, first, pace) = (0.24, 2, 0.52, 2, 1.7)
        case .waitingApproval: (turn, tilt, dip, first, pace) = (0.86, -10, 0.9, 2, 1.04)
        case .stopped:         (turn, tilt, dip, first, pace) = (-0.54, 6, 0.65, 0, 1.31)
        case .unverified:      (turn, tilt, dip, first, pace) = (0.71, 9, 0.23, 1, 0.98)
        case .blocked:         (turn, tilt, dip, first, pace) = (-0.64, 4, 0.41, 0, 1.09)
        case .done:            (turn, tilt, dip, first, pace) = (0.47, -5, -0.21, 0, 0.94)
        case .noModel:         (turn, tilt, dip, first, pace) = (0.36, 7, 0.3, 1, 1.5)
        case .listening, .thinking: return nil
        }
    }

    init?(_ activity: HUDActivity) { self.init(look: activity.look) }

    var stillPose: Pose { pose(at: 0, reduceMotion: true) }

    struct Pose: Equatable {
        var yaw, pitch, roll, down, turned, leadX, leadY, squash, blink, wink, scan: CGFloat
        var nextUpdate: TimeInterval
    }

    func pose(at elapsed: TimeInterval, reduceMotion: Bool = false) -> Pose {
        // Alternate the length of rests on successive passes. Each leg has a
        // still interval followed by a gaze lead, a turn and a small settle.
        let lengths = [3.2, 3.85, 3.45, 4.15, 3.25, 4.1]
        let period = lengths.reduce(0, +)
        var clock = reduceMotion ? 0 : (max(0, elapsed) / pace).truncatingRemainder(dividingBy: period)
        var leg = 0
        while leg < lengths.count - 1 && clock >= lengths[leg] {
            clock -= lengths[leg]
            leg += 1
        }
        let rest = lengths[leg] - 1.45
        let time = (clock - rest) / 1.45
        func ease(_ value: Double) -> CGFloat {
            let x = min(1, max(0, value))
            return x * x * (3 - 2 * x)
        }
        func pulse(_ t: Double, _ start: Double, _ peak: Double, _ end: Double) -> CGFloat {
            ease((t - start) / (peak - start)) * (1 - ease((t - peak) / (end - peak)))
        }
        let from = (first + leg) % 3
        let to = (from + 1) % 3
        let blend = ease((time - 0.08) / 0.77)
        let gaze = ease(time / 0.45)
        func weight(_ index: Int) -> CGFloat {
            (from == index ? 1 - blend : 0) + (to == index ? blend : 0)
        }
        let b = weight(1), c = weight(2)
        let rollDown: CGFloat = look == .unverified ? -6 : look == .done ? 7 : look == .waitingApproval ? 3 : 0
        let settle = pulse(time, 0.53, 0.8, 1)
        let direction: CGFloat = (to == 1 ? 1 : 0) - (from == 1 ? 1 : 0)
        let vertical: CGFloat = (to == 2 ? 1 : 0) - (from == 2 ? 1 : 0)
        let scan = look == .working ? pulse(time, 0, 0.23, 0.54) - pulse(time, 0.46, 0.72, 1) : 0
        let wink = look == .done && from == 1 && leg < 3
        let winkAmount = wink ? pulse(clock, 0.36, 0.6, 1.19) : 0
        let delay = wink && clock < 1.19 ? 0.36 - clock : rest - clock
        return Pose(yaw: turn * b - 0.15 * c, pitch: dip * c + (look == .waitingApproval ? -0.17 : 0.1) * b,
                    roll: (tilt * b + rollDown * c) * (1 + 0.07 * settle), down: c, turned: b,
                    leadX: (gaze - blend) * turn * direction * 5,
                    leadY: (gaze - blend) * dip * vertical * 3,
                    squash: 0.026 * settle + (look == .waitingApproval ? 0.036 * weight(0) : 0),
                    blink: leg.isMultiple(of: 2) ? pulse(time, 0.19, 0.26, 0.35) : 0,
                    wink: winkAmount, scan: scan * 1.65, nextUpdate: max(1.0 / 30, delay * pace))
    }
}
