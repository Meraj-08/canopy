import AppKit
import SwiftUI
import Testing
@testable import CanopyOverlay

@MainActor
struct CompanionRenderTests {
    @Test(arguments: [(320, 180, 0, 2), (1280, 720, 24, 1), (1440, 900, 37, 2),
                      (1470, 956, 33, 2), (1920, 1080, 48, 1)])
    func rootCentersCloudAndStatus(width: Int, height: Int, inset: Int, scale: Int) throws {
        var model = CompanionModel()
        let status = width == 320 ? String(repeating: "Listening ", count: 12) : "Live voice + screen"
        model.transition(to: .listening, text: status,
                         target: CGPoint(x: 20, y: 200))
        model.updateAudioLevel(1)
        let state = OverlayRenderState()
        state.companion = model
        state.topInset = CGFloat(inset)
        state.annotations = [ScreenAnnotation(kind: .box, rect: CGRect(x: 12, y: 8, width: 40, height: 20))]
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
        let cheek = try pixel(center + 15, inset + 36)
        #expect(cheek.redComponent > 0.9)
        #expect(cheek.greenComponent > cheek.blueComponent)
        // Mic activity tilts the face 8° about (30, 26).
        for (x, y) in [(-6, 33), (4, 35)] {
            let color = try pixel(center + x, inset + y)
            #expect(color.alphaComponent > 0.9)
            #expect(color.redComponent < 0.35)
        }
        #expect(try pixel(center, inset + 3).alphaComponent < 0.1)
        #expect(try pixel(center, inset + 58).alphaComponent < 0.5)
        #expect(try pixel(center, inset + 61).alphaComponent > 0.4)

        // The 60 × 45 cloud keeps its 4:3 silhouette and clears the capsule.
        for side in [-1, 1] {
            #expect(try pixel(center + side * 29, inset + 39).alphaComponent > 0.6)
            #expect(try pixel(center + side * 32, inset + 39).alphaComponent < 0.4)
        }
        #expect(try pixel(center, inset + 92).alphaComponent > 0.4)
        #expect(try pixel(center, inset + 96).alphaComponent < 0.4)

        // Measure both silhouettes independently of the caption and soft shadows.
        func span(at y: Int) throws -> Int {
            let row = try (0..<width).filter { try pixel($0, inset + y).alphaComponent > 0.4 }
            let left = try #require(row.first)
            let right = try #require(row.last)
            #expect(abs(left + right - width) <= 2)
            return right - left + 1
        }
        let cloud = try span(at: 39)
        let capsule = try span(at: 77)
        #expect((59...61).contains(cloud))
        #expect((49...51).contains(capsule))
        #expect(capsule < cloud)
    }

    @Test func pipEyesAndDistinctiveFeatures() throws {
        for expression in [PipExpression.neutral, .listening, .micActivity, .working, .reply] {
            let renderer = ImageRenderer(content: PipFace(expression: expression))
            renderer.scale = 4
            let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            #expect(image.pixelsWide == 240 && image.pixelsHigh == 180)
            func solid(_ x: Int, _ y: Int) -> Bool {
                (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
            }
            if expression == .listening || expression == .neutral || expression == .reply {
                for eye in [99, 140] {
                    let width = ((eye - 10)...(eye + 10)).filter { solid($0, 100) }.count
                    let height = (77...118).filter { solid(eye, $0) }.count
                    #expect(width == 16)
                    #expect(height == 30)
                }
            }
            #expect(solid(91, 77) == (expression == .working)) // glasses rim
            #expect(solid(176, 80) == (expression == .reply)) // sparkle
            #expect(solid(57, 83) == (expression == .micActivity)) // middle sound ray
            #expect(solid(120, 124) == (expression == .listening || expression == .reply))
        }
    }

    @Test(arguments: CompanionState.allCases)
    func statusAndSymbolRemainVisibleOutsideAndInsideCapsule(_ state: CompanionState) throws {
        for reduced in [false, true] {
            var model = CompanionModel()
            model.transition(to: state, text: String(repeating: "Review the proposed edit ", count: 3))
            model.reduceMotion = reduced
            model.updateAudioLevel(1)
            let renderer = ImageRenderer(content: CompanionBuddyView(model: model)
                .frame(width: 320, height: 180, alignment: .top)
                .environment(\.colorScheme, reduced ? .dark : .light))
            let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            func ink(_ x: Int, _ y: Int) -> Bool {
                guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.alphaComponent > 0.6 && min(c.redComponent, c.greenComponent, c.blueComponent) > 0.85
            }
            func hasInk(_ rows: Range<Int>, _ columns: Range<Int>) -> Bool {
                rows.contains { y in columns.contains { x in ink(x, y) } }
            }
            #expect(hasInk(67..<87, 150..<170)) // SF Symbol
            #expect(hasInk(99..<112, 120..<200)) // state
            #expect(hasInk(114..<126, 16..<304)) // detail, first line
            #expect(hasInk(128..<140, 16..<304)) // wrapped detail
            #expect(!hasInk(99..<180, 0..<16))
            #expect(!hasInk(99..<180, 304..<320))
            #expect(!hasInk(155..<180, 0..<320))
        }
    }
}
