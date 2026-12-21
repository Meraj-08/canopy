import SwiftUI

/// Only the assistant button has autonomous motion. Setup and workspace artwork
/// continue to use CanopyHUDCloud, including its existing practice illustrations.
struct MovingPip: View {
    let motion: PipMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias ClockState = SwiftUI.State<TimeInterval>
    @ClockState private var elapsed: TimeInterval = 0

    var body: some View {
        PipMotionPortrait(motion: motion, pose: motion.pose(at: elapsed, reduceMotion: reduceMotion))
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

/// The activity never changes on this clock. Only the pose changes.
struct PipMotion {
    let activity: HUDActivity
    private let turn: CGFloat
    private let tilt: CGFloat
    private let dip: CGFloat
    private let first: Int
    private let pace: Double

    init?(_ activity: HUDActivity) {
        self.activity = activity
        switch activity {
        case .idle:       (turn, tilt, dip, first, pace) = (0.41, 5, 0.43, 0, 1.18)
        case .working:    (turn, tilt, dip, first, pace) = (-0.56, -6, 0.64, 0, 0.89)
        case .waiting:    (turn, tilt, dip, first, pace) = (0.86, -10, 0.9, 2, 1.04)
        case .stopped:    (turn, tilt, dip, first, pace) = (-0.54, 6, 0.65, 0, 1.31)
        case .blocked:    (turn, tilt, dip, first, pace) = (-0.64, 4, 0.41, 0, 1.09)
        case .unverified: (turn, tilt, dip, first, pace) = (0.71, 9, 0.23, 1, 0.98)
        case .finished:   (turn, tilt, dip, first, pace) = (0.47, -5, -0.21, 0, 0.94)
        default: return nil
        }
    }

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
        let rollDown: CGFloat = activity == .unverified ? -6 : activity == .finished ? 7 : activity == .waiting ? 3 : 0
        let settle = pulse(time, 0.53, 0.8, 1)
        let direction: CGFloat = (to == 1 ? 1 : 0) - (from == 1 ? 1 : 0)
        let vertical: CGFloat = (to == 2 ? 1 : 0) - (from == 2 ? 1 : 0)
        let scan = activity == .working ? pulse(time, 0, 0.23, 0.54) - pulse(time, 0.46, 0.72, 1) : 0
        let wink = activity == .finished && from == 1 && leg < 3
        let winkAmount = wink ? pulse(clock, 0.36, 0.6, 1.19) : 0
        let delay = wink && clock < 1.19 ? 0.36 - clock : rest - clock
        return Pose(yaw: turn * b - 0.15 * c, pitch: dip * c + (activity == .waiting ? -0.17 : 0.1) * b,
                    roll: (tilt * b + rollDown * c) * (1 + 0.07 * settle), down: c, turned: b,
                    leadX: (gaze - blend) * turn * direction * 5,
                    leadY: (gaze - blend) * dip * vertical * 3,
                    squash: 0.026 * settle + (activity == .waiting ? 0.036 * weight(0) : 0),
                    blink: leg.isMultiple(of: 2) ? pulse(time, 0.19, 0.26, 0.35) : 0,
                    wink: winkAmount, scan: scan * 1.65, nextUpdate: max(1.0 / 30, delay * pace))
    }
}

struct PipMotionPortrait: View {
    let motion: PipMotion
    let pose: PipMotion.Pose
    private var activity: HUDActivity { motion.activity }

    var body: some View {
        let fit = 1 - abs(pose.roll) * 0.009
        ZStack {
            CloudBody(crownShift: pose.yaw * 3.25)
                .shadow(color: .black.opacity(0.24), radius: 1.7, y: 1.1)
                .compositingGroup()
                .opacity(0.9)
            Canvas { context, _ in drawFace(&context) }
        }
        .frame(width: 56, height: 42)
        .scaleEffect(x: fit * (1 - 0.055 * pose.yaw * pose.yaw),
                     y: fit * (1 - pose.squash - 0.046 * abs(pose.pitch)))
        .rotationEffect(.degrees(pose.roll))
        .offset(y: pose.down * (activity == .waiting ? 1.4 : 0.7) + pose.squash * 14)
    }

    private func drawFace(_ c: inout GraphicsContext) {
        let work = activity == .working, wait = activity == .waiting
        let done = activity == .finished, stop = activity == .stopped
        let b = pose.turned, down = pose.down
        let baseX: CGFloat = activity == .unverified ? 1.4 : activity == .blocked ? -0.6 : 0
        let baseY: CGFloat = stop ? 1 : activity == .blocked ? 0.65 : wait ? 0.3 : 0
        c.translateBy(x: 28.75 + 10 * pose.yaw + pose.leadX + baseX - down * 0.95,
                      y: 24.1 + pose.pitch * 4.8 + pose.leadY + baseY - (wait ? b : 0))
        c.scaleBy(x: 1 - 0.18 * pose.yaw * pose.yaw, y: 1 - 0.09 * pose.pitch * pose.pitch)
        let ink = Color(red: 0.165, green: 0.133, blue: 0.149)
        let frame = Color(red: 0.32, green: 0.16, blue: 0.23)
        func line(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat,
                  _ bend: CGFloat, _ width: CGFloat = 1.38, _ color: Color = Color(red: 0.165, green: 0.133, blue: 0.149)) {
            var p = Path()
            p.move(to: CGPoint(x: x, y: y))
            p.addQuadCurve(to: CGPoint(x: endX, y: endY),
                           control: CGPoint(x: (x + endX) / 2, y: (y + endY) / 2 + bend))
            c.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
        let height: CGFloat
        switch activity {
        case .waiting: height = 4.6 + 3.1 * b + 1.7 * down
        case .blocked: height = 5.8
        case .unverified: height = 6.1
        case .working, .finished: height = 6.8
        default: height = 7.1
        }
        for side: CGFloat in [-1, 1] {
            let lens = side * 6.5
            let x = work ? lens + pose.scan : side * 4.8
            let y = -side * pose.yaw * 0.44
            let far = 1 - side * pose.yaw * 0.145
            let openness = stop ? 0 : done ? b * (1 - (side > 0 ? pose.wink : 0)) : 1 - pose.blink
            let h = height * far * openness
            if h < 2 {
                line(x - 2.35, y, x + 2.35, y, done ? -3.85 : stop ? 1.95 : 0, 2.02)
            } else {
                let eye = CGRect(x: x - 2 * far, y: y - h / 2, width: 4 * far, height: h)
                let colors = Gradient(colors: [Color(white: 0.12), Color(white: 0.22), Color(white: 0.12)])
                c.fill(Path(roundedRect: eye, cornerRadius: min(h / 2, 2 * far)),
                       with: .linearGradient(colors, startPoint: eye.origin, endPoint: CGPoint(x: x, y: eye.maxY)))
            }
            if work {
                let rect = CGRect(x: lens - 5.55, y: -5.55, width: 11.1, height: 11.1)
                let path = Path(ellipseIn: rect)
                c.fill(path, with: .color(.white.opacity(0.12)))
                c.stroke(path, with: .color(frame), lineWidth: 1.28)
                line(lens - 3.7, -1, lens - 1.8, -3.4, -0.48, 1.03, .white.opacity(0.85))
            } else if activity == .blocked {
                line(x - side * 2, -6.5, x + side * 2.3, -4.5, 1)
            } else if activity == .unverified || (wait && side > 0) {
                let lift = wait ? b + down : 1
                let top: CGFloat = side > 0 ? -8 : -6
                line(x - 2, top, x + 2, top, side > 0 ? -1.9 : 0.4, 1.35, ink.opacity(lift))
            } else if wait {
                line(x - 2, -6, x + 2, -6, -1.15, 1.2, ink.opacity(down))
            }
        }
        switch activity {
        case .working: line(-1, 0, 1, 0, -1.5, 1.3, frame)
        case .waiting: line(-1.7, 4.9, 1.7, 4.9, 0.6, 1.28, ink.opacity(down))
        case .stopped: line(-1.8, 5.45, 1.8, 5.45, 0)
        case .blocked: line(-2.7, 6, 2.7, 6, -3)
        case .unverified: line(-2, 6, 2.1, 5, 0.35)
        case .finished:
            line(-3.35, 5.3, 3.35, 5.3, 5.6, 1.85, ink.opacity(1 - down))
            c.fill(Path(ellipseIn: CGRect(x: -3, y: 3.3, width: 6, height: 5.2)), with: .color(ink.opacity(down)))
        default: break
        }
    }
}
