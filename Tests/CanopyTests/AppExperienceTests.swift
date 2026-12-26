import AppKit
import CanopyBrainClient
import Testing
@testable import Canopy

@MainActor
struct AppExperienceTests {
    private func target(_ id: Int32, window: Int32? = nil) throws -> DesktopTarget {
        try #require(DesktopTarget(pid: id, bundle: "fixture.app\(id)",
                                   window: AXUIElementCreateApplication(window ?? id)))
    }

    @Test func onlyKnownEffectsAreRetainedAndRoutesExpire() throws {
        var hints = AppExperience()
        let first = try target(100001)
        hints.verified("inspect", in: first)
        hints.verified("arbitrary content", in: first)
        #expect(hints.routes.isEmpty)
        hints.verified("move_window", in: first)
        let old = try #require(hints.routes.first)
        let replacement = try target(first.pid, window: 200001)
        hints.verified("ax_set", in: replacement)
        #expect(hints.routes.count == 1)
        #expect(hints.routes.first?.target == replacement)
        #expect(hints.routes.first?.id != old.id)
        #expect(hints.routes.first?.capabilities == ["Arrange", "Edit"])
        for id: Int32 in 100002...100010 { hints.verified("scroll", in: try target(id)) }
        #expect(hints.routes.count == 8)
        #expect(!hints.routes.contains { $0.target == replacement })
    }

    @Test func recoveryIsPerAppAndNeverExceedsSelectedSpeed() throws {
        var hints = AppExperience()
        let app = try target(100001)
        hints.takeover(in: app.bundle)
        #expect(hints.pace(for: app.bundle, selected: .standard) == .calm)
        #expect(hints.pace(for: app.bundle, selected: .calm) == .calm)
        #expect(hints.pace(for: "other", selected: .quick) == .quick)
        for _ in 0..<3 {
            #expect(hints.pace(for: app.bundle, selected: .quick) == .standard)
            hints.verified("click", in: app)
        }
        #expect(hints.pace(for: app.bundle, selected: .quick) == .quick)
    }

    @Test func staleBackgroundChoiceNeverFallsThroughToForeground() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConversationStore(fileURL: directory.appendingPathComponent("history.json"))
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                            foreground: { Issue.record("Unexpected foreground fallback"); return nil },
                                            conversations: store)
        session.activeMode = .background
        session.draft.text = "Move this window left"
        let first = try target(100001)
        let other = try target(100002)
        session.appExperience.verified("move_window", in: first)
        session.appExperience.verified("move_window", in: other)
        #expect(session.backgroundDestinations.count == 2)
        let route = try #require(session.backgroundDestinations.last)
        let replacement = try target(first.pid, window: 200001)
        session.backgroundWindow = { _ in replacement }
        #expect(!session.submitDraft(destination: route.id))
        #expect(!session.isRunning && session.grant == nil && !session.draft.text.isEmpty)
        session.external = true
        #expect(session.backgroundDestinations.isEmpty)
        session.external = false
        store.setPrivate(true)
        #expect(session.backgroundDestinations.isEmpty && session.appExperience.routes.isEmpty)
    }

    @Test func selectedWindowReachesAdmissionInsteadOfTheForeground() throws {
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                            foreground: { nil })
        defer { session.emergencyStop() }
        session.activeMode = .background
        let first = try target(100001)
        session.appExperience.verified("move_window", in: first)
        session.appExperience.verified("move_window", in: try target(100002))
        session.draft.text = "Move this window left"
        session.backgroundWindow = { _ in first }
        let route = try #require(session.backgroundDestinations.last)
        // A fixture may have no writer. Admission still records the intended target.
        _ = session.submitDraft(destination: route.id)
        #expect(session.targetBundle == first.bundle)
        #expect(session.connection == nil && !session.preferences.effective.driveConsent)
    }

    @Test func switchingToWatchStopsWriterBeforeOpeningPicker() {
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!, foreground: { nil })
        session.draft.text = "Next task"
        session.isRunning = true
        #expect(session.canSwitchWorkspaceMode)
        session.nativeActionPending = true
        #expect(!session.canSwitchWorkspaceMode)
        session.nativeActionPending = false
        var opened = false
        session.chooseMode(.watch) {
            opened = true
            #expect(!session.isRunning && session.grant == nil)
        }
        #expect(opened && session.draft.text == "Next task")
    }
}
