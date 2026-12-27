import ApplicationServices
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
        if case .refuse = check({ $0.isLockedNote = true }) {} else { Issue.record("Locked note") }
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

    @Test func stopSelectionReadsAtCancellationOrMissingList() async {
        await Task { @MainActor in
            var calls = 0
            var reading = SelectionReading<Int>()
            reading.add(1, selected: Array(0..<16)) { _ in
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return "Partial"
            }
            #expect(calls == 1)
            #expect(!reading.complete && reading.repeatKey == nil && reading.summary == nil)
        }.value
        var missing = SelectionReading<Int>()
        missing.add(1, selected: nil) { _ in nil }
        missing.add(2, selected: [10]) { _ in Issue.record("Read after missing list"); return nil }
    }

    @Test func selectionDeadlineDiscardsPartialNamesAcrossLists() {
        var reading = SelectionReading<Int>()
        var available = true
        var calls = 0
        for list in 1...3 {
            reading.add(list, selected: [1, 2], withinBudget: { available }) { _ in
                calls += 1
                if calls == 3 { available = false }
                return "Partial"
            }
        }
        #expect(calls == 3)
        #expect(!reading.complete && !reading.matches(reading))
        #expect(reading.summary == nil && reading.repeatKey == nil)
    }

    @Test func onlyExplicitEmptySelectionCountsAsEmpty() {
        typealias Reading = SelectionReading<Int>
        #expect(Reading.selectedItems(role: "AXList") { _ in (.success, []) } == [])
        #expect(Reading.selectedItems(role: "AXList") { _ in (.success, nil) } == nil)
        #expect(Reading.selectedItems(role: "AXList") { _ in (.attributeUnsupported, nil) } == nil)
        #expect(Reading.selectedItems(role: "AXGrid") { key in
            key == kAXSelectedCellsAttribute ? (.success, [10]) : (.success, [])
        } == [10])
        for error in [AXError.noValue, .cannotComplete, .invalidUIElement] {
            let items = Reading.selectedItems(role: "AXTable") { key in
                key == kAXSelectedRowsAttribute ? (error, nil) : (.success, [])
            }
            #expect(items == nil)
        }
        let empty = Reading.selectedItems(role: "AXTable") { key in
            key == kAXSelectedRowsAttribute ? (.success, []) : (.attributeUnsupported, nil)
        }
        #expect(empty == [])
        let failedCells = Reading.selectedItems(role: "AXTable") { key in
            key == kAXSelectedRowsAttribute ? (.success, []) : (.cannotComplete, nil)
        }
        #expect(failedCells == nil)
        let fallback = Reading.selectedItems(role: "AXOutline") { key in
            key == kAXSelectedChildrenAttribute ? (.success, [11]) : (.attributeUnsupported, nil)
        }
        #expect(fallback == [11])
    }

    @Test func selectionProofBeforeDispatch() async throws {
        func dispatch(_ before: SelectionReading<Int>, _ after: SelectionReading<Int>,
                      late: Bool = false, inventory: () -> Bool = { true }, sends: Bool = false) async throws {
            var live = before
            var asked = false
            var sent = false
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision), expires = Date().timeIntervalSince1970 + 60
            try #require(gate.beginCommand(revision: revision, expiresAt: expires))
            let wire: [String: Any] = ["cmd_id": "c1", "kind": "press", "element": 1, "args": [String: String](), "permit": [
                "permit_id": "p", "session_id": "s", "cmd_id": "c1", "target_app": "a.b", "frame_seq": 0,
                "issued_at": 0.0, "expires_at": expires, "signature": "x"]]
            let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
            let result = await GeneralAction.perform(
                action, authority: gate, risk: .ask("Confirm"), confirm: { _ in
                    asked = true
                    if !late { live = after }
                    return true
                },
                selectionMatches: { before.matches(live) }, selectionReady: inventory,
                current: { true }, recheck: { .ask("Confirm") },
                grounded: {
                    if late { live = after }
                    return true
                },
                write: { sent = true; return .delivered }, effect: { .verified("done") }, evidence: "")
            #expect(asked == before.complete)
            #expect(sent == sends)
            if sends {
                #expect(result.verified)
            } else {
                #expect(result.canLookAgain && result.dispatchCertainty == .notSent)
                #expect(!gate.hasUnresolvedWrite)
            }
        }
        let unknown = reading([(1, nil)])
        let empty = reading([(1, [])])
        let unnamed = reading([(1, [10])])
        let known = reading([(1, [10])], names: [10: "Trip"])
        let many = reading([(1, Array(0...16))])
        func sidebarAndCell(_ cell: Int) -> SelectionReading<Int> {
            let selected = SelectionReading<Int>.selectedItems(role: "AXTable") { key in
                (.success, key == kAXSelectedCellsAttribute ? [cell] : [])
            }
            return reading([(1, [10]), (2, selected)], names: [10: "Sidebar", 20: "A", 21: "B"])
        }
        try await dispatch(sidebarAndCell(20), sidebarAndCell(21))
        try await dispatch(sidebarAndCell(20), sidebarAndCell(20), sends: true)
        try await dispatch(unknown, unknown)
        try await dispatch(unknown, empty)
        try await dispatch(empty, unknown)
        try await dispatch(known, unknown, late: true)
        try await dispatch(unnamed, reading([(1, [11])]))
        try await dispatch(many, reading([(1, Array(0..<16) + [30])]))
        try await dispatch(empty, reading([]))
        try await dispatch(.init(complete: false), .init(complete: false))
        for valid in [reading([]), empty, known, unnamed, many] {
            try await dispatch(valid, valid, sends: true)
        }

        // The original list still answers, but the final layer scan cannot prove the inventory.
        for (nodes, status) in [([0], AXScanStatus.complete), ([0, 1, 2], .complete),
                                ([0, 1], .truncated), ([0, 1], .unavailable), ([0, 1, 3], .complete),
                                ([0, 1], .complete)] {
            try await dispatch(known, known, inventory: {
                SelectionReading.covers(.init(nodes: nodes, status: status), expected: [1]) {
                    [0: "AXWindow", 1: "AXList", 2: "AXOutline"][$0] ?? ""
                }
            }, sends: nodes == [0, 1] && status == .complete)
        }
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
        #expect(reading([(200, [])]) != reading([]) && reading([]).review(.run) == .run)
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

    @Test func retryAfterUnreadableSelectionNeedsFreshCommandAndGrant() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "retry-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let broker = try ExecutionBroker(directory: dir)
        guard case .accepted(let grant) = try broker.admit(caller: "test", request: "r", body: "select") else {
            Issue.record("Expected grant")
            return
        }
        func send(_ id: String, _ selection: [String]?, keys: String = "return", general: Bool = true) throws {
            let action = try decodeAction(id: id, kind: "press", keys: keys)
            _ = try broker.consumeDesktopAction(grant, action: action, sessionID: "s",
                                                 sourceBundle: "finder", selection: selection, general: general)
        }
        try send("first", nil)
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("busy", ["Trip"]) }
        broker.returned(grant, result: .refused("Read again", refresh: true))
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("first", ["Trip"]) }
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("legacy", ["Trip"], general: false) }
        try send("second", ["Trip"])
        broker.returned(grant, result: .refused("Read again", refresh: true))
        try send("recovered", ["Lab"])
        broker.returned(grant, result: .refused("Read again", refresh: true))
        try send("final", ["Trip"])
        broker.returned(grant, result: .dispatched("Sent", changed: false))
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("third", ["Trip"]) }
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("fourth", ["Lab"]) }
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("fifth", ["Other"]) }
        try send("decline", nil, keys: "tab")
        broker.returned(grant, result: .refused("Declined"))
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("declined", ["Trip"], keys: "tab") }

        // A fresh ID and an eligible retry still need a live grant.
        try send("pending", nil, keys: "down")
        broker.returned(grant, result: .refused("Read again", refresh: true))
        broker.finish(grant)
        #expect(throws: ExecutionBroker.Failure.revoked) { try send("expired", ["Trip"], keys: "down") }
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
