import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

struct OverlayInkTests {
    private let revision = UUID()

    private func parse(_ fields: String) -> OverlayInk? {
        let json = #"{"type":"overlay.draw","data":{"coordinate_space":"ax_element","guidance_revision":"\#(revision.uuidString)","element":7,\#(fields)}}"#
        guard case .drawInk(let ink) = BrainServerEvent.parse(jsonString: json) else { return nil }
        return ink
    }

    @Test func wireInkScalesWithItsElement() throws {
        let ink = try #require(parse(#""kind":"pen","id":"@a","color":"blue","points":[0,0,500,1000,1000,0]"#))
        #expect(ink.color == "blue" && ink.ref == 7 && ink.id == "@a")
        for scale in [1.0, 2.5] {
            let anchor = CGRect(x: 40, y: 60, width: 100 * scale, height: 30 * scale)
            #expect(ink.strokes(anchor: anchor, textArea: .zero) == [[
                CGPoint(x: 40, y: 60), CGPoint(x: 40 + 50 * scale, y: 60 + 30 * scale), CGPoint(x: 40 + 100 * scale, y: 60),
            ]])
        }
        let note = try #require(parse(#""kind":"text","id":"n","text":"नमस्ते, click here""#))
        let area = CGRect(x: 10, y: 10, width: 300, height: 60)
        let strokes = try #require(note.strokes(anchor: .zero, textArea: area))
        #expect(!strokes.isEmpty && strokes.joined().allSatisfy { area.insetBy(dx: -0.01, dy: -0.01).contains($0) })
    }

    @Test func malformedInkIsRejected() {
        for fields in [
            #""kind":"pen","id":"a","points":[0,0,1001,5]"#, #""kind":"pen","id":"a","points":[0,0,5]"#,
            #""kind":"pen","id":"a","points":[4,4,4,4]"#, #""kind":"pen","points":[0,0,5,5]"#,
            #""kind":"text","id":"a","text":"  ""#, #""kind":"scribble","id":"a","points":[0,0,5,5]"#,
            #""kind":"text","id":"a","text":"\#(String(repeating: "x", count: 201))""#,
        ] { #expect(parse(fields) == nil) }
    }
}
