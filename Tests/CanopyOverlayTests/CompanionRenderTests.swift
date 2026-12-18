import AppKit
import SwiftUI
import Testing
@testable import CanopyOverlay

@MainActor
struct CompanionRenderTests {
    @Test(arguments: [(320, 180, 0, 2), (1280, 720, 24, 1), (1440, 900, 37, 2), (1920, 1080, 48, 1)])
    func rootCentersCloudAndStatus(width: Int, height: Int, inset: Int, scale: Int) throws {
        var model = CompanionModel()
        let status = width == 320 ? String(repeating: "Listening ", count: 12) : "Live voice + screen"
        model.transition(to: .listening, text: status,
                         target: CGPoint(x: 20, y: 200))
        model.updateAudioLevel(1)
        let state = OverlayRenderState()
        state.companion = model
        state.topInset = CGFloat(inset)
        state.annotations = [ScreenAnnotation(kind: .box, rect: CGRect(x: 12, y: 8, width: 40, height: 40))]
        let renderer = ImageRenderer(content: OverlayRootView(state: state)
            .frame(width: CGFloat(width), height: CGFloat(height)))
        renderer.scale = CGFloat(scale)
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        #expect(bitmap.pixelsWide == width * scale)
        #expect(bitmap.pixelsHigh == height * scale)
        func pixel(_ x: Int, _ y: Int) throws -> NSColor {
            try #require(bitmap.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.sRGB))
        }

        // Annotation coordinates stay screen-relative even when the buddy is inset.
        #expect(try pixel(12, 20).alphaComponent > 0.8)
        let center = width / 2
        let cheek = try pixel(center + 15, inset + 34)
        #expect(cheek.redComponent > 0.9)
        #expect(cheek.greenComponent > cheek.blueComponent)
        for eye in [-5, 5] {
            let color = try pixel(center + eye, inset + 34)
            #expect(color.alphaComponent > 0.9)
            #expect(color.redComponent < 0.35)
        }
        #expect(try pixel(center, inset + 3).alphaComponent < 0.1)
        #expect(try pixel(center, inset + 55).alphaComponent < 0.5)
        #expect(try pixel(center, inset + 58).alphaComponent > 0.4)

        // Scan the widest row of the pulsing pill independently of the cloud.
        let row = try (0..<width).filter { try pixel($0, inset + 85).alphaComponent > 0.4 }
        let left = try #require(row.first)
        let right = try #require(row.last)
        #expect(left >= 14)
        #expect(right < width - 14)
        #expect(abs(left + right - width) <= 2)
    }
}
