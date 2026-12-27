import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

struct EverydayActionTests {
    private func temporaryHome() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
        guard let real = realpath(directory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(real) }
        return URL(filePath: String(cString: real), directoryHint: .isDirectory)
    }

    @Test func lockedNotesCannotBeApproved() {
        let risk = QuietRowSelection.risk(.init(bundle: "com.apple.Notes", appleSigned: true,
            windowClear: true, container: .listView, rowName: "Trip", canSetSelection: true, isLockedNote: true))
        guard case .refuse = risk else { Issue.record("Locked notes must never be selected"); return }
    }
}

extension EverydayActionTests {
    @Test func multilingual() {
        let cases: [(EverydayIntent, String, String, String)] = [
            (.newNote, "new note", "नया नोट बनाओ", "naya note banao"),
            (.open("Trip"), "open note Trip", "Trip नोट खोलो", "Trip note kholo"),
            (.append("Tea"), "append Tea", "अंत में Tea जोड़ो", "end mein Tea jodo"),
            (.insert("Tea"), "insert Tea at cursor", "कर्सर पर Tea लिखो", "cursor par Tea likho"),
            (.heading, "make heading", "शीर्षक बनाओ", "heading banao"),
            (.bold, "make bold", "बोल्ड करो", "bold karo"),
            (.checklist, "make checklist", "चेकलिस्ट बनाओ", "checklist banao"),
            (.tick("Tea"), "tick Tea", "Tea पर टिक करो", "Tea tick karo"),
            (.select("Trip"), "select Trip", "Trip चुनो", "Trip chuno"),
            (.rename("Trip", "Plan"), "rename Trip to Plan", "Trip का नाम Plan रखो", "Trip ka naam Plan rakho"),
            (.folder("Trip"), "new folder Trip", "Trip फ़ोल्डर बनाओ", "Trip folder banao"),
            (.move("Trip", "Work"), "move Trip to Work", "Trip को Work में ले जाओ", "Trip ko Work mein le jao"),
            (.copy("Trip", "Work"), "copy Trip to Work", "Trip को Work में कॉपी करो", "Trip ko Work mein copy karo"),
            (.trash("Trip"), "trash Trip", "Trip को ट्रैश में डालो", "Trip ko trash mein dalo")
        ]
        for (intent, en, hi, mixed) in cases {
            for command in [en, hi, mixed] {
                #expect(CommandIntentParser.everyday(command) == intent, "\(command)")
            }
        }
        #expect(CommandIntentParser.everyday("empty trash") == nil)
        #expect(CommandIntentParser.everyday("delete Trip permanently") == nil)
    }

    @Test func notesRequireExactEffect() throws {
        let base = NoteState(folder: "Work", titles: ["Trip", "Home"], selected: "Trip",
                             text: "Trip\nTea", range: NSRange(location: 5, length: 3), items: ["Tea": false],
                             fonts: [.init(name: "Regular", size: 12)])
        for intent: EverydayIntent in [.newNote, .open("Home"), .append("!"), .insert("!"),
                                        .heading, .bold, .checklist, .tick("Tea")] {
            var before = base
            if intent == .insert("!") { before.range.length = 0 }
            if intent == .checklist { before.items = [:] }
            var after = before
            switch intent {
            case .newNote: after.selected = ""; after.text = ""; after.titles.append("")
            case .open: after.selected = "Home"; after.text = "Home"
            case .append: after.text += "!"
            case .insert: after.text = "Trip\n!Tea"
            case .tick: after.items["Tea"] = true
            case .checklist: after.items["Tea"] = false
            default:
                after.style = intent
                #expect(!before.proves(intent, after))
                after.fonts = [.init(name: "Bold", size: 16)]
            }
            #expect(before.proves(intent, after))
            #expect(!before.proves(intent, before))
            after.folder = "Other"
            #expect(!before.proves(intent, after))
            before.titles += before.titles
            #expect(!before.allows(intent))
            before = base
            before.locked = true
            #expect(!before.allows(intent))
        }
    }

    @Test(arguments: [EverydayIntent.select("Trip"), .rename("Trip", "Plan"), .folder("New"),
                      .move("Trip", "Work"), .copy("Trip", "Work"), .trash("Trip")])
    func finderNeedsAppAndDiskProof(intent: EverydayIntent) throws {
        let home = try temporaryHome()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Trip")
        try Data("test".utf8).write(to: source)
        let view = FinderView(folder: root, rows: [source, work])
        let plan = try FinderPlan(intent, view, home: home)
        #expect(!plan.proves(view))
        var wrong = view
        wrong.rows += view.rows
        #expect(throws: Error.self) { try FinderPlan(intent, wrong, home: home) }
        var after = view
        try plan.apply(select: { after.selected = [$0] }, trash: { url in
            let bin = root.appendingPathComponent("FakeTrash")
            try FileManager.default.moveItem(at: url, to: bin)
            return bin
        })
        #expect(!plan.proves(view))
        switch intent {
        case .trash: after.rows.removeFirst()
        case .rename: after.rows[0] = root.appendingPathComponent("Plan")
        case .folder: after.rows.append(root.appendingPathComponent("New", isDirectory: true))
        case .move, .copy:
            if intent == .move("Trip", "Work") { after.rows.removeFirst() }
            after.rows.append(work.appendingPathComponent("Trip"))
        default: break
        }
        #expect(plan.proves(after))
        after.folder = work
        #expect(!plan.proves(after))
    }
}

extension EverydayActionTests {
    @Test func finderRejectsRacesAndUnsafePaths() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Trip.txt")
        let dest = root.appendingPathComponent("Plan.txt")
        try Data("initial".utf8).write(to: source)
        let view = FinderView(folder: root, rows: [source])
        let plan = try FinderPlan(.rename("Trip.txt", "Plan.txt"), view, home: home)
        #expect(throws: Error.self) {
            try plan.apply(select: { _ in }, trash: { $0 }, authorize: { false })
        }
        #expect(fm.fileExists(atPath: source.path))
        try Data("keep".utf8).write(to: dest)
        #expect(!plan.current(view))
        #expect(throws: Error.self) { try plan.apply(select: { _ in }, trash: { $0 }) }
        #expect(try Data(contentsOf: dest) == Data("keep".utf8))
        for intent: EverydayIntent in [.rename("Trip.txt", "../Plan"), .folder(".Trash"),
                                        .trash("Trip"), .move("Trip.txt", ".."), .select("Other")] {
            #expect(throws: Error.self) { try FinderPlan(intent, view, home: home) }
        }
        let alias = root.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: source)
        #expect(throws: Error.self) {
            try FinderPlan(.trash("Alias"), FinderView(folder: root, rows: [alias]), home: home)
        }
        let stale = try FinderPlan(.trash("Trip.txt"), view, home: home)
        try Data("replacement".utf8).write(to: source, options: .atomic)
        #expect(!stale.current(view))
    }
}

extension EverydayActionTests {
    @Test func emptyFolderAndBlankNote() {
        let empty = NoteState(folder: "Work", titles: [], selected: "", text: "", range: NSRange(), items: [:])
        var blank = empty
        blank.titles = [""]
        #expect(empty.proves(.newNote, blank))
        var filled = blank
        filled.text = "Trip"
        filled.selected = "Trip"
        filled.titles = ["Trip"]
        #expect(blank.proves(.append("Trip"), filled))
        #expect(blank.proves(.insert("Trip"), filled))
        #expect(!blank.proves(.append("Tea"), filled))
        #expect(CommandIntentParser.everyday("In Notes, make bold") == .bold)
        #expect(CommandIntentParser.everyday("Finder mein Trip chuno") == .select("Trip"))
        #expect(CommandIntentParser.everyday("नोट्स में नया नोट बनाओ") == .newNote)
        #expect(CommandIntentParser.everyday("In Finder, make bold") == nil)
    }
}

extension EverydayActionTests {
    @Test func permanentDeletionIsNeverAnApproval() {
        for label in ["Empty Trash…", "Delete Immediately…", "Delete Permanently"] {
            let item = RiskControl(role: "AXMenuItem", label: label, bundle: "com.apple.finder", surface: .menu)
            guard case .refuse = ActionRisk.press(item) else { Issue.record("Allowed \(label)"); continue }
        }
        for key in ["cmd+shift+delete", "cmd+alt+delete", "cmd+shift+backspace"] {
            guard case .refuse = ActionRisk.shortcut(key, bundle: "com.apple.finder", field: nil)
            else { Issue.record("Allowed \(key)"); continue }
        }
    }
}

extension EverydayActionTests {
    @Test func hiddenNamesAndUnsupportedItems() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Budget.txt")
        try Data("draft".utf8).write(to: source)
        try fm.setAttributes([.extensionHidden: true], ofItemAtPath: source.path)
        let view = FinderView(folder: root, rows: [source])
        let plan = try FinderPlan(.rename("Budget", "Plan"), view, home: home)
        #expect(plan.destination?.lastPathComponent == "Plan.txt")
        #expect(plan.title.contains("Budget.txt"))
        let twin = root.appendingPathComponent("Budget")
        try Data().write(to: twin)
        #expect(throws: Error.self) {
            try FinderPlan(.select("Budget"), FinderView(folder: root, rows: [source, twin]), home: home)
        }
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: source.path)
        #expect(!plan.current(view))
        let app = root.appendingPathComponent("Sample.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: false)
        #expect(throws: Error.self) {
            try FinderPlan(.trash("Sample.app"), FinderView(folder: root, rows: [app]), home: home)
        }
    }
}

extension EverydayActionTests {
    private func signed(_ fields: [String: String]) throws -> DesktopAction {
        let command: [String: Any] = ["cmd_id": "c", "kind": "everyday", "args": fields]
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: command))
    }

    @Test func localRequestCanOnlyRestrictSignedIntent() throws {
        let cases: [([String: String], String)] = [
            (["operation": "trash", "item": "Trip"], "select Trip"),
            (["operation": "trash", "item": "Trip"], "trash Plan"),
            (["operation": "move", "item": "Trip", "destination": "Work"], "move Trip to Home"),
            (["operation": "rename", "item": "Trip", "new_name": "Work"], "rename Trip to Home"),
            (["operation": "append", "payload": "Tea"], "append Coffee"),
            (["operation": "open", "item": "Trip"], "open note Plan"),
            (["operation": "trash", "item": "Café"], "trash Cafe\u{301}")
        ]
        var writes = 0
        for (fields, local) in cases {
            let args = try signed(fields).args
            #expect(EverydayIntent(signed: args) != nil)
            for request in [local, nil, "unknown"] {
                if EverydayIntent.checked(signed: args, local: request) != nil { writes += 1 }
            }
        }
        #expect(writes == 0)
        let args = try signed(["operation": "rename", "item": "Trip", "new_name": "Plan"]).args
        for request in ["rename Trip to Plan", "Trip का नाम Plan रखो", "Trip ka naam Plan rakho"] {
            #expect(EverydayIntent.checked(signed: args, local: request) == .rename("Trip", "Plan"))
        }
    }

    @Test func proofMatchesPythonSigner() throws {
        let vectors: [([String: String], String)] = [
            (["operation": "replace_selection", "item": "Tea", "payload": "चाय"],
             "234cd14aee915d3c49b938f7882ba97529cba8e04172e982e0d3e531b34234c6"),
            (["operation": "rename", "item": "Trip", "new_name": "Plan"],
             "54bec9b26e5502b687fe8651b8f7372b3525ac225d4bc6f5056d2ac124a261df"),
            (["operation": "append", "payload": "चाय"],
             "2ba5c0686397e48d36db29eb7aa3cff227bf5a5c66ec721a9364582490425557"),
            (["operation": "move", "item": "Trip", "destination": "Work"],
             "695087f4e941220e8f2e7d41e4390361df4bb8cb9637b853c8f3a2babda47c45"),
            (["operation": "new_note"], "13d6bb77731900eef897e44b6c730461ec9f4f97677b1d96e39cddeb74c68f81")
        ]
        for (var fields, expected) in vectors {
            fields["review"] = "required"
            let bytes = try signed(fields).signedContent(signature: "test")
            let proof = HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: Data(repeating: 107, count: 32)))
            #expect(proof.map { String(format: "%02x", $0) }.joined() == expected)
        }
    }

    @Test func requiresSignedRequest() throws {
        func route(_ args: String, bundle: String = "com.apple.finder", general: Bool = true) throws -> ActionRisk.Route? {
            let json = #"{"cmd_id":"c","kind":"everyday","args":\#(args)}"#
            let action = try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8))
            return ActionRisk.route(action, bundle: bundle, general: general)
        }
        let finder = #"{"operation":"trash","item":"Report"}"#
        #expect(try route("{}") == nil)
        #expect(try route(finder) == .everyday)
        #expect(try route(#"{"operation":"open","item":"Trip"}"#, bundle: "com.apple.Notes") == .everyday)
        #expect(try route(finder, bundle: "com.apple.Notes") == nil)
        #expect(try route(finder, general: false) == nil)
        #expect(try route(finder, bundle: "com.apple.mail") == nil)
        #expect(try route(#"{"operation":"trash","item":"Report","target":"Trip"}"#) == nil)
        #expect(try route(#"{"target":"Report"}"#) == nil)
        #expect(try route(#"{"operation":"trash"}"#) == nil)
    }
}

extension EverydayActionTests {
    @Test func noteIndicatorsStayWithTheirOwnRows() throws {
        // Window > list > two rows, with nested AX cells and a status image.
        let parents = [1: 0, 2: 1, 3: 1, 4: 2, 5: 3, 6: 4, 7: 5]
        let labels = [6: "Locked Note", 7: "Shared"]
        func status(_ row: Int) -> NoteIndicators? {
            NoteIndicators.read(nodes: Array(0...7), rows: [row], window: 0,
                                parent: { parents[$0] }, metadata: { labels[$0] ?? "" })
        }
        #expect(status(2)?.locked == true)
        #expect(status(2)?.shared == false)
        #expect(status(3)?.shared == true)
        #expect(status(3)?.locked == false)
        #expect(status(8) == nil)
    }
}

extension EverydayActionTests {
    @MainActor @Test func sameSignedActionCannotWriteTwice() throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let broker = try ExecutionBroker(directory: path)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "1", body: "goal") else {
            Issue.record("Expected a local grant")
            return
        }
        func action(_ id: String) throws -> DesktopAction {
            let json = #"{"cmd_id":"\#(id)","kind":"everyday","args":{"operation":"trash","item":"Trip"}}"#
            return try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8))
        }
        try broker.consumeDesktopAction(grant, action: action("1"), sessionID: "s",
                                        sourceBundle: "com.apple.finder")
        broker.returned(grant, result: .success("Verified"))
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.consumeDesktopAction(grant, action: action("2"),
                                            sessionID: "s", sourceBundle: "com.apple.finder")
        }
    }
}

extension EverydayActionTests {
    @Test func appendUpdatesTitleAndOnlyItsOwnRow() {
        let before = NoteState(folder: "Work", titles: ["Home", "Trip"], selected: "Trip",
                               text: "Trip", range: NSRange(), items: [:])
        var after = before
        after.text += "!"
        #expect(!before.proves(.append("!"), after))
        after.selected = "Trip!"
        #expect(!before.proves(.append("!"), after))
        after.titles = ["Trip!", "Home"]
        #expect(before.proves(.append("!"), after))
        after.titles = ["Trip!", "Other"]
        #expect(!before.proves(.append("!"), after))
        var collision = before
        collision.titles.append("Trip!")
        #expect(!collision.allows(.append("!")))
    }

    @Test func checklistNeedsOneWholeUncheckedParagraph() {
        var note = NoteState(folder: "Work", titles: ["Trip"], selected: "Trip",
                             text: "Trip\nBuy Tea\nLater", range: NSRange(location: 9, length: 3),
                             items: ["Buy Tea": false])
        #expect(!note.allows(.checklist))
        note.range = NSRange(location: 5, length: 7)
        #expect(!note.allows(.checklist))
        note.items = [:]
        #expect(note.allows(.checklist))
        note.range.length = 3
        #expect(!note.allows(.checklist))
        note.range.length = 13
        #expect(!note.allows(.checklist))
    }

    @Test(arguments: ["Sync", "Dropbox"])
    func rejectsChangesToSharedFoldersAndTheirContents(name: String) throws {
        let home = try temporaryHome()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Trip")
        try Data("test".utf8).write(to: source)
        let work = root.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let fileName = name + "-shared"
        let file = root.appendingPathComponent(fileName)
        try Data("test".utf8).write(to: file)
        let view = FinderView(folder: root, rows: [source, folder, work, file])
        for intent in [EverydayIntent.move("Trip", name), .copy("Trip", name),
                       .trash(name), .rename(name, "Other"), .move(name, "Work"),
                       .trash(fileName), .rename(fileName, "Other"), .move(fileName, "Work")] {
            #expect(throws: EverydayFailure.self) { try FinderPlan(intent, view, home: home) }
        }
    }

    @Test(arguments: [EverydayIntent.rename("Trip", "Plan"), .copy("Trip", "Work"),
                      .move("Trip", "Work"), .trash("Trip"), .folder("New")])
    func rejectsReplacementDuringAuthorization(intent: EverydayIntent) throws {
        let fm = FileManager.default
        let home = try temporaryHome()
        let base = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Project", isDirectory: true)
        let work = root.appendingPathComponent("Work", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Trip")
        try Data("old".utf8).write(to: source)
        let plan = try FinderPlan(intent, FinderView(folder: root, rows: [source, work]), home: home)
        let moved = base.appendingPathComponent("Moved", isDirectory: true)
        var attemptedTrash = false
        #expect(throws: Error.self) {
            try plan.apply(select: { _ in }, trash: { attemptedTrash = true; return $0 }, authorize: {
                do {
                    if case .folder = intent {
                        try fm.moveItem(at: root, to: moved)
                        try fm.createDirectory(at: root, withIntermediateDirectories: false)
                    } else {
                        try Data("replacement".utf8).write(to: source, options: .atomic)
                    }
                    return true
                } catch { Issue.record(error); return false }
            })
        }
        #expect(!attemptedTrash)
        #expect(!fm.fileExists(atPath: moved.appendingPathComponent("New").path))
        if case .folder = intent { return }
        #expect(try Data(contentsOf: source) == Data("replacement".utf8))
        #expect(!fm.fileExists(atPath: work.appendingPathComponent("Trip").path))
    }
}

extension EverydayActionTests {
    @Test func headingRequiresWholeParagraphButBoldDoesNot() {
        var note = NoteState(folder: "Work", titles: ["Trip"], selected: "Trip",
                             text: "Trip\nBuy Tea", range: NSRange(location: 9, length: 3),
                             items: [:], fonts: [.init(name: "Regular", size: 12)])
        #expect(!note.allows(.heading))
        #expect(note.allows(.bold))
        note.range = NSRange(location: 5, length: 7)
        #expect(note.allows(.heading))
    }

    @Test func mismatchedTrashReceiptStopsAndCannotRetry() throws {
        let home = try temporaryHome()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Trip")
        let wrong = root.appendingPathComponent("Wrong")
        try Data("original".utf8).write(to: source)
        try Data("other".utf8).write(to: wrong)
        let view = FinderView(folder: root, rows: [source])
        let plan = try FinderPlan(.trash("Trip"), view, home: home)
        var attempts = 0
        for _ in 0..<2 {
            #expect(throws: EverydayFailure.self) {
                try plan.apply(select: { _ in }, trash: { _ in attempts += 1; return wrong })
            }
        }
        #expect(attempts == 1)
        #expect(!plan.proves(FinderView(folder: root, rows: [])))
    }

    @Test(arguments: [EverydayIntent.rename("Trip", "Plan"), .copy("Trip", "Work"),
                      .move("Trip", "Work"), .trash("Trip"), .folder("New")])
    func parentSwapKeepsOriginalFileButBlocksWrite(intent: EverydayIntent) throws {
        let fm = FileManager.default
        let home = try temporaryHome()
        let base = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Project", isDirectory: true)
        let work = root.appendingPathComponent("Work", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Trip")
        try Data("old".utf8).write(to: source)
        let view = FinderView(folder: root, rows: [source, work])
        let plan = try FinderPlan(intent, view, home: home)
        let parent = plan.destination?.deletingLastPathComponent() ?? root
        let old = base.appendingPathComponent("Old", isDirectory: true)
        #expect(throws: Error.self) {
            try plan.apply(select: { _ in }, trash: { Issue.record("Unexpected Trash call"); return $0 }, authorize: {
                do {
                    try fm.moveItem(at: parent, to: old)
                    try fm.createDirectory(at: parent, withIntermediateDirectories: false)
                    if parent.path == root.path {
                        try fm.moveItem(at: old.appendingPathComponent("Trip"), to: source)
                    }
                    return true
                } catch { Issue.record(error); return false }
            })
        }
        #expect(try Data(contentsOf: source) == Data("old".utf8))
        if let output = plan.destination {
            #expect(!fm.fileExists(atPath: output.path))
            #expect(!fm.fileExists(atPath: old.appendingPathComponent(output.lastPathComponent).path))
        }
    }

    @Test(arguments: [EverydayIntent.copy("Trip", "Work"), .move("Trip", "Work")])
    func destinationBecomesShared(intent: EverydayIntent) throws {
        let fm = FileManager.default
        let home = try temporaryHome()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let work = root.appendingPathComponent("Work", isDirectory: true)
        let sync = root.appendingPathComponent("Sync", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Trip")
        try Data("original".utf8).write(to: source)
        let view = FinderView(folder: root, rows: [source, work])
        let plan = try FinderPlan(intent, view, home: home)
        try fm.moveItem(at: work, to: sync)
        try fm.createSymbolicLink(at: work, withDestinationURL: sync)
        #expect(!plan.current(view))
        #expect(throws: Error.self) { try plan.apply(select: { _ in }, trash: { $0 }) }
        #expect(try fm.contentsOfDirectory(atPath: sync.path).isEmpty)
        #expect(fm.fileExists(atPath: source.path))
    }
}

extension EverydayActionTests {
    @Test(arguments: [EverydayIntent.trash("Trip"), .rename("Trip", "Plan"), .move("Trip", "Work")])
    func nestedSyncFolderBlocksPlanningAndRevalidation(intent: EverydayIntent) throws {
        let fm = FileManager.default
        let home = try temporaryHome()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Trip", isDirectory: true)
        let work = root.appendingPathComponent("Work", isDirectory: true)
        let nested = source.appendingPathComponent("Year", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        let view = FinderView(folder: root, rows: [source, work])
        let plan = try FinderPlan(intent, view, home: home)
        #expect(plan.current(view))
        let sync = nested.appendingPathComponent("Sync", isDirectory: true)
        try fm.createDirectory(at: sync, withIntermediateDirectories: false)
        #expect(throws: EverydayFailure.self) { try FinderPlan(intent, view, home: home) }
        #expect(!plan.current(view))
        var authorized = false
        #expect(throws: EverydayFailure.self) {
            try plan.apply(select: { _ in }, trash: { $0 }, authorize: { authorized = true; return false })
        }
        #expect(!authorized)
        try fm.removeItem(at: sync)
        let fakeTrash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        try plan.apply(select: { _ in }, trash: { try fm.moveItem(at: $0, to: fakeTrash); return fakeTrash })
        #expect(fm.fileExists(atPath: (plan.destination ?? fakeTrash).appendingPathComponent("Year").path))
    }

    @Test func folderScanFailsClosedAtLimitOrLink() throws {
        let fm = FileManager.default
        let home = try temporaryHome()
        let root = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Trip", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let view = FinderView(folder: root, rows: [source])
        let link = source.appendingPathComponent("Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        #expect(throws: EverydayFailure.self) { try FinderPlan(.trash("Trip"), view, home: home) }
        try fm.removeItem(at: link)
        for index in 0..<256 { try Data().write(to: source.appendingPathComponent(String(index))) }
        #expect(throws: EverydayFailure.self) { try FinderPlan(.trash("Trip"), view, home: home) }
    }
}

extension EverydayActionTests {
    @Test(arguments: [EverydayIntent.bold, .heading, .checklist, .insert("Tea"), .append("Tea")])
    func noteSelectionMustSurviveFinalHold(intent: EverydayIntent) {
        typealias Gate = NoteSelectionGuard<Int>
        let end = NSRange(location: 12, length: 0)
        let approved: NSRange
        switch intent {
        case .insert: approved = NSRange(location: 5, length: 0)
        case .append: approved = end
        default: approved = NSRange(location: 5, length: 7)
        }
        for secondHold in intent == .append("Tea") ? [false, true] : [false] {
            let initial = secondHold ? NSRange(location: 5, length: 0) : approved
            let expected = Gate.Snapshot(editor: 1, row: 2, range: approved)
            let changes: [Gate.Snapshot?] = [
                .init(editor: 9, row: 2, range: approved),
                .init(editor: 1, row: 9, range: approved),
                .init(editor: 1, row: 2, range: NSRange(location: 3, length: 0)),
                nil, expected
            ]
            for change in changes {
                var live: Gate.Snapshot? = expected
                var writes = 0
                let gate = Gate(approved: .init(editor: 1, row: 2, range: initial), end: end, read: { live })
                let refusal = Gate.precommit(intent, gate: gate, atEnd: secondHold, hold: {
                    live = change
                    return nil
                })
                if refusal == nil { writes += 1 }
                #expect(writes == (change == expected ? 1 : 0))
            }
        }
    }
}
