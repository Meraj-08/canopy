import AppKit
import CanopyCore
import CanopyOverlay
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct PipPortraitTests {
    private func render(_ content: some View, scale: CGFloat = 2) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: content.frame(width: 72, height: 57))
        renderer.scale = scale
        return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    }

    /// Largest difference in any channel, 0 to 255. Nil when the sizes or formats differ.
    private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Int? {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.samplesPerPixel == b.samplesPerPixel,
              a.bitsPerSample == 8, b.bitsPerSample == 8, a.bitsPerPixel == b.bitsPerPixel, a.bitmapFormat == b.bitmapFormat,
              let left = a.bitmapData, let right = b.bitmapData else { return nil }
        let width = a.pixelsWide * a.bitsPerPixel / 8
        var largest = 0
        for y in 0..<a.pixelsHigh {
            for x in 0..<width {
                largest = max(largest, abs(Int(left[y * a.bytesPerRow + x]) - Int(right[y * b.bytesPerRow + x])))
            }
        }
        return largest
    }

    /// Rendering the same still pose twice can differ by up to 2 in a channel at
    /// 1x and 1 at 2x, seen only for .working. Real changes measured far higher:
    /// another resting pose 229, another activity 187, one degree of roll 129.
    ///
    /// This does not detect animation frames right at the start or end of a move.
    /// They differ from the still pose by only 1 or 2. Check animation timing on
    /// the values of `PipMotion.pose(at:)`, not on pixels.
    private static let renderNoise = 2

    @Test(arguments: [1, 2])
    func compactPortraitsStayDistinctAndMatchTheirDisclosures(scale: Int) throws {
        var model = CompanionModel()
        var silhouettes: [Set<Int>: MascotExpression] = [:]
        func check(_ activity: HUDActivity, _ title: String, hidesDetails: Bool = false) throws {
            #expect(activity.label.title == title)
            #expect(activity.hidesSessionDetails == hidesDetails)
            // Measure the intrinsic view rather than imposing the button dimensions.
            let renderer = ImageRenderer(content: CanopyHUDCloud(activity: activity, animatesPoses: true))
            renderer.scale = CGFloat(scale)
            let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            #expect(image.pixelsWide <= 72 * scale && image.pixelsHigh <= 57 * scale)
            // Compare visible dark marks, ignoring changes in grain, shadow and PNG metadata.
            var ink = Set<Int>()
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if pixel.alphaComponent > 0.8 && max(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) < 0.55 {
                        ink.insert(y * image.pixelsWide + x)
                    }
                }
            }
            #expect(ink.count > 20 * scale * scale)
            // Two activities may share a look. Two looks may never share a picture.
            // Sound changes a face within the listening look.
            if let other = silhouettes[ink] { #expect(other == activity.look, "\(title) looks like \(other)") }
            silhouettes[ink] = activity.look
        }

        try check(.resolve(companion: model), "Ready")
        try check(.resolve(companion: model, voice: .listening), "Listening", hidesDetails: true)
        try check(.resolve(companion: model, voice: .listening, hasSound: true), "Listening", hidesDetails: true)
        let reduced = HUDActivity.resolve(companion: model, voice: .listening, hasSound: true, reduceMotion: true)
        let still = try render(CanopyHUDCloud(activity: reduced, animatesPoses: true), scale: CGFloat(scale))
        let quiet = try render(CanopyHUDCloud(activity: .listening, animatesPoses: true), scale: CGFloat(scale))
        #expect(still.tiffRepresentation == quiet.tiffRepresentation)

        for (phase, title): (CompanionState, String) in [
            (.thinking, "Thinking"), (.acting, "Working"), (.confirming, "Waiting for review")
        ] {
            model.transition(to: phase)
            try check(.resolve(companion: model, running: true), title)
        }
        for (receipt, title) in [("stopped", "Stopped"), ("blocked", "Blocked"),
                                 ("unverified", "Unverified"), ("completed", "Finished")] {
            model.finishTask(status: receipt, text: "Waiting for review", listening: false)
            try check(.resolve(companion: model), title)
        }
    }

    @Test func settledThinkingBubbleHasBothOuterEdges() throws {
        let image = try render(CanopyHUDCloud(activity: .thinking, animatesPoses: true))
        // At 2× the largest disk is centered at (125.5, 13) with radius 9.6.
        // The previous 60-point canvas ended near x=131, inside the disk.
        for x in 117...133 {
            let pixel = try #require(image.colorAt(x: x, y: 13)?.usingColorSpace(.sRGB))
            #expect(pixel.alphaComponent > 0.9 && pixel.blueComponent > 0.85, "Missing bubble at x=\(x)")
        }
    }

    @Test(arguments: [1, 2])
    func accessoriesClearButtonEdgesEvenOnHover(scale: Int) throws {
        for activity in [HUDActivity.listening, .microphone, .thinking] {
            let image = try render(CanopyHUDCloud(activity: activity, animatesPoses: true).scaleEffect(1.035), scale: CGFloat(scale))
            #expect(image.pixelsWide == 72 * scale)
            #expect(image.pixelsHigh == 57 * scale)
            // Permit the body's faint shadow, but no solid part of a pad or bubble.
            let top = (0..<image.pixelsWide).map { image.colorAt(x: $0, y: 0)?.alphaComponent ?? 0 }
            #expect((top.max() ?? 0) < 0.25, "Top edge of \(activity)")
            for x in [0, image.pixelsWide - 1] {
                let side = (0..<image.pixelsHigh).map { image.colorAt(x: x, y: $0)?.alphaComponent ?? 0 }
                #expect((side.max() ?? 0) < 0.25, "Side edge of \(activity)")
            }
        }
    }

    @Test func listeningKeepsBothOrangePadsWhileReactingToSound() throws {
        let quiet = try render(CanopyHUDCloud(activity: .listening, animatesPoses: true))
        let sound = try render(CanopyHUDCloud(activity: .microphone, animatesPoses: true))
        let nod = try render(PipPortrait(look: .listening, thought: 0, sound: 0.5).scaleEffect(1.2))
        for image in [quiet, nod, sound] {
            for range in [10..<28, 116..<134] {
                let hasOrange = range.contains { x in
                    (50..<72).contains { y in
                        guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                        return c.alphaComponent > 0.95 && c.redComponent > 0.86 && c.blueComponent < 0.3
                    }
                }
                #expect(hasOrange)
            }
        }
        #expect(quiet.tiffRepresentation != sound.tiffRepresentation)
        #expect(nod.tiffRepresentation != sound.tiffRepresentation)
    }

    @Test func thinkingBubblesArriveInOrderAndStayOffWorkingAndTranscribing() throws {
        func bubblePixels(_ image: NSBitmapImageRep) -> Int {
            var count = 0
            for x in 98..<144 {
                for y in 0..<36 {
                    guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.alphaComponent > 0.8 && c.blueComponent > 0.85 && c.blueComponent > c.redComponent {
                        count += 1
                    }
                }
            }
            return count
        }
        let middle = try render(PipPortrait(look: .thinking, thought: 0.5, sound: 0).scaleEffect(1.2))
        let final = try render(CanopyHUDCloud(activity: .thinking, animatesPoses: true))
        #expect(bubblePixels(middle) > 0)
        #expect(bubblePixels(final) > 3 * bubblePixels(middle))
        for activity in [HUDActivity.working, .transcribing, .idle] {
            let image = try render(CanopyHUDCloud(activity: activity, animatesPoses: true))
            #expect(bubblePixels(image) == 0)
        }
    }

    @Test(arguments: [1, 2])
    func staticFallbacksMatchApprovedStillPosesWithoutCheekHourglass(scale: Int) throws {
        for activity in [HUDActivity.working, .waiting, .stopped, .blocked, .unverified, .finished] {
            let motion = try #require(PipMotion(activity))
            let expected = try render(
                PipMotionPortrait(motion: motion, pose: motion.pose(at: 0, reduceMotion: true), width: 67.2),
                scale: CGFloat(scale)
            )
            let actual = try render(CanopyHUDCloud(activity: activity), scale: CGFloat(scale))
            #expect(try #require(difference(actual, expected)) <= Self.renderNoise,
                    "Static CanopyHUDCloud(\(activity)) drifted from #24 still pose at \(scale)×")
            let portrait = try render(PipPortrait(look: activity.look, thought: 0, sound: 0, width: 67.2),
                                      scale: CGFloat(scale))
            #expect(try #require(difference(portrait, expected)) <= Self.renderNoise,
                    "Static PipPortrait(\(activity)) drifted from #24 still pose at \(scale)×")
        }

        // The tolerance must still catch every real change of a still pose.
        let activities = [HUDActivity.working, .waiting, .stopped, .blocked, .finished]
        for (index, activity) in activities.enumerated() {
            let motion = try #require(PipMotion(activity))
            let still = motion.pose(at: 0, reduceMotion: true)
            func image(_ motion: PipMotion, _ pose: PipMotion.Pose) throws -> NSBitmapImageRep {
                try render(PipMotionPortrait(motion: motion, pose: pose).scaleEffect(1.2), scale: CGFloat(scale))
            }
            let expected = try image(motion, still)
            // The first rest lasts 1.75 of the 3.2 units before the next one starts.
            let resting = motion.pose(at: still.nextUpdate / 1.75 * 3.3)
            var tilted = still
            tilted.roll += 1
            let neighbor = try #require(PipMotion(activities[(index + 1) % activities.count]))
            for (change, other) in [("another resting pose", try image(motion, resting)), ("1° of roll", try image(motion, tilted)),
                                    ("another activity", try image(neighbor, neighbor.pose(at: 0, reduceMotion: true)))] {
                #expect(try #require(difference(other, expected)) > 100, "\(change) of \(activity) at \(scale)×")
            }
        }

        // The obsolete .waiting cheek badge sat around (15.5, 7) from center.
        let waiting = try render(CanopyHUDCloud(activity: .waiting), scale: 2)
        let cheekBadgeInk = (102...114).contains { x in
            (72...90).contains { y in
                guard let c = waiting.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.alphaComponent > 0.9 && c.redComponent < 0.45 && c.greenComponent < 0.25
            }
        }
        #expect(!cheekBadgeInk, "Obsolete hourglass cheek badge still rendered for static .waiting")
    }

    @Test func activitiesNeverLookBetterThanTheyAre() {
        #expect(HUDActivity.unverified.look == .blocked)
        #expect(HUDActivity.preparing.look != .listening)
        #expect(HUDActivity.requesting.look != .watching)
        let finished = HUDActivity.allCases.filter { $0.look == .done }
        #expect(finished == [.finished, .reply])
    }

    /// The eleven looks differ in ink, not only in colour, and stay different
    /// at the smallest size the app uses.
    @Test(arguments: [28, 56, 120])
    func elevenLooksAreDistinct(width: Int) throws {
        func ink(_ look: MascotExpression) throws -> Set<Int> {
            let image = try RenderSupport.image(of: Pip(look, width: CGFloat(width)), settle: 0)
            var dark = Set<Int>()
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard let c = image.colorAt(x: x, y: y) else { continue }
                    if c.alphaComponent > 0.8 && max(c.redComponent, c.greenComponent, c.blueComponent) < 0.5 {
                        dark.insert(y * image.pixelsWide + x)
                    }
                }
            }
            return dark
        }
        let inks = try MascotExpression.allCases.map { ($0, try ink($0)) }
        #expect(inks.count == 11)
        for (index, first) in inks.enumerated() {
            #expect(!first.1.isEmpty, "No face for \(first.0)")
            for second in inks[(index + 1)...] {
                let changed = first.1.symmetricDifference(second.1).count
                let share = Double(changed) / Double(max(1, first.1.union(second.1).count))
                #expect(share > 0.2, "\(first.0) and \(second.0) differ by only \(share) at \(width)")
            }
        }
    }

    @Test func pipSheet() throws {
        for look in RenderSupport.Look.both {
            let image = try RenderSupport.image(of: PipSheet(), look: look, settle: 0)
            try RenderSupport.save(image, "pip-looks-\(look.name)")
            #expect(RenderSupport.colourCount(image) > 100)
        }
    }

    @Test func installedAppCheckPasses() { #expect(CanopyMascot.renderSmokeTest()) }
}

private struct PipSheet: View {
    var body: some View {
        VStack(spacing: 22) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(190)), count: 4), spacing: 60) {
                ForEach(MascotExpression.allCases, id: \.self) { look in
                    VStack(spacing: 12) {
                        Pip(look, width: 112, halo: true).padding(.bottom, 26)
                        HStack(spacing: 14) {
                            Pip(look, width: 56)
                            Pip(look, width: 28)
                        }
                        Text(look.label).font(.canopyBodyMedium).foregroundStyle(.canopyText)
                    }
                }
            }
        }
        .padding(28)
        .padding(.vertical, 24)
        .frame(width: 860)
        .background(.canopyCanvas)
    }
}
