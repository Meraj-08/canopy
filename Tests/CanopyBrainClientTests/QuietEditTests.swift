import Foundation
import Testing
@testable import CanopyBrainClient

/// Text runs without a question only when every native fact holds. Each near case still asks.
@MainActor
struct QuietEditTests {
    private let document = RiskControl(role: "AXTextArea", bundle: "com.apple.TextEdit")
    private let ready = QuietEdit(place: .madeByTask, appleSigned: true, windowClear: true)

    private func asks(_ text: String = "milk", replaces: Bool = false, field change: (inout RiskControl) -> Void = { _ in },
                      facts adjust: (inout QuietEdit) -> Void = { _ in }) -> Bool {
        var field = document, facts = ready
        change(&field)
        adjust(&facts)
        return GeneralAction.reviewedText(text, into: field, replaces: replaces, quiet: facts) != .run
    }

    @Test func aPlainDocumentRuns() {
        #expect(!asks())
        #expect(!asks("milk\neggs\nbread"))
        #expect(!asks("\n"))
        #expect(!asks("पानी और चाय"))
        #expect(!asks(facts: { $0.place = .privateFile }))
    }

    @Test func everyMissingFactAsks() {
        #expect(asks(facts: { $0.place = .unknown }))
        #expect(asks(facts: { $0.appleSigned = false }))
        #expect(asks(facts: { $0.windowClear = false }))
        #expect(asks(replaces: true))
        #expect(asks(field: { $0.bundle = "com.apple.Notes" }))
        #expect(asks(field: { $0.bundle = "com.apple.TextEdit.copy" }))
        #expect(asks(field: { $0.role = "AXTextField" }))
        #expect(asks(field: { $0.surface = .dialog }))
        #expect(asks(field: { $0.web = true }))
        #expect(asks(field: { $0.page = "https://example.com" }))
        #expect(asks(field: { $0.sensitiveWord = true }))
        #expect(asks(field: { $0.secure = true }))
        #expect(asks(field: { $0.hints = ["Password"] }))
        // Nothing is assumed when the caller supplies no facts.
        #expect(GeneralAction.reviewedText("milk", into: document, replaces: false).asks)
    }

    @Test func riskyTextStillAsks() {
        #expect(asks("one\ttwo"))
        #expect(asks("one\rtwo"))
        #expect(asks("one\u{2028}two"))
        #expect(asks(String(repeating: "a", count: 2049)))
        #expect(asks("sk-ant-api03-" + String(repeating: "Ab3", count: 30)))
        #expect(asks("abc\u{202E}def"))
        #expect(asks(""))
    }

    @Test func onlyAProvenPrivateFolderIsPrivate() {
        let good = PrivatePlace.Facts(isLocalVolume: true, isCloudItem: false, parts: ["Documents", "plan.txt"])
        func check(_ change: (inout PrivatePlace.Facts) -> Void) -> Bool {
            var facts = good
            change(&facts)
            return PrivatePlace.isPrivate(facts)
        }
        #expect(PrivatePlace.isPrivate(good))
        #expect(!check { $0.isLocalVolume = nil })
        #expect(!check { $0.isLocalVolume = false })
        #expect(!check { $0.isCloudItem = nil })
        #expect(!check { $0.isCloudItem = true })
        #expect(!check { $0.parts = nil })
        #expect(!check { $0.parts = [] })
        for folder in ["Public", "Library", "Dropbox", "Dropbox (Work)", "OneDrive - Company", "Google Drive", ".ssh"] {
            #expect(!check { $0.parts = [folder, "plan.txt"] }, "\(folder)")
        }
        #expect(!check { $0.parts = ["Library", "CloudStorage", "Box-Box", "plan.txt"] })
    }

    @Test func aFileIsJudgedWhereItReallyIs() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "quiet-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        for folder in ["Documents", "Public"] {
            try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        let plain = home.appending(path: "Documents/plan.txt"), open = home.appending(path: "Public/plan.txt")
        let link = home.appending(path: "Documents/link.txt")
        for file in [plain, open] { try Data("a".utf8).write(to: file) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: open)
        #expect(PrivatePlace.isPrivate(PrivatePlace.facts(plain, home: home)))
        #expect(!PrivatePlace.isPrivate(PrivatePlace.facts(open, home: home)))
        #expect(!PrivatePlace.isPrivate(PrivatePlace.facts(link, home: home)))
        #expect(!PrivatePlace.isPrivate(PrivatePlace.facts(home.appending(path: "Documents/none.txt"), home: home)))
        #expect(!PrivatePlace.isPrivate(PrivatePlace.facts(URL(filePath: "/etc/hosts"), home: home)))
    }

    @Test func scriptsPagesAndOddAddressesAreNotPlainDocuments() {
        for reference in [nil, "", "file:///Users/me/run.command", "file:///Users/me/page.html", "file://server/plan.txt",
                          "https://example.com/plan.txt", "plan.txt"] as [String?] {
            #expect(!PrivatePlace.isPrivateDocument(reference), "\(reference ?? "nil")")
        }
    }

    @Test func aBundleNameAloneIsNotApple() {
        // This test process is not TextEdit, whatever name is claimed for it.
        #expect(!AppleSignature.matches(pid: getpid(), bundle: "com.apple.TextEdit"))
        #expect(!AppleSignature.matches(pid: 0, bundle: "com.apple.TextEdit"))
        #expect(!AppleSignature.matches(pid: 1, bundle: "com.example.app"))
        #expect(!AppleSignature.matches(pid: 1, bundle: "com.apple.x\" or anchor apple"))
    }
}

/// New items and folder names. Every near case keeps its question.
@MainActor
struct QuietFolderTests {
    private func item(_ label: String, _ bundle: String = "com.apple.finder", menu: String = "File") -> RiskControl {
        var item = RiskControl(role: "AXMenuItem", label: label, bundle: bundle, surface: .menu)
        item.menuBar = menu
        return item
    }

    private func asks(_ item: RiskControl, submenu: String? = nil, signed: Bool = true, clear: Bool = true, isPrivate: Bool = true) -> Bool {
        QuietMenu.risk(item, submenu: submenu, appleSigned: signed, windowClear: clear, privateFolder: isPrivate) != .run
    }

    @Test func exactItemsRun() {
        #expect(!asks(item("New Folder")))
        #expect(!asks(item("New Finder Window")))
        #expect(!asks(item("New Tab")))
        for view in ["as Icons", "as List", "as Columns", "as Gallery"] {
            #expect(!asks(item(view, "com.apple.finder", menu: "View")), "\(view)")
        }
        #expect(!asks(item("New", "com.apple.TextEdit")))
        #expect(!asks(item("New Note", "com.apple.Notes")))
        #expect(!asks(item("New Reminder", "com.apple.reminders")))
        #expect(!asks(item("New Message", "com.apple.mail")))
        for view in ["Thumbnails", "Hide Sidebar", "Single Page", "Two Pages", "Continuous Scroll",
                     "Zoom In", "Zoom Out", "Actual Size"] {
            #expect(!asks(item(view, "com.apple.Preview", menu: "View")), "\(view)")
        }
        #expect(!asks(item("Find…", "com.apple.TextEdit", menu: "Edit"), submenu: "Find"))
        #expect(!asks(item("Find…", "com.apple.Safari", menu: "Edit"), submenu: "Find"))
    }

    @Test func similarItemsStillAsk() {
        for label in ["New Folder with Selection", "New Folder with Selection (2 Items)", "New Smart Folder", "Move to Trash",
                      "Move to", "Empty Trash", "Empty Trash…", "Duplicate", "Share", "Share…", "Export…", "Import…",
                      "Revert", "Close", "Open Recent", "Create Folder"] {
            #expect(asks(item(label)), "\(label)")
        }
        #expect(asks(item("Find and Replace…", "com.apple.TextEdit", menu: "Edit"), submenu: "Find"))
        #expect(asks(item("Find…", "com.apple.Safari", menu: "Edit"), submenu: nil))
        #expect(asks(item("Find…", "com.apple.Safari", menu: "Edit"), submenu: "Find", signed: false))
        // MenuPath submenu restriction stays enforced: non-plain/deep submenus still ask.
        #expect(QuietMenu.risk(item("Copy", "com.apple.finder", menu: "File"), parents: ["Share"],
                               appleSigned: true, windowClear: true, privateFolder: true).asks)
        #expect(QuietMenu.risk(item("Find…", "com.apple.TextEdit", menu: "Edit"), parents: ["Edit", "Find"],
                               appleSigned: true, windowClear: true, privateFolder: true).asks)
        #expect(asks(item("New Reminder", "com.example.reminders")))
        #expect(asks(item("New Reminder", "com.apple.reminders", menu: "Edit")))
        #expect(asks(item("New Reminder", "com.apple.reminders"), signed: false))
        #expect(asks(item("New Reminder", "com.apple.reminders"), clear: false))
        #expect(asks(item("New Reminder List", "com.apple.reminders")))
        for label in ["Reply", "Reply All", "Forward", "Send Again", "Send", "Save"] {
            #expect(asks(item(label, "com.apple.mail", menu: label == "Save" ? "File" : "Message")), "\(label)")
        }
    }

    @Test func namedAppleButtonsAreStrict() {
        let newReminder = RiskControl(role: "AXButton", label: "New Reminder", bundle: "com.apple.reminders")
        #expect(QuietMenu.buttonRisk(newReminder, appleSigned: true, windowClear: true, windowTitle: "Errands") == .run)
        #expect(QuietMenu.buttonRisk(newReminder, appleSigned: false, windowClear: true, windowTitle: "Errands").asks)
        #expect(QuietMenu.buttonRisk(newReminder, appleSigned: true, windowClear: false, windowTitle: "Errands").asks)

        let about = RiskControl(role: "AXButton", label: "About", bundle: "com.apple.systempreferences")
        #expect(QuietMenu.buttonRisk(about, appleSigned: true, windowClear: true, windowTitle: "General") == .run)
        #expect(QuietMenu.buttonRisk(about, appleSigned: true, windowClear: true, windowTitle: "Appearance").asks)
        #expect(QuietMenu.buttonRisk(about, appleSigned: false, windowClear: true, windowTitle: "General").asks)
        #expect(QuietMenu.buttonRisk(about, appleSigned: true, windowClear: false, windowTitle: "General").asks)
        let other = RiskControl(role: "AXButton", label: "Software Update", bundle: "com.apple.systempreferences")
        #expect(QuietMenu.buttonRisk(other, appleSigned: true, windowClear: true, windowTitle: "General").asks)
    }

    @Test func axShortcutModifiersIncludeOptionAndShift() {
        #expect(QuietMenu.expectedAXModifiers(for: "cmd+f") == 0)
        #expect(QuietMenu.expectedAXModifiers(for: "shift+cmd+n") == 1)
        #expect(QuietMenu.expectedAXModifiers(for: "alt+cmd+2") == 2)
        #expect(QuietMenu.expectedAXModifiers(for: "alt+shift+cmd+2") == 3)
        #expect(QuietMenu.expectedAXModifiers(for: "ctrl+cmd+q") == nil)
        #expect(QuietMenu.expectedAXModifiers(for: "return") == nil)
    }

    @Test func aNewFolderNeedsAPrivatePlace() {
        #expect(asks(item("New Folder"), isPrivate: false))
        #expect(asks(item("New Folder"), signed: false))
        #expect(asks(item("New Folder"), clear: false))
    }

    private func place() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "folder-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func add(_ name: String, to parent: URL) throws {
        try FileManager.default.createDirectory(at: parent.appending(path: name), withIntermediateDirectories: false)
    }

    @Test func onlyAFolderMadeJustNowAndEmptyIsOurs() throws {
        let parent = try place()
        defer { try? FileManager.default.removeItem(at: parent) }
        try add("old", to: parent)
        let start = Date()
        try add("untitled folder", to: parent)
        #expect(MadeFolder(parent: parent, name: "untitled folder", since: start) != nil)
        #expect(MadeFolder(parent: parent, name: "old", since: start) == nil)
        #expect(MadeFolder(parent: parent, name: "missing", since: start) == nil)
        #expect(MadeFolder(parent: parent, name: "../" + parent.lastPathComponent, since: start) == nil)
        // New Folder with Selection leaves the user's files inside.
        try add("New Folder With Items", to: parent)
        try Data().write(to: parent.appending(path: "New Folder With Items/mine.txt"))
        #expect(MadeFolder(parent: parent, name: "New Folder With Items", since: start) == nil)
        try Data().write(to: parent.appending(path: "file"))
        #expect(MadeFolder(parent: parent, name: "file", since: start) == nil)
    }

    @Test func aUsedNameOrASwappedFolderStops() throws {
        let parent = try place()
        defer { try? FileManager.default.removeItem(at: parent) }
        try add("Taken", to: parent)
        let start = Date()
        try add("untitled folder", to: parent)
        var made = try #require(MadeFolder(parent: parent, name: "untitled folder", since: start))
        #expect(made.canBeNamed("Receipts"))
        #expect(!made.canBeNamed("Taken"))
        #expect(!made.canCommit("Receipts"))
        made.typed = "Receipts"
        #expect(made.canCommit("Receipts"))
        #expect(!made.canCommit("Receipt"))
        #expect(!made.canCommit(nil))
        #expect(!made.canBeNamed("Other"))
        try add("Receipts", to: parent)
        #expect(!made.canCommit("Receipts") && !made.isNamed)
        try FileManager.default.removeItem(at: parent.appending(path: "Receipts"))
        try FileManager.default.moveItem(at: parent.appending(path: "untitled folder"), to: parent.appending(path: "Receipts"))
        #expect(made.isNamed && !made.canCommit("Receipts"))
        // Another folder with the first name is not ours.
        try add("untitled folder", to: parent)
        #expect(!made.isUntouched)
    }

    @Test func onlyPlainNamesRun() {
        for name in ["Receipts", "रसीदें", "Trip 2026"] { #expect(MadeFolder.isPlainName(name), "\(name)") }
        for name in ["", " Receipts", "Receipts ", "a/b", "a:b", "tool.app", ".hidden", "a\nb", "a\tb", "a\u{202E}b",
                     String(repeating: "a", count: 201)] {
            #expect(!MadeFolder.isPlainName(name), "\(name)")
        }
    }

    @Test func theNameRuleCoversOnlyTheFinderField() {
        let facts = QuietEdit(place: .newFolderName, appleSigned: true, windowClear: true)
        let field = RiskControl(role: "AXTextField", label: "untitled folder", bundle: "com.apple.finder")
        // Verify QuietEdit's strict gate directly (note: 86c3e4c5's GeneralAction.reviewedText
        // still auto-runs Finder AXTextField edits pending permission-incompatibility decision).
        #expect(facts.allows("Receipts", into: field, replaces: true))
        #expect(!facts.allows("a.app", into: field, replaces: true))
        var other = field
        other.surface = .dialog
        #expect(!facts.allows("Receipts", into: other, replaces: true))
        #expect(!QuietEdit().allows("Receipts", into: field, replaces: true))
        var unsigned = facts
        unsigned.appleSigned = false
        #expect(!unsigned.allows("Receipts", into: field, replaces: true))
    }
}
