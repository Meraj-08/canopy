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

extension PosterTests {
    @Test func layeredComposite() throws {
        let subject = NSImage(size: .init(width: 10, height: 20))
        subject.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 10, height: 20).fill()
        subject.unlockFocus()
        var poster = Poster("Sonic")
        poster.subtitle = "Skyline"
        poster.subject = subject
        poster.tracking = 60
        poster.horizontal = 250
        poster.vertical = 70
        poster.scale = 0.25
        poster.lighting = true
        let silhouette = try poster.render(includeType: false, pass: .subject)
        #expect(silhouette.colorAt(x: 600, y: 760)?.alphaComponent == 0)
        #expect(silhouette.colorAt(x: 850, y: 760)?.alphaComponent == 1)
        let url = try poster.exportProject(in: FileManager.default.temporaryDirectory)
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Artwork", "Subject", "Lighting"] {
            let file = folder.appendingPathComponent(name + ".png")
            let image = try Subject.load(file)
            #expect(image.width == 1200 && image.height == 1800)
        }
        let js = try String(contentsOf: url, encoding: .utf8)
        #expect(js.contains("[\"Artwork\", \"Subject\", \"Lighting\"]"))
        #expect(js.contains("text.tracking = spacing"))
        #expect(js.components(separatedBy: "caption(\"").count == 5)
        #expect(js.components(separatedBy: ", 60);").count == 3)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_VISION_TEST"] == "1"))
    func localVisionCutout() throws {
        let rendered = try Poster("Nightfall").render()
        let original = try #require(rendered.cgImage)
        let isolated = try Subject.cutout(original)
        #expect(isolated.width > 0 && isolated.height > 0)
        #expect(isolated.width < original.width && isolated.height < original.height)
    }
}
