import AppKit
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct CanopyHUDTests {
    @Test func fitsCompactExpandedAndLongStatusOffscreen() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let idle = try render(session, expanded: false, name: "compact")
        #expect(idle.width == 120)
        #expect(idle.height == 94)

        let composer = try render(session, expanded: true, name: "expanded")
        #expect(composer.width == 892)
        #expect(composer.height > idle.height)
        #expect(composer.height < 400)
        let light = try render(session, expanded: true, name: "expanded-light", scheme: .light)
        #expect(light.width == composer.width)

        session.isRunning = true
        session.statusLine = "Inspecting the current document."
        let running = try render(session, expanded: false, name: "running")
        #expect(running.height > idle.height)
        #expect(running.width < composer.width)

        session.isRunning = false
        session.statusLine = String(repeating: "यह लिखित जवाब है। This is a written reply. ", count: 30)
        let reply = try render(session, expanded: false, name: "reply")
        #expect(reply.height > idle.height)
        #expect(reply.width < composer.width)
        let expandedReply = try render(session, expanded: true, name: "expanded-reply")
        #expect(expandedReply.height > composer.height)
        #expect(expandedReply.height < 650)
    }

    private func render(_ session: LiveSessionController, expanded: Bool, name: String,
                        scheme: ColorScheme = .dark) throws -> CGImage {
        let content = CanopyHUD(liveSession: session, expanded: .constant(expanded), openWorkspace: {})
        let renderer = ImageRenderer(content: content
            .environment(\.colorScheme, scheme)
            .transaction { $0.disablesAnimations = true })
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        if let directory = ProcessInfo.processInfo.environment["CANOPY_HUD_RENDER_DIR"] {
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appending(path: name + ".png"))
        }
        return image
    }
}
