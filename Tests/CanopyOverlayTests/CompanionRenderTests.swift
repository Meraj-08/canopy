import AppKit
import SwiftUI
import Testing
@testable import CanopyOverlay

@MainActor
struct CompanionRenderTests {
    @Test(arguments: [320, 1440])
    func cloudStaysCenteredAboveStatus(width: Int) throws {
        var model = CompanionModel()
        let status = width == 320 ? String(repeating: "Listening ", count: 12) : "Live voice + screen"
        model.transition(to: .listening, text: status,
                         target: CGPoint(x: 20, y: 200))
        model.updateAudioLevel(1)
        let renderer = ImageRenderer(content: CompanionBuddyView(model: model)
            .frame(width: CGFloat(width), height: 150, alignment: .top))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        func pixel(_ x: Int, _ y: Int) throws -> NSColor {
            try #require(bitmap.colorAt(x: width + x, y: 2 * y)?.usingColorSpace(.sRGB))
        }

        let cheek = try pixel(30, 34)
        #expect(cheek.redComponent > 0.9)
        #expect(cheek.greenComponent > cheek.blueComponent)
        for eye in [-10, 10] {
            #expect(try pixel(eye, 34).redComponent < 0.35)
        }
        #expect(try pixel(0, 3).alphaComponent < 0.1)
        #expect(try pixel(0, 55).alphaComponent < 0.5)
        #expect(try pixel(0, 58).alphaComponent > 0.4)
    }
}
