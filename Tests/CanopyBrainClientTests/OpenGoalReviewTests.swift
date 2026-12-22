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

    @Test func checkOnlyExplicitOpenDrafts() {
        for text in ["Open Notes.", "open Chrome", "open Calculator फिर टेक्स्ट एडिट खोलो",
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

extension OpenGoalReviewTests {
    @Test func installedExactNamesAndRefresh() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try fixture("Zed", id: "dev.zed.Zed", name: "Zéd", french: "Zed", spanish: "Zed")
        var catalog = OpenGoalReview.Catalog(roots: [root.resolvingSymlinksInPath()])
        for request in ["Zed", "ZÉD", "zed"] {
            guard case .unique(let app) = catalog.lookup(request) else { Issue.record("Missing exact match"); return }
            #expect(app.bundle == "dev.zed.Zed")
        }
        for request in ["Zed if I say yes", "Zed?", "Zed please wait", "Ze", "Zed.app",
                        "Zed --args", "dev.zed.Zed", "example.com", "file:///Zed.app",
                        "/Applications/Zed.app", "Zed.scpt", "Zed.sh", "Zed.dmg", "Zed.pkg",
                        "https://example.com", "Zed\n", "Zed; reboot"] {
            #expect(catalog.lookup(request) == .notFound)
        }
        _ = try fixture("Utilities/Cafe", id: "test.cafe", name: "Café", french: "Café", spanish: "Café")
        guard case .unique(let cafe) = catalog.lookup("CAFÉ") else { Issue.record("Miss did not refresh"); return }
        #expect(cafe.bundle == "test.cafe")
        _ = try fixture("Another", id: "test.another", name: "Cafe", french: "Other", spanish: "Other")
        guard case .ambiguous(let options) = catalog.lookup("cafe", refresh: true) else {
            Issue.record("A second installation must prevent launch"); return
        }
        #expect(options.count == 2)
    }

    @Test func ignoresEscapesAndInstallers() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try fixture("Outside", id: "test.outside", name: "Outside", french: "Outside", spanish: "Outside")
        _ = try fixture("Inside/Installer", id: "test.setup", name: "Setup", french: "Setup", spanish: "Setup")
        _ = try fixture("Inside/Notes", id: notes, name: "Notes", french: "Notes", spanish: "Notes")
        let inside = root.appending(path: "Inside")
        try FileManager.default.createSymbolicLink(at: inside.appending(path: "Escape.app"),
                                                  withDestinationURL: root.appending(path: "Outside.app"))
        var catalog = OpenGoalReview.Catalog(roots: [inside.resolvingSymlinksInPath()])
        for name in ["Outside", "Escape", "Installer", "Setup"] { #expect(catalog.lookup(name) == .notFound) }
        guard case .unique(let app) = catalog.lookup("नोट्स") else { Issue.record("Alias missing"); return }
        #expect(app.bundle == notes)
    }
}

extension OpenGoalReviewTests {
    @Test func rejectsScriptBundleAndDuplicateIdentity() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appending(path: "Runner.app/Contents")
        let executable = contents.appending(path: "MacOS/Runner")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.runner", "CFBundleName": "Runner",
                    "CFBundlePackageType": "APPL", "CFBundleExecutable": "Runner"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        _ = try fixture("First", id: "test.copy", name: "First", french: "First", spanish: "First")
        _ = try fixture("Second", id: "test.copy", name: "Second", french: "Second", spanish: "Second")
        var catalog = OpenGoalReview.Catalog(roots: [root.resolvingSymlinksInPath()])
        #expect(catalog.lookup("Runner") == .notFound)
        guard case .ambiguous(let choices) = catalog.lookup("First") else {
            Issue.record("Copies of a bundle must be ambiguous"); return
        }
        #expect(choices.count == 2)
    }
}

extension OpenGoalReviewTests {
    @Test func conditionalNamesNeverBecomeLocalLaunches() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["Zed if I say yes", "Zed later", "Zed please wait", "Don't open Zed", "Zed nahi",
                     "Zed baad", "Zed agar", "Zed जब", "Zed मत", "Zed नहीं", "Zed बाद", "Zed अगर"]
        for (index, name) in names.enumerated() {
            _ = try fixture("App \(index)", id: "test.name\(index)", name: name, french: name, spanish: name)
        }
        var catalog = OpenGoalReview.Catalog(roots: [root.resolvingSymlinksInPath()])
        for name in names { #expect(catalog.lookup(name) == .notFound) }
    }
}

extension OpenGoalReviewTests {
    @Test func installedNamesReachSignedLookupVerbatim() {
        for goal in ["Open Mail", "open Zéd Studio", "Open 3D Viewer", "open Mail, then inspect Notes"] {
            #expect(OpenGoalReview.check(goal, isPrivate: false) == .unchanged)
            #expect(OpenGoalReview.check(goal, isPrivate: true) == .refused)
        }
        for name in ["1Password", "Bitwarden", "KeePassXC", "Keychain Access", "KeychainAccess",
                     "Passwords", "LastPass", "Dashlane"] {
            #expect(OpenGoalReview.Catalog.excluded(name))
            #expect(OpenGoalReview.Catalog.excluded("com.example." + name.lowercased()))
            #expect(OpenGoalReview.check("open " + name, isPrivate: false) == .refused)
        }
    }
}
