import Testing
import CoreGraphics
import Foundation
@testable import CanopyCamera

struct GameTests {
    private func fingers(_ pattern: [Bool]) -> [Finger] {
        pattern.enumerated().map { i, extended in
            let x = CGFloat(i * 10 - 15)
            return Finger(base: CGPoint(x: x, y: 30), middle: CGPoint(x: x, y: 45),
                          tip: CGPoint(x: x, y: extended ? 60 : 32))
        }
    }

    @Test func recognizeShapesAndAbstain() {
        let flat = fingers([true, true, true, true])
        let victory = fingers([true, true, false, false])
        #expect(Finger.classify(flat, wrist: .zero) == .paper)
        #expect(Finger.classify(victory, wrist: .zero) == .scissors)
        #expect(Finger.classify(fingers([false, false, false, false]), wrist: .zero) == .rock)
        #expect(Finger.classify(fingers([false, true, false, true]), wrist: .zero) == nil)
        #expect(Finger.classify(Array(victory.dropLast()), wrist: .zero) == nil)
        #expect(Finger.classify(Array(repeating: Finger(base: .zero, middle: .zero, tip: .zero), count: 4),
                                wrist: .zero) == nil)
    }

    @Test func scoreAllMatchups() {
        var score = Score()
        for (winner, loser) in [(Throw.rock, Throw.scissors), (.paper, .rock), (.scissors, .paper)] {
            let win = score.play(winner, against: loser)
            let loss = score.play(loser, against: winner)
            let draw = score.play(winner, against: winner)
            #expect(win == "You win")
            #expect(loss == "Canopy wins")
            #expect(draw == "Draw")
        }
        #expect(score.player == 3)
        #expect(score.computer == 3)
        #expect(score.draws == 3)
    }

    @Test func rejectStaleOrChangingPoses() {
        var tracker = PoseWindow()
        let now = ContinuousClock.now
        tracker.observe(.rock, at: now)
        tracker.observe(.rock, at: now + .milliseconds(100))
        #expect(tracker.stable(at: now + .milliseconds(100)) == nil)
        tracker.observe(.rock, at: now + .milliseconds(200))
        #expect(tracker.stable(at: now + .milliseconds(200)) == .rock)
        #expect(tracker.stable(at: now + .milliseconds(501)) == nil)
        tracker.observe(.rock, at: now + .milliseconds(600))
        #expect(tracker.stable(at: now + .milliseconds(600)) == nil)
        tracker.observe(nil, at: now + .milliseconds(700))
        tracker.observe(.scissors, at: now + .milliseconds(800))
        #expect(tracker.stable(at: now + .milliseconds(800)) == nil)
    }
}

extension GameTests {
    @Test func countAllFiveFingersAndMirror() {
        let open = Finger(base: CGPoint(x: -12, y: 10), middle: CGPoint(x: -23, y: 13),
                          tip: CGPoint(x: -35, y: 17))
        let closed = Finger(base: open.base, middle: CGPoint(x: -16, y: 20),
                            tip: CGPoint(x: -4, y: 25))
        func mirror(_ f: Finger) -> Finger {
            func flip(_ p: CGPoint) -> CGPoint { CGPoint(x: -p.x, y: p.y) }
            return Finger(base: flip(f.base), middle: flip(f.middle), tip: flip(f.tip))
        }
        for n in 0...5 {
            let pose = fingers((0..<4).map { $0 < n })
            let thumb = n == 5 ? open : closed
            #expect(HandReading(pose, thumb: thumb, wrist: .zero).count == n)
            #expect(HandReading(pose.map(mirror), thumb: mirror(thumb), wrist: .zero).count == n)
        }
        #expect(HandReading(fingers([false, false, false, false]), thumb: open, wrist: .zero).count == 1)
    }

    @Test func ambiguousThumbAndIncompleteHandDoNotInventCounts() {
        let pose = fingers([true, true, false, false])
        let unclear = Finger(base: CGPoint(x: -12, y: 10), middle: CGPoint(x: -17, y: 15),
                             tip: CGPoint(x: -21, y: 20))
        #expect(HandReading(pose, thumb: nil, wrist: .zero).count == nil)
        #expect(HandReading(pose, thumb: unclear, wrist: .zero).count == nil)
        #expect(HandReading(pose, thumb: nil, wrist: .zero).move == .scissors)
        #expect(HandReading(Array(pose.dropLast()), thumb: unclear, wrist: .zero).count == nil)
    }

    @Test func unstableCountsDoNotPersist() {
        var samples = StableWindow<Int>()
        let start = ContinuousClock.now
        for index in 0...2 { samples.observe(3, at: start + .milliseconds(index * 80)) }
        #expect(samples.stable(at: start + .milliseconds(180)) == 3)
        samples.observe(nil, at: start + .milliseconds(240))
        #expect(samples.stable(at: start + .milliseconds(240)) == nil)
        #expect(Set(Throw.allCases.map(\.emoji)).count == 3)
    }
}

extension GameTests {
    @Test func scoringPoseExpiresAfterTheFreshnessLimit() {
        var samples = PoseWindow()
        let start = ContinuousClock.now
        for offset in [0, 280, 560] {
            samples.observe(.rock, at: start + .milliseconds(offset))
        }

        #expect(samples.stable(at: start + .milliseconds(559)) == nil)
        #expect(samples.stable(at: start + .milliseconds(860)) == .rock)
        #expect(samples.stable(at: start + .milliseconds(861)) == nil)

        samples.observe(.rock, at: start + .milliseconds(841))
        #expect(samples.stable(at: start + .milliseconds(841)) == nil)
    }

    @Test @MainActor func stoppingCountdownPreservesScoreAndAllowsRestart() {
        let model = GameModel()
        _ = model.score.play(.rock, against: .scissors)
        model.ready = true
        model.play()
        #expect(model.countdown == 3)

        model.resetScore()
        #expect(model.score.player == 1)
        model.stop()
        #expect(model.countdown == nil)
        #expect(model.reveal == nil)
        #expect(model.score.player == 1)

        model.play()
        #expect(model.countdown == nil)
        model.ready = true
        model.play()
        #expect(model.countdown == 3)
        #expect(model.score.player == 1)
        model.stop()
    }

    @Test @MainActor func resettingScoreClearsThePreviousResult() {
        let model = GameModel()
        _ = model.score.play(.rock, against: .scissors)
        _ = model.score.play(.scissors, against: .rock)
        _ = model.score.play(.rock, against: .rock)
        model.ready = true
        model.reveal = .rock
        model.message = "Draw · You played rock · Canopy played rock"

        model.resetScore()

        #expect(model.score.player == 0)
        #expect(model.score.computer == 0)
        #expect(model.score.draws == 0)
        #expect(model.reveal == nil)
        #expect(model.message == "Face your palm toward the camera. Spread raised fingers and hold still.")

        model.stop("Camera off")
        model.resetScore()
        #expect(model.message == "Camera off")
    }
}
