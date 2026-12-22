import Foundation
import Testing
@testable import Canopy

@MainActor
struct HUDTransitionTests {
    @Test func revealRisesQuicklyAndSettlesAfterASmallOvershoot() {
        let motion = HUDTransition(direction: .reveal, start: .lowered)
        #expect(motion.pose(at: 0) == .lowered)
        #expect(motion.pose(at: 0.045).offset < 7)
        #expect(motion.pose(at: 0.11).offset < 1.5)
        #expect(motion.pose(at: 0.175).offset < 0)
        #expect(motion.pose(at: 0.175).offset >= -0.8)
        #expect(motion.pose(at: 0.24) == .rest)
    }

    @Test func dismissalMovesDownAndRemainsVisibleInTransit() {
        let motion = HUDTransition(direction: .dismiss, start: .rest)
        let halfway = motion.pose(at: 0.06)
        let late = motion.pose(at: 0.105)
        #expect(halfway.offset > 0 && late.offset > halfway.offset)
        #expect(halfway.opacity == 1 && late.opacity > 0 && late.opacity < 1)
        #expect(halfway.scale < 1 && late.scale < halfway.scale)
        #expect(motion.direction.duration == 0.12)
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
