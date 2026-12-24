import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct SharingSessionTests {
    private let domain = "CanopySharingTests." + UUID().uuidString
    private var settings: UserDefaults { UserDefaults(suiteName: domain)! }

    private func session(provider: String = "openai:gpt-6.2-sol") -> LiveSessionController {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        session.recordConnectedProviders([provider])
        return session
    }

    private func clean() { settings.removePersistentDomain(forName: domain) }

    @Test func choicesStartOffAndAreSavedPerCompany() {
        defer { clean() }
        let first = session()
        #expect(first.sharingChoices == SharingChoices())
        #expect(first.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(!first.setSharing(.text, company: "Unknown", enabled: true))
        let restarted = session(provider: "gemini:gemini-3.5-flash-lite")
        #expect(restarted.sharingChoices.allows(.text, company: "OpenAI"))
        #expect(!restarted.sharingChoices.allows(.pictures, company: "OpenAI"))
        restarted.beginSharingForTask()
        #expect(!restarted.textAllowed && !restarted.picturesAllowed) // Google was never turned on.
    }

    @Test func turningOnWaitsForTheNextTask() {
        defer { clean() }
        let session = session()
        session.beginSharingForTask()
        session.taskStarted = true
        #expect(session.setSharing(.pictures, company: "OpenAI", enabled: true))
        session.beginSharingForTask() // Reusing the connection during a task changes nothing.
        #expect(session.sharingChoices.allows(.pictures, company: "OpenAI") && !session.picturesAllowed)
        session.taskStarted = false
        session.beginSharingForTask()
        #expect(session.picturesAllowed && !session.textAllowed)
    }

    @Test func turningOffStopsTheTaskThatUsesThatCompany() {
        defer { clean() }
        for (company, stops) in [("Google", false), ("OpenAI", true)] {
            let session = session()
            for name in ["Google", "OpenAI"] { session.setSharing(.text, company: name, enabled: true) }
            session.beginSharingForTask()
            #expect(session.textAllowed)
            session.isRunning = true
            #expect(session.setSharing(.text, company: company, enabled: false))
            #expect(session.isRunning != stops)
            #expect(!session.taskSharing.allows(.text, company: company))
            if stops { #expect(session.statusLine.contains("OpenAI")) }
            session.isRunning = false
        }
    }

    @Test func turningOffAppliesEvenWhenItCannotBeSaved() {
        defer { clean() }
        let session = session()
        #expect(session.setSharing(.text, company: "OpenAI", enabled: true))
        session.beginSharingForTask()
        settings.set(Data("changed elsewhere".utf8), forKey: Preferences.key)
        #expect(!session.setSharing(.text, company: "OpenAI", enabled: false))
        #expect(!session.sharingChoices.allows(.text, company: "OpenAI") && !session.taskSharing.allows(.text, company: "OpenAI"))
        session.beginSharingForTask()
        #expect(!session.textAllowed)
        #expect(!session.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(!session.sharingChoices.allows(.text, company: "OpenAI"))
    }

    @Test func damagedChoicesAreOffAndKeepOtherSettings() throws {
        defer { clean() }
        #expect(session().setSharing(.text, company: "OpenAI", enabled: true))
        let data = try #require(settings.data(forKey: Preferences.key))
        var record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for damaged in ["yes", ["openai": "text"], NSNull(), nil] as [Any?] {
            record["sharing"] = damaged
            settings.set(try JSONSerialization.data(withJSONObject: record), forKey: Preferences.key)
            let session = session()
            #expect(!session.preferences.unreadable)
            #expect(session.sharingChoices == SharingChoices())
        }
    }
}
