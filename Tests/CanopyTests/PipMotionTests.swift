import AppKit
import CanopyCore
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct PipMotionTests {
    private let animated = MascotExpression.allCases.filter { $0 != .listening && $0 != .thinking }

    @Test func everyLookButListeningAndThinkingMovesAndStartsInItsOwnPose() throws {
        #expect(animated.count == 10)
        for look in MascotExpression.allCases {
            #expect((PipMotion(look: look) != nil) == animated.contains(look))
        }
        for activity in HUDActivity.allCases {
            #expect(PipMotion(activity)?.look == (animated.contains(activity.look) ? activity.look : nil))
        }
        let waiting = try #require(PipMotion(.waiting))
        let stopped = try #require(PipMotion(.stopped))
        let unverified = try #require(PipMotion(.unverified))
        let done = try #require(PipMotion(.finished))
        #expect(waiting.pose(at: 0).down == 1)
        #expect(stopped.pose(at: 0).down == 0)
        #expect(unverified.stillPose.turned == 1 && unverified.stillPose.roll > 0)
        #expect(done.pose(at: 0).wink == 0)
        // Guide glances aside at once. Watch looks down at the window.
        #expect(try #require(PipMotion(.guiding)).stillPose.turned == 1)
        #expect(try #require(PipMotion(look: .watching)).stillPose.down == 1)
        #expect(waiting.pose(at: 0).nextUpdate > 1)
    }

    @Test func allThreePosesHaveRestsAndRespectReducedMotion() throws {
        for look in animated {
            let motion = try #require(PipMotion(look: look))
            let initial = motion.pose(at: 0)
            var poses = Set<Int>()
            var time = 0.0
            var samples = 0
            while time < 16 {
                let pose = motion.pose(at: time)
                #expect(pose.nextUpdate >= 1.0 / 30)
                if pose.nextUpdate > 0.3 {
                    poses.insert(pose.turned == 1 ? 1 : pose.down == 1 ? 2 : 0)
                }
                #expect(motion.pose(at: time, reduceMotion: true) == initial)
                time += pose.nextUpdate
                samples += 1
            }
            #expect(poses == [0, 1, 2], "Missing a held pose in \(look)")
            #expect(samples < 320)
        }
    }

    @Test func scanAndWinkStayWithTheirActivitiesAcrossCycleBoundaries() throws {
        for look in animated {
            let motion = try #require(PipMotion(look: look))
            var prior = motion.pose(at: 0)
            var scans = false, winks = false
            var largestStep: CGFloat = 0
            for frame in 1...1200 {
                let pose = motion.pose(at: Double(frame) / 30)
                scans = scans || abs(pose.scan) > 1
                winks = winks || pose.wink > 0.8
                largestStep = max(largestStep, abs(pose.roll - prior.roll))
                prior = pose
            }
            #expect(largestStep < 1)
            #expect(scans == (look == .working))
            #expect(winks == (look == .done))
        }
    }

    @Test(arguments: [1, 2])
    func heldAndMovingPortraitsStayInsideHoveredButton(scale: Int) throws {
        for look in animated {
            let motion = try #require(PipMotion(look: look))
            for time in stride(from: 0.0, through: 15, by: 0.5) {
                let pose = motion.pose(at: time)
                let view = PipMotionPortrait(motion: motion, pose: pose)
                    .scaleEffect(1.2).frame(width: 67.2, height: 50.4)
                    .scaleEffect(1.035).frame(width: 72, height: 57)
                let renderer = ImageRenderer(content: view)
                renderer.scale = CGFloat(scale)
                let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
                let right = image.pixelsWide - 1, bottom = image.pixelsHigh - 1
                func solid(_ x: Int, _ y: Int) -> Bool {
                    (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
                }
                let cropped = (0...right).contains { solid($0, 0) || solid($0, bottom) }
                    || (0...bottom).contains { solid(0, $0) || solid(right, $0) }
                #expect(!cropped, "Clipped \(look) at \(time)s, \(scale)×")
            }
        }
    }
}
