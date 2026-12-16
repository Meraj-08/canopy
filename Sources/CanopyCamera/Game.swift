import Foundation
import CoreGraphics

enum Throw: String, CaseIterable, Sendable {
    case rock, paper, scissors

    func beats(_ other: Throw) -> Bool {
        switch (self, other) {
        case (.rock, .scissors), (.scissors, .paper), (.paper, .rock): true
        default: false
        }
    }
}

struct Score {
    private(set) var player = 0
    private(set) var computer = 0
    private(set) var draws = 0

    mutating func play(_ hand: Throw, against opponent: Throw) -> String {
        if hand == opponent {
            draws += 1
            return "Draw"
        }
        if hand.beats(opponent) {
            player += 1
            return "You win"
        }
        computer += 1
        return "Canopy wins"
    }
}

/// Classify only the four non-thumb fingers. All positions use image pixels.
/// Angles and distances relative to the wrist work for either hand or rotation.
struct Finger {
    let base: CGPoint
    let middle: CGPoint
    let tip: CGPoint

    func extended(from wrist: CGPoint) -> Bool? {
        let a = CGPoint(x: middle.x - base.x, y: middle.y - base.y)
        let b = CGPoint(x: tip.x - middle.x, y: tip.y - middle.y)
        let lengths = hypot(a.x, a.y) * hypot(b.x, b.y)
        let reach = hypot(middle.x - wrist.x, middle.y - wrist.y)
        guard lengths > 0, reach > 0 else { return nil }
        let straightness = (a.x * b.x + a.y * b.y) / lengths
        let ratio = hypot(tip.x - wrist.x, tip.y - wrist.y) / reach
        if straightness > 0.68 && ratio > 1.12 { return true }
        if ratio < 1.03 || straightness < 0.15 { return false }
        return nil
    }

    /// Input order is index, middle, ring and little.
    static func classify(_ fingers: [Finger], wrist: CGPoint) -> Throw? {
        guard fingers.count == 4 else { return nil }
        let flags = fingers.compactMap { $0.extended(from: wrist) }
        switch flags {
        case [false, false, false, false]: return .rock
        case [true, true, true, true]: return .paper
        case [true, true, false, false]: return .scissors
        default: return nil
        }
    }
}

/// Require consecutive frames with a recent final observation.
struct PoseWindow {
    private var candidate: Throw?
    private var count = 0
    private var latest: ContinuousClock.Instant?

    mutating func observe(_ value: Throw?, at time: ContinuousClock.Instant) {
        if candidate != value || latest.map({ $0.duration(to: time) > .milliseconds(280) }) != false {
            count = 0
        }
        candidate = value
        latest = time
        count += 1
    }

    func stable(at time: ContinuousClock.Instant) -> Throw? {
        guard count >= 3, let latest, time >= latest, latest.duration(to: time) <= .milliseconds(300)
        else { return nil }
        return candidate
    }
}
