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
