import AppKit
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

    @Test(arguments: [1, 2])
    func accessoriesClearButtonEdgesEvenOnHover(scale: Int) throws {
        for activity in [HUDActivity.listening, .microphone, .thinking] {
            let image = try render(CanopyHUDCloud(activity: activity).scaleEffect(1.035), scale: CGFloat(scale))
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
        let quiet = try render(CanopyHUDCloud(activity: .listening))
        let sound = try render(CanopyHUDCloud(activity: .microphone))
        let nod = try render(PipPortrait(activity: .microphone, thought: 0, sound: 0.5).scaleEffect(1.2))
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
        let middle = try render(PipPortrait(activity: .thinking, thought: 0.5, sound: 0).scaleEffect(1.2))
        let final = try render(CanopyHUDCloud(activity: .thinking))
        #expect(bubblePixels(middle) > 0)
        #expect(bubblePixels(final) > 3 * bubblePixels(middle))
        for activity in [HUDActivity.working, .transcribing, .idle] {
            let image = try render(CanopyHUDCloud(activity: activity))
            #expect(bubblePixels(image) == 0)
        }
    }
}
