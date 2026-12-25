import AppKit
import CanopyBrainClient
import Testing
@testable import Canopy
@testable import CanopyOverlay

@MainActor
struct CorrectionInkTests {
    @Test func lateInkCannotReturnDuringACorrectionAndNewInkWorksAfterIt() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let screen = try #require(NSScreen.main)
        let primaryTop = try #require(NSScreen.screens.first).frame.maxY
        let window = CGRect(x: screen.visibleFrame.minX + 60, y: primaryTop - screen.visibleFrame.maxY + 60,
                            width: 500, height: 360)
        let identity = UUID()
        session.overlayController = OverlayWindowController(
            target: { (identity, window) }, invalidateGuidance: { [weak session] in session?.invalidateGuidance() })
        defer { session.overlayController.close() }
        session.guidanceFrame = { ref in
            ref == 7 ? CGRect(x: window.minX + 40, y: window.minY + 40, width: 120, height: 40) : nil
        }
        func ink(_ id: String, _ revision: UUID) throws -> BrainServerEvent {
            let data = #"{"coordinate_space":"ax_element","guidance_revision":"\#(revision.uuidString)","element":7,"kind":"pen","id":"\#(id)","points":[0,0,500,1000,1000,0]}"#
            return try #require(BrainServerEvent.parse(jsonString: #"{"type":"overlay.draw","data":\#(data)}"#))
        }
        let connection = BrainConnection()
        session.connection = connection
        session.activeMode = .guide
        session.isRunning = true
        session.taskStarted = true
        session.overlayController.show(on: screen)
        let old = try #require(session.overlayController.beginGuidance())
        await session.handleServerEvent(try ink("old", old))
        #expect(session.annotationStore.items.map(\.id) == ["old"])
        #expect(session.annotationStore.items.first?.strokes.first?.count == 3)

        session.beginLiveCorrection(on: connection)
        #expect(session.correctionPhase == .draining && session.annotationStore.items.isEmpty)
        // Even ink with a current revision stays out until the correction ends.
        let during = try #require(session.overlayController.beginGuidance())
        for phase in [LiveCorrectionPhase.draining, .parked] {
            session.correctionPhase = phase
            await session.handleServerEvent(try ink("late", old))
            await session.handleServerEvent(try ink("late", during))
            #expect(session.annotationStore.items.isEmpty)
        }

        // Resume makes a fresh observation, which starts a new revision.
        session.correctionTimeout?.cancel()
        session.correctionPhase = .idle
        session.taskStarted = true
        let fresh = try #require(session.overlayController.beginGuidance())
        await session.handleServerEvent(try ink("late", old))
        #expect(session.annotationStore.items.isEmpty)
        await session.handleServerEvent(try ink("new", fresh))
        #expect(session.annotationStore.items.map(\.id) == ["new"])
    }
}
