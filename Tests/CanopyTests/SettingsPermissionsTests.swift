@testable import Canopy
@testable import CanopyBrainClient
import Foundation
import Testing

@MainActor
struct SettingsPermissionsTests {
    @Test func managingAccessDoesNotGrantSharingControlOrListening() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        var opened = [URL]()
        run.settings.actions.openURL = { opened.append($0) }
        let control = run.session.preferences.effective.driveConsent
        for item in [CanopyPermission.screenRecording, .accessibility, .microphone] {
            run.settings.send(.openPermission(item))
            #expect(opened.last == item.systemSettingsURL)
        }
        #expect(mac.asked.isEmpty)
        #expect(run.settings.content.windowSharingStatus == "Off")
        #expect(run.session.sharingChoices.companies.isEmpty && !run.session.liveEnabled)
        #expect(run.session.preferences.effective.driveConsent == control)
    }

    @Test func memoryAndHistoryDeleteIndependently() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let session = run.session
        let store = session.conversations
        let id = try #require(store.begin(goal: "Keep this task", mode: "guide"))
        store.finish(id, status: .completed)
        let notes = session.appNotes
        try notes.save("Use compact layout", id: nil, bundle: "example.editor", name: "Editor")
        session.appExperience.hints.enabled = true
        session.appExperience.hints.record("scroll", result: .success(""),
            in: .init(bundle: "example.editor", build: "1", launch: Date()))
        session.isRunning = true
        run.settings.send(.clearNotes)
        #expect(notes.library != nil && !session.appExperience.hints.entries.isEmpty)
        session.isRunning = false
        run.settings.send(.clearNotes)
        #expect(notes.library == nil && session.appExperience.hints.entries.isEmpty)
        #expect(AppNotes(storage: mac.notesStore).library == nil)
        #expect(store.conversations.map(\.title) == ["Keep this task"])

        try notes.save("Keep this note", id: nil, bundle: "example.editor", name: "Editor")
        run.settings.send(.clearHistory)
        #expect(store.conversations.isEmpty)
        let reopened = mac.launch()
        #expect(reopened.session.conversations.conversations.isEmpty)
        #expect(reopened.session.appNotes.library?.notes.first?.text == "Keep this note")
    }

    @Test func privateTaskCannotEnableAppLearningThroughSettings() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let session = run.session
        session.appExperience.hints.enabled = true
        session.conversations.setPrivate(true)
        run.settings.refresh()
        #expect(!run.settings.content.canChangeAppHints)
        var proposed = run.settings.content
        proposed.learnAppHints = true
        run.settings.apply(proposed)
        let id = try #require(session.conversations.begin(goal: "Private task", mode: "guide"))
        session.conversations.finish(id, status: .completed)
        #expect(!session.appExperience.hints.enabled && session.appExperience.hints.entries.isEmpty)
        #expect(session.appNotes.library == nil)
        session.conversations.setPrivate(false)
        #expect(session.conversations.conversations.isEmpty)
    }
}
