import Foundation
import Testing
@testable import Canopy

@MainActor
struct HUDTransitionTests {
    @Test func revealRisesQuicklyAndSettlesAfterASmallOvershoot() {
        let motion = HUDTransition(direction: .reveal, start: .arrival)
        #expect(motion.pose(at: 0) == .arrival)
        #expect(motion.pose(at: 0.045).offset < 24)
        #expect(motion.pose(at: 0.10).offset < 4)
        #expect(motion.pose(at: 0.16).offset < 0)
        #expect(motion.pose(at: 0.16).offset >= -2)
        #expect(motion.pose(at: 0.22) == .rest)
    }

    @Test func dismissalMovesDownAndRemainsVisibleInTransit() {
        let motion = HUDTransition(direction: .dismiss, start: .rest)
        let halfway = motion.pose(at: 0.055)
        let late = motion.pose(at: 0.095)
        #expect(halfway.offset > 0 && late.offset > halfway.offset)
        #expect(halfway.opacity == 1 && late.opacity > 0 && late.opacity < 1)
        #expect(halfway.scale < 1 && late.scale < halfway.scale)
        #expect(motion.direction.duration == 0.11)
    }

    @Test func nativeWindowTranslationKeepsSizeAndHorizontalAnchor() {
        let rest = CGRect(x: 30, y: 800, width: 72, height: 57)
        let motion = HUDTransition(direction: .reveal, start: .arrival)
        let first = motion.pose(at: 0).windowFrame(at: rest)
        let rising = motion.pose(at: 0.08).windowFrame(at: rest)
        #expect(first.minY == 740)
        #expect(rising.minY > first.minY)
        #expect(first.midX == rest.midX && rising.midX == rest.midX)
        #expect(first.size == rest.size && rising.size == rest.size)
        let tall = motion.pose(at: 0).windowFrame(at: rest, downwardRoom: 8)
        #expect(tall.minY == rest.minY - 8)
    }

    @Test func reversingContinuesFromTheCurrentPose() {
        let exit = HUDTransition(direction: .dismiss, start: .rest)
        let inTransit = exit.pose(at: 0.075)
        let reveal = HUDTransition(direction: .reveal, start: inTransit)
        #expect(reveal.pose(at: 0) == inTransit)
        #expect(reveal.pose(at: 0.03).offset < inTransit.offset)
    }

    @Test func reducedMotionAppliesOnlyTheDestination() async {
        for direction in [HUDTransition.Direction.reveal, .dismiss] {
            let start: HUDTransition.Pose = direction == .reveal ? .lowered : .rest
            var poses: [HUDTransition.Pose] = []
            let completed = await HUDTransition(direction: direction, start: start)
                .play(reduceMotion: { true }) { poses.append($0) }
            #expect(completed)
            #expect(poses == [direction.end])
        }
    }

    @Test func cancellationSkipsTheOldDestination() async {
        let result = await Task {
            var poses: [HUDTransition.Pose] = []
            let finished = await HUDTransition(direction: .dismiss, start: .rest)
                .play(reduceMotion: { false }) {
                    poses.append($0)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            return (finished, poses)
        }.value
        #expect(!result.0)
        #expect(result.1.count == 1)
        #expect(result.1.last != .lowered)
    }
}
