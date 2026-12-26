import Foundation
import Testing
@testable import CanopyBrainClient

struct OpenGoalReviewTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let notes = "com.apple.Notes"
    private let preview = "com.apple.Preview"

    // Metadata only. No executables, Launch Services registration or installed apps.
    private func fixture(_ filename: String, id: String, name: String, french: String,
                         spanish: String) throws -> OpenGoalReview.Application {
        let url = root.appending(path: filename + ".app")
        let contents = url.appending(path: "Contents")
        func write(_ values: [String: String], _ path: String) throws {
            let file = contents.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: file)
        }
        try write(["CFBundleIdentifier": id, "CFBundleName": name, "CFBundlePackageType": "APPL",
                   "CFBundleDevelopmentRegion": "en"], "Info.plist")
        try write(["CFBundleDisplayName": french], "Resources/fr.lproj/InfoPlist.strings")
        try write(["CFBundleName": spanish], "Resources/es.lproj/InfoPlist.strings")
        #expect(OpenGoalReview.Application(url: url, expected: "wrong.bundle") == nil)
        return try #require(OpenGoalReview.Application(url: url, expected: id))
    }

    @Test func otherLanguagesAndStrongerNames() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try fixture("Notebook", id: notes, name: "Memo", french: "Carnet", spanish: "Notas")
        let b = try fixture("Viewer", id: preview, name: "Viewer", french: "Notebook", spanish: "Memo")
        let apps = [b, a]
        for name in ["Notebook", "Memo", "CARNET", "Notas", "com.apple.notes"] {
            #expect(OpenGoalReview.resolve(name, among: apps) == "open notes")
        }
        #expect(OpenGoalReview.resolve("Carn", among: apps) == nil)
        #expect(OpenGoalReview.resolve("Viewer", among: apps) == "open preview")
    }

    @Test func tiesAndUntrustedIdentitiesRefuse() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try fixture("One", id: notes, name: "Shared", french: "Même", spanish: "Solo")
        let b = try fixture("Two", id: preview, name: "Shared", french: "Même", spanish: "Shared")
        let c = try fixture("Copy", id: notes, name: "Other", french: "Autre", spanish: "Otro")
        let d = try fixture("Fake", id: "other.bundle", name: "Fake", french: "Faux", spanish: "Falso")
        for name in ["Shared", "Même"] {
            #expect(OpenGoalReview.resolve(name, among: [a, b]) == nil)
            #expect(OpenGoalReview.resolve(name, among: [b, a]) == nil)
        }
        #expect(OpenGoalReview.resolve("Solo", among: [a, c]) == nil)
        #expect(OpenGoalReview.resolve("Falso", among: [d]) == nil)
    }

    @Test func translationsCannotClaimAnAbsentApp() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try fixture("Viewer", id: preview, name: "Viewer", french: "Notes", spanish: notes)
        #expect(OpenGoalReview.resolve("Notes", among: [other]) == nil)
        #expect(OpenGoalReview.resolve(notes, among: [other]) == nil)
    }

    // Page controls ask in a browser only when ActionRisk knows it is one.
    @Test func everyOpenableBrowserHasBrowserApprovals() {
        for name in ["safari", "google chrome", "brave browser", "microsoft edge", "firefox"] {
            #expect(OpenGoalReview.applications[name].map(ActionRisk.isBrowser) == true, "\(name)")
        }
    }

    @Test func checkOnlyExplicitOpenDrafts() {
        for text in ["Open Notes.", "open Chrome", "open Brave Browser", "open Microsoft Edge", "open Firefox", "open Calculator फिर टेक्स्ट एडिट खोलो",
                     "open Safari on the right", "type open example.com", "describe Notes"] {
            #expect(OpenGoalReview.check(text, isPrivate: false) == .unchanged)
        }
        #expect(OpenGoalReview.check("Open Aperçu.", isPrivate: false) == .lookup("Aperçu"))
        #expect(OpenGoalReview.check("open \"Vista Previa\"", isPrivate: false) == .lookup("Vista Previa"))
        #expect(OpenGoalReview.check("open COM.APPLE.NOTES", isPrivate: false) == .lookup(notes))
        #expect(OpenGoalReview.check("open Aperçu", isPrivate: true) == .refused)
    }

    @Test func preservesPunctuatedInstantAndMultiStepGoals() {
        for text in ["Open Notes!", "open Chrome?", "Open नोट्स।",
                     "Open TextEdit. Then type Hello World",
                     "Open a new blank TextEdit document.",
                     "Open a new document in TextEdit, then write “Hello!”",
                     #"Open TextEdit and type "create a new document""#,
                     "Open TextEdit, create a new blank document, and type Canopy test.",
                     "Open Safari, then open Notes. End with Notes active."] {
            #expect(OpenGoalReview.check(text, isPrivate: false) == .unchanged)
        }
        for text in ["Open Notes.com!", "Open Notes. --args", "Open Safari, then open example.com",
                     "Open Notes. Then open mailto:a@example.com", "Open Notes, file:///tmp/test"] {
            #expect(OpenGoalReview.check(text, isPrivate: false) == .refused)
        }
    }

    @Test func quotedDictationIsDataButOtherDestinationsAreStillChecked() {
        for text in [#"Open TextEdit and type "Hello!""#,
                     "Open TextEdit, then insert ‘Hello, world!’",
                     "Open TextEdit फिर लिखो “नमस्ते, दुनिया!”",
                     "Open TextEdit phir likho 'नमस्ते!'",
                     #"Open TextEdit then type "first - second!" and append “नमस्ते.”"#,
                     "Open TextEdit, then type ‘then open example.com’"] {
            #expect(OpenGoalReview.check(text, isPrivate: false) == .unchanged)
        }
        for text in [#"Open TextEdit and type "Hello!" then open example.com"#,
                     "Open a new document at https://example.com",
                     #"Open Safari and open "mailto:user@example.com""#,
                     #"Open TextEdit --args and type "Hello!""#] {
            #expect(OpenGoalReview.check(text, isPrivate: false) == .refused)
        }
    }

    @Test func unsupportedDestinationsNeverFallThrough() {
        for name in ["example.com.", "github.com/trending", "https://example.com", "http://127.0.0.1",
                     "user:pass@example.com", "host.local", "localhost", "127.1", "[::1]", "mailto:a@example.com?subject=Hello%20there",
                     "mailto:a@example.com?bcc=x@example.com", "mailto:a@example.com?body=%0d%0aTo:other",
                     "file:///Applications/Notes.app", "javascript:alert(1)", "data:text/plain,x", "../Notes",
                     "Notes..", "Notes --args", "Notes -h", "Terminal", "Notes\nopen Safari", "A\u{202e}pp", "foo\\bar", "not.an.app", "notes; reboot"] {
            for target in [name, "\"\(name)\""] {
                #expect(OpenGoalReview.check("open " + target, isPrivate: false) == .refused)
                #expect(OpenGoalReview.check("open " + target, isPrivate: true) == .refused)
            }
        }
    }
}
