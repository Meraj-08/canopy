import AppKit
import Testing
@testable import CanopyPoster

@MainActor
struct PosterTests {
    @Test func renderAndRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let poster = Poster("Nightfall")
        try poster.exportPNG(url)
        let image = try Poster.read(url)
        #expect(image.size == CGSize(width: 1200, height: 1800))
        let rep = try Poster("New cover", picture: image).render()
        #expect(rep.pixelsWide == 1200)
        #expect(rep.pixelsHigh == 1800)
        #expect(rep.colorAt(x: 100, y: 100) != rep.colorAt(x: 560, y: 680))
    }

    @Test func projectUsesNewFilesAndSafelyEncodesText() throws {
        let poster = Poster("a\";alert(1)//\n🦸")
        let script = try poster.exportProject(in: FileManager.default.temporaryDirectory)
        let folder = script.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try String(contentsOf: script, encoding: .utf8)
        #expect(source.contains("app.documents.add"))
        #expect(source.contains("LayerKind.TEXT"))
        #expect(source.contains("\\u0022"))
        #expect(!source.lowercased().contains("alert("))
        #expect(!source.contains(".saveAs("))
        #expect(source.components(separatedBy: "caption(\"").count == 4)
        let raster = try Data(contentsOf: folder.appendingPathComponent("Artwork.png"))
        #expect(try raster == poster.render(includeType: false).representation(using: .png, properties: [:]))
    }

    @Test func invalidPictureAndBlankTitle() throws {
        let invalid = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(throws: PosterError.self) { try Poster.read(invalid) }
        #expect(Poster("   ").title == "NIGHTFALL")
        #expect(Poster(String(repeating: "X", count: 50)).title.count == 24)
    }
}
