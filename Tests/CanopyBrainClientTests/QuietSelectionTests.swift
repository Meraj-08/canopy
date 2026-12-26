import Foundation
import Testing
@testable import CanopyBrainClient

/// Section 3: selecting one row in supported Apple apps, binding selection to
/// subsequent steps, and focusing unlabeled editable native fields.
@MainActor
struct QuietSelectionTests {
    private var finderRow: QuietRowSelection.Facts {
        QuietRowSelection.Facts(
            bundle: "com.apple.finder", appleSigned: true, windowClear: true,
            container: .listView, rowRole: "AXRow", rowName: "reset.txt",
            rowEnabled: true, rowSecure: false, inWebArea: false,
            canSetSelection: true, sameNameCount: 1, previouslySelectedCount: 1,
            isLockedNote: false, hasOpenNameEditor: false
        )
    }

    @Test func onlyAKnownListCountsAsSupported() {
        #expect(QuietRowSelection.container(bundle: "com.apple.finder", label: "", identifier: "ListView") == .listView)
        #expect(QuietRowSelection.container(bundle: "com.apple.finder", label: "sidebar", identifier: "") == .sidebar)
        #expect(QuietRowSelection.container(bundle: "com.apple.Preview", label: "", identifier: "") == .other)
        var row = finderRow
        row.container = .sidebar
        #expect(QuietRowSelection.risk(row).asks)
    }

    @Test func supportedAppRowsRunWithoutDangerWordBlocking() {
        // "reset.txt" and "delete.txt" are only being selected, never deleted.
        for name in ["reset.txt", "delete.txt", "Trip", "Pay.pdf"] {
            var f = finderRow
            f.rowName = name
            #expect(QuietRowSelection.risk(f) == .run, "\(name)")
        }
        var notes = finderRow
        notes.bundle = "com.apple.Notes"
        notes.rowRole = "AXCell"
        notes.rowName = "Trip"
        #expect(QuietRowSelection.risk(notes) == .run)

        var reminders = finderRow
        reminders.bundle = "com.apple.reminders"
        reminders.rowName = "Errands"
        #expect(QuietRowSelection.risk(reminders) == .run)

        var preview = finderRow
        preview.bundle = "com.apple.Preview"
        preview.container = .thumbnails
        preview.rowName = "Page 2"
        #expect(QuietRowSelection.risk(preview) == .run)

        var settings = finderRow
        settings.bundle = "com.apple.systempreferences"
        settings.container = .sidebar
        settings.rowName = "General"
        #expect(QuietRowSelection.risk(settings) == .run)
    }

    @Test func everyMissingRowConditionAsksOrRefuses() {
        func check(_ adjust: (inout QuietRowSelection.Facts) -> Void) -> ActionRisk {
            var f = finderRow
            adjust(&f)
            return QuietRowSelection.risk(f)
        }
        // Mail and Messages may mark as read.
        #expect(check { $0.bundle = "com.apple.mail" }.asks)
        #expect(check { $0.bundle = "com.apple.MobileSMS" }.asks)
        #expect(check { $0.bundle = "com.example.finder" }.asks)
        #expect(check { $0.appleSigned = false }.asks)
        #expect(check { $0.windowClear = false }.asks)
        #expect(check { $0.container = .other }.asks)
        #expect(check { $0.container = .thumbnails }.asks) // Finder requires listView
        #expect(check { $0.canSetSelection = false }.asks)
        #expect(check { $0.sameNameCount = 2 }.asks)
        #expect(check { $0.previouslySelectedCount = 2 }.asks)
        #expect(check { $0.isLockedNote = true }.asks)
        #expect(check { $0.inWebArea = true }.asks)
        #expect(check { $0.rowName = "" }.asks)
        #expect(check { $0.rowRole = "AXButton" }.asks)
        // Open name editor, disabled, or secure rows refuse.
        if case .refuse = check({ $0.hasOpenNameEditor = true }) {} else { Issue.record("Expected refuse for open name editor") }
        if case .refuse = check({ $0.rowSecure = true }) {} else { Issue.record("Expected refuse for secure row") }
        if case .refuse = check({ $0.rowEnabled = false }) {} else { Issue.record("Expected refuse for disabled row") }
    }

    @Test func doubleReadbackRequiresExactSameSingleRow() {
        #expect(QuietRowSelection.matchesTwoReads(expectedHandle: 10, expectedName: "Trip",
                                                  first: [(10, "Trip")], second: [(10, "Trip")]))
        // Selection changed between first and second read.
        #expect(!QuietRowSelection.matchesTwoReads(expectedHandle: 10, expectedName: "Trip",
                                                   first: [(10, "Trip")], second: [(11, "Lab")]))
        // Multiple selected rows.
        #expect(!QuietRowSelection.matchesTwoReads(expectedHandle: 10, expectedName: "Trip",
                                                   first: [(10, "Trip"), (11, "Lab")], second: [(10, "Trip")]))
        // Unreadable second pass.
        #expect(!QuietRowSelection.matchesTwoReads(expectedHandle: 10, expectedName: "Trip",
                                                   first: [(10, "Trip")], second: nil))
    }

    @Test func selectionBindingVoidsOnAnyChangeAndNamesTheRow() {
        let trip = SelectionBinding(container: 1, items: [.init(handle: 10, name: "Trip")])
        let lab = SelectionBinding(container: 1, items: [.init(handle: 11, name: "Lab")])
        let renamed = SelectionBinding(container: 1, items: [.init(handle: 10, name: "Lab")])
        let multi = SelectionBinding(container: 1, items: [.init(handle: 10, name: "Trip"), .init(handle: 11, name: "Lab")])

        #expect(trip.matches(trip))
        #expect(!trip.matches(lab))
        #expect(!trip.matches(renamed))
        #expect(!trip.matches(multi))
        #expect(!trip.matches(nil))
        #expect(trip.summary == "Selected: “Trip”")
        #expect(multi.summary == "Selected: “Trip” and 1 more")
        #expect(trip.repeatKey == ["Trip"])
        #expect(lab.repeatKey == ["Lab"])
    }

    private func reading(_ lists: [(Int, [Int]?)], names: [Int: String] = [:]) -> SelectionReading<Int> {
        var found = SelectionReading<Int>()
        for (list, items) in lists { found.add(list, selected: items) { names[$0] } }
        return found
    }

    @Test func anItemThatCannotBeNamedAsksAndStaysBound() {
        // Item 10 is blank or private, so only its handle is known.
        for names in [[:], [10: ""], [10: " \n"]] {
            let blank = reading([(1, [10])], names: names)
            #expect(!blank.judged && blank.review(.run).asks)
            #expect(blank.repeatKey == nil)
            #expect(blank.review(.refuse("No")) == .refuse("No"))
            #expect(blank == reading([(1, [10])], names: names))
            #expect(blank != reading([(1, [11])], names: names))
            #expect(blank != reading([(1, [])]))
            #expect(blank.summary == "Selected: an item Pip can’t name")
        }
    }

    @Test func everySelectedItemIsComparedPastTheLimit() {
        let names = Dictionary(uniqueKeysWithValues: (0..<40).map { ($0, "Row \($0)") })
        #expect(reading([(1, Array(0..<16))], names: names).review(.run) == .run)
        let many = reading([(1, Array(0..<17))], names: names)
        #expect(many.review(.run).asks)
        #expect(many != reading([(1, Array(0..<16) + [30])], names: names))
        #expect(many.summary == "Selected: “Row 0” and 16 more")
    }

    @Test func everyListInTheWindowCounts() {
        let names = [1: "Documents", 2: "a.txt", 3: "b.txt"]
        let first = reading([(100, [1]), (200, [2])], names: names)
        #expect(first.review(.run) == .run && first.repeatKey == ["Documents", "a.txt"])
        // The sidebar is unchanged, but another file is selected.
        #expect(first != reading([(100, [1]), (200, [3])], names: names))
        // Nothing was selected, then something was.
        #expect(reading([(200, [])]) == reading([]) && reading([]).review(.run) == .run)
        #expect(reading([(200, [])]) != reading([(200, [2])], names: names))
        // A list that does not answer is not an empty one.
        #expect(reading([(200, nil)]).review(.run).asks && reading([(200, nil)]) != reading([(200, [])]))
    }

    @Test func unlabeledEditableFieldFocusRunsOnlyInNamedAppleApps() {
        var unnamed = RiskControl(role: "AXTextArea", label: "", bundle: "com.apple.Notes")
        unnamed.focusOnly = true
        #expect(QuietFocus.risk(unnamed, appleSigned: true, windowClear: true) == .run)
        #expect(QuietFocus.risk(unnamed, appleSigned: false, windowClear: true) != .run)
        #expect(QuietFocus.risk(unnamed, appleSigned: true, windowClear: false) != .run)

        var web = unnamed
        web.web = true
        #expect(QuietFocus.risk(web, appleSigned: true, windowClear: true) != .run)

        var dialog = unnamed
        dialog.surface = .dialog
        #expect(QuietFocus.risk(dialog, appleSigned: true, windowClear: true) != .run)

        var thirdParty = unnamed
        thirdParty.bundle = "com.example.editor"
        #expect(QuietFocus.risk(thirdParty, appleSigned: true, windowClear: true) != .run)

        var secure = unnamed
        secure.secure = true
        #expect(QuietFocus.risk(secure, appleSigned: true, windowClear: true) != .run)
    }

    private func decodeAction(id: String, kind: String, keys: String) throws -> DesktopAction {
        let json = """
        {"cmd_id":"\(id)","kind":"\(kind)","args":{"keys":"\(keys)"}}
        """
        return try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8))
    }

    @Test func selectionIsIncludedInBrokerRepeatIdentity() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sel-broker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let broker = try ExecutionBroker(directory: dir)
        guard case .accepted(let grant) = try broker.admit(caller: "test", request: "r1", body: "delete") else {
            Issue.record("Expected grant")
            return
        }
        let action1 = try decodeAction(id: "c1", kind: "press", keys: "return")
        let action2 = try decodeAction(id: "c2", kind: "press", keys: "return")
        try broker.consumeDesktopAction(grant, action: action1, sessionID: "s1", sourceBundle: "com.apple.finder",
                                        selection: ["Trip"])
        broker.returned(grant, result: .dispatched("Sent", changed: true))
        // Repeating on the same selected row is detected as a repeat.
        #expect(broker.mayHaveRun(action2, sourceBundle: "com.apple.finder", target: nil, selection: ["Trip"]))
        // Acting on a different selected row is distinct.
        #expect(!broker.mayHaveRun(action2, sourceBundle: "com.apple.finder", target: nil, selection: ["Lab"]))
    }
}
