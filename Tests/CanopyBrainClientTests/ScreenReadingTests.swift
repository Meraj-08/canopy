import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

/// A described window. Parents come before their children.
private final class FakeWindow {
    struct Item {
        var role: String, title = "", value = "", frame = CGRect(x: 0, y: 0, width: 80, height: 10), parent: Int?
    }
    var items: [Item] = []
    var kids: [[Int]] = []
    var selected: [Int] = []

    init(role: String = "AXWindow", size: CGFloat = 1_000_000) {
        add(role, frame: CGRect(x: 0, y: 0, width: 2000, height: size), in: nil)
    }

    @discardableResult
    func add(_ role: String, _ title: String = "", value: String = "", frame: CGRect? = nil, in parent: Int?) -> Int {
        let id = items.count
        items.append(.init(role: role, title: title, value: value,
                           frame: frame ?? CGRect(x: 10, y: Double(id) * 12, width: 80, height: 10), parent: parent))
        kids.append([])
        if let parent { kids[parent].append(id) }
        return id
    }

    /// A list the way Finder and Mail publish it: row, cells, texts, a button.
    @discardableResult
    func list(_ rows: Int, name: (Int) -> String = { "Report \($0).pdf" }) -> Int {
        let table = add("AXTable", in: 0)
        for index in 0..<rows {
            let row = add("AXRow", in: table)
            let first = add("AXCell", in: row)
            add("AXStaticText", value: name(index), in: first)
            let second = add("AXCell", in: row)
            add("AXStaticText", value: "\(index % 28 + 1) January", in: second)
        }
        return table
    }

    var reader: AXNodeReader<Int> {
        .init(text: { [self] node, key in
            switch key {
            case kAXRoleAttribute: items[node].role
            case kAXTitleAttribute: items[node].title
            case kAXValueAttribute: items[node].value
            default: ""
            }
        }, frame: { [self] in items[$0].frame }, parent: { [self] in items[$0].parent },
              children: { [self] node, limit in
                  (Array(kids[node].prefix(max(0, limit))), kids[node].count > limit ? .truncated : .complete)
              }, acceptsText: { _ in false })
    }

    func scan(limit: Int = 400, reader: AXNodeReader<Int>? = nil) -> AXTraversal<Int> {
        AXTraversal.scan([0], limit: limit, withinBudget: { true }, children: (reader ?? self.reader).children)
    }

    func read(focused: Int? = nil, unread: Int = 0) -> AXScreenReading<Int> {
        let scan = scan()
        return AXScreenReading(scan.nodes, complete: scan.status == .complete, root: 0, reader: reader, focused: focused,
                               unreadRows: unread, selectedRows: { [self] _ in selected })
    }

    func controls(reader: AXNodeReader<Int>? = nil) -> AXWindowScan<Int> {
        let reader = reader ?? self.reader
        return AXWindowScan(scan(reader: reader), root: 0, bundle: "com.example.app", general: true, reader: reader,
                            label: { reader.rawLabel($0) })
    }
}

struct ScreenReadingTests {
    // MARK: Large windows

    /// The live scan keeps its limits. These are the numbers it uses today.
    private static let nodes = 400

    @Test func aWindowWithinTheLimitIsReadWhole() {
        let window = FakeWindow()
        window.list(75)
        let clock = ContinuousClock()
        var reading: AXScreenReading<Int>!
        let time = clock.measure { reading = window.read() }
        print("SCAN elements=\(window.items.count) rows+text=\(time)")
        #expect(window.scan().status == .complete && window.items.count <= Self.nodes)
        #expect(reading.rows.count == 75 && reading.reading.status == .complete && reading.reading.moreRows == 0)
        #expect(reading.rows[74].name == "Report 74.pdf")
        #expect(time < .milliseconds(700))
    }

    @Test func aLongListOffersTheRowsInViewButNoInput() {
        let window = FakeWindow()
        let table = window.list(5000)
        let scan = window.scan()
        #expect(scan.nodes.count <= Self.nodes && scan.status == .truncated)
        #expect(!DesktopActionExecutor.scanAllows("select", scan: scan.status, layer: .complete, general: true))
        let shown = Array(window.kids[table][3000..<3030])
        let beyond = AXScreenReading.beyond(scan.nodes, reader: window.reader, visibleRows: { $0 == table ? shown : nil },
                                            rowCount: { _ in 5000 }, withinBudget: { true })
        #expect(beyond.nodes.count == 150 && !beyond.protected)
        let found = AXScreenReading(scan.nodes + beyond.nodes, complete: false, root: 0, reader: window.reader,
                                    unreadRows: beyond.unread, selectedRows: { _ in [] })
        #expect(found.rows.map(\.name) == (3000..<3030).map { "Report \($0).pdf" })
        #expect(found.reading.status == .partial && found.reading.moreRows == 4970)
    }

    @Test func rowsBeyondTheScanStayBoundedNativeAndUnprotected() {
        func beyond(_ window: FakeWindow, _ table: Int, reader: AXNodeReader<Int>? = nil) -> AXScreenReading<Int>.Beyond {
            let scan = window.scan()
            return AXScreenReading.beyond(scan.nodes, reader: reader ?? window.reader, visibleRows: { $0 == table ? window.kids[table] : nil },
                                          rowCount: { window.kids[$0].count }, withinBudget: { true })
        }
        let long = FakeWindow()
        let all = beyond(long, long.list(900))
        #expect(all.nodes.count <= AXScreenReadingLimits.beyondScan && all.unread > 0)
        // A password field in one of those rows is found, not skipped.
        let secret = FakeWindow()
        let table = secret.list(500)
        secret.add("AXSecureTextField", in: secret.kids[table][0])
        #expect(beyond(secret, table).protected)
        // A page can shape its own rows, so only native lists are followed.
        let page = FakeWindow()
        let web = page.add("AXWebArea", in: 0)
        let inside = page.add("AXTable", in: web)
        for index in 0..<500 { page.add("AXStaticText", value: "Row \(index)", in: page.add("AXRow", in: inside)) }
        #expect(beyond(page, inside).nodes.isEmpty)
        var looks = 0
        let stopped = AXScreenReading.beyond(long.scan().nodes, reader: long.reader, visibleRows: { long.kids[$0] },
                                             rowCount: { long.kids[$0].count }, withinBudget: { looks += 1; return looks < 2 })
        #expect(stopped.nodes.count <= 1)
    }

    @Test func anUnfinishedReadIsNeverComplete() {
        let window = FakeWindow()
        window.list(50)
        let scan = window.scan()
        #expect(AXScreenReading(scan.nodes, complete: false, root: 0, reader: window.reader,
                                selectedRows: { _ in [] }).reading.status == .partial)
        var looks = 0
        let stopped = AXScreenReading(scan.nodes, complete: true, root: 0, reader: window.reader,
                                      selectedRows: { _ in [] }, withinBudget: { looks += 1; return looks < 50 })
        #expect(stopped.reading.status == .partial)
    }

    // MARK: Rows

    @Test func rowsAreNamedByTheirOwnText() {
        let window = FakeWindow()
        let table = window.list(2)
        let titled = window.add("AXRow", "Inbox", in: table)
        window.add("AXStaticText", value: "12", in: titled)
        window.selected = [titled]
        let empty = window.add("AXRow", in: table)
        window.add("AXImage", in: empty)
        let found = window.read()
        #expect(found.rows.map(\.name) == ["Report 0.pdf", "Report 1.pdf", "Inbox"])
        #expect(found.rows.map(\.detail) == ["1 January", "2 January", "12"])
        #expect(found.rows.map(\.selected) == [false, false, true])
        // A row without any name cannot be offered, but it is not hidden either.
        #expect(found.reading.moreRows == 1 && found.reading.status == .partial)
        #expect(AXScreenReading.name(of: titled, reader: window.reader) == "Inbox")
        #expect(AXScreenReading.name(of: empty, reader: window.reader) == nil)
    }

    @Test func aNameBeingEditedIsNotRead() {
        let window = FakeWindow()
        let row = window.add("AXRow", in: window.add("AXOutline", in: 0))
        let field = window.add("AXTextField", value: "Draft", in: row)
        #expect(window.read().rows.map(\.name) == ["Draft"])
        #expect(window.read(focused: field).rows.isEmpty)
        #expect(AXScreenReading.name(of: row, focused: field, reader: window.reader) == nil)
    }

    @Test func rowsInAPageAreTextNotTargets() {
        let window = FakeWindow()
        let page = window.add("AXWebArea", frame: CGRect(x: 0, y: 0, width: 900, height: 900), in: 0)
        let row = window.add("AXRow", in: window.add("AXTable", in: page))
        window.add("AXStaticText", value: "Delete everything", in: row)
        let found = window.read()
        #expect(found.rows.isEmpty)
        #expect(found.reading.lines == ["Delete everything"])
    }

    // MARK: Text

    @Test func onlyVisibleTextIsRead() {
        let window = FakeWindow()
        let scroll = window.add("AXScrollArea", frame: CGRect(x: 0, y: 0, width: 200, height: 100), in: 0)
        window.add("AXStaticText", value: "Seen\nSecond line", frame: CGRect(x: 0, y: 10, width: 50, height: 10), in: scroll)
        window.add("AXStaticText", value: "Scrolled away", frame: CGRect(x: 0, y: 400, width: 50, height: 10), in: scroll)
        #expect(window.read().reading == ScreenReading(status: .complete, lines: ["Seen", "Second line"], moreRows: 0))
        // A document or a field is never read, and that is said.
        window.add("AXTextArea", value: "Private draft", in: 0)
        window.add("AXTextField", value: "typed words", in: 0)
        let found = window.read().reading
        #expect(found.lines == ["Seen", "Second line"] && found.status == .partial)
    }

    @Test func longTextIsBoundedAndSaysSo() {
        let window = FakeWindow()
        for index in 0..<600 { window.add("AXStaticText", value: "Line \(index)", in: 0) }
        // The reader's own bound, whatever the scan allows.
        let nodes = window.scan(limit: 1000).nodes
        let found = AXScreenReading(nodes, complete: true, root: 0, reader: window.reader, selectedRows: { _ in [] }).reading
        #expect(found.lines.count == AXScreenReading<Int>.lineLimit && found.status == .partial)
    }

    /// One line over the helper's limit would cost every other line, including one the approval gate needs.
    @Test func stackedMarksCannotPushTextPastWhatTheHelperAccepts() throws {
        let marks = "a" + String(repeating: "\u{301}", count: 30)
        let long = String(repeating: marks + " ", count: 200)
        let window = FakeWindow()
        let table = window.add("AXTable", in: 0)
        for _ in 0..<2 {
            let row = window.add("AXRow", "Lunch", in: table)
            window.add("AXStaticText", value: long, in: row)
        }
        window.add("AXStaticText", value: long, in: 0)
        window.add("AXStaticText", value: "Weather", in: 0)
        let found = window.read()
        #expect(found.reading.lines.count == 2 && found.reading.lines.last == "Weather")
        #expect(found.reading.lines.allSatisfy { $0.unicodeScalars.count <= AXScreenReadingLimits.lineScalars })
        #expect(found.rows.allSatisfy { !$0.detail.isEmpty && $0.detail.unicodeScalars.count <= AXScreenReadingLimits.detailScalars })
        let twins = try #require(AXScreenReading.twins(found.rows, complete: true)["Lunch"])
        #expect(twins.members.allSatisfy { ($0.context ?? "").unicodeScalars.count <= AXScreenReadingLimits.contextScalars && $0.context?.isEmpty == false })
        #expect("héllo".prefix(3, scalars: 10) == "hél" && "abc".prefix(9, scalars: 2) == "ab")
        #expect((marks + "b").prefix(9, scalars: 5).isEmpty) // Never half a character.

        let python = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../brain/src/canopy_brain/screen_reading.py"), encoding: .utf8)
        #expect(python.contains("len(line) > \(AXScreenReadingLimits.lineScalars) "))
    }

    @Test func codesAndSecretsHideRowsAndText() {
        for texts in [["Your code is 482913"], ["Your code is", "482913"], ["password: example"], ["PIN 4821"]] {
            let window = FakeWindow()
            window.list(2)
            for text in texts { window.add("AXStaticText", value: text, in: 0) }
            let found = window.read()
            #expect(found.reading.lines.isEmpty && found.reading.status == .withheld)
            #expect(found.rows.count == 2)
        }
        let window = FakeWindow()
        window.list(2, name: { $0 == 0 ? "Your code is 482913" : "Lunch" })
        window.add("AXStaticText", value: "2 messages", in: 0)
        let found = window.read()
        #expect(found.rows.isEmpty && found.reading.status == .withheld && found.reading.moreRows == 2)
    }

    @Test func secureFieldsStayBlockedNextToRows() {
        let window = FakeWindow()
        window.list(1)
        window.add("AXSecureTextField", in: 0)
        #expect(window.controls().blocked)
        let row = window.add("AXRow", in: 1)
        window.add("AXTextField", "Password", value: "hunter2", in: row)
        #expect(!window.read().rows.contains { $0.name == "hunter2" })
    }

    @Test func theWireSaysHowMuchWasRead() throws {
        var row = AXElementSnapshot(ref: 4, role: "AXRow", label: "Lunch", frame: [0, 0, 1, 1])
        row.detail = "Tuesday"
        row.selected = true
        let sent = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
        #expect(sent["detail"] as? String == "Tuesday" && sent["selected"] as? Bool == true)
        #expect(WindowCaptureScope.containsSecureControl(in: [row]) == false)
        row.detail = "Your code is 482913"
        #expect(WindowCaptureScope.containsSecureControl(in: [row]))
        #expect(DesktopObservation(bundleID: "a.b", elements: []).reading.wire["status"] as? String == "off")
        let python = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../brain/src/canopy_brain/screen_reading.py"), encoding: .utf8)
        #expect(python.contains("MAX_ELEMENTS = \(AXScreenReadingLimits.listed)\n"))
    }

    // MARK: Selecting

    @Test func selectingARowAsksWhereItCanDoMore() {
        func risk(_ bundle: String = "com.apple.finder", twin: AXSameLabel? = nil, ambiguous: Bool? = nil,
                  selected: Int = 1, dialog: Bool = false) -> ActionRisk {
            var row = AXElementSnapshot(ref: 1, role: "AXRow", label: "Notes", frame: [0, 0, 1, 1], ambiguous: ambiguous)
            row.sameLabel = twin
            return AXRowSelection.risk(bundle: bundle, row: row, name: "Notes", selected: selected, dialog: dialog)
        }
        #expect(risk() == .run)
        #expect(risk(selected: 0) == .run)
        #expect(risk(twin: AXSameLabel(position: 1, count: 2, context: "March", distinct: true), ambiguous: true) == .run)
        #expect(risk("com.apple.mail").asks)
        #expect(risk("com.apple.MobileSMS").asks)
        #expect(risk(dialog: true).asks)
        #expect(risk(selected: 3).asks)
        #expect(risk(twin: AXSameLabel(position: nil, count: 2, context: nil, distinct: false), ambiguous: true).asks)
        guard case .refuse = risk(ambiguous: true) else { Issue.record("An unexplained duplicate must be refused"); return }
        guard case .refuse = risk("com.1password.1password") else { Issue.record("Password managers are off limits"); return }
    }

    @Test func aRowWithoutAReadableNameIsNeverSelected() {
        for name in ["", "   ", "\u{200B}\u{200B}", "\u{2060}"] {
            let row = AXElementSnapshot(ref: 1, role: "AXRow", label: name, frame: [0, 0, 1, 1])
            guard case .refuse = AXRowSelection.risk(bundle: "com.apple.finder", row: row, name: name, selected: 0, dialog: false)
            else { Issue.record("A blank name must be refused"); continue }
        }
        for name in ["बिजली का बिल", "7", "📷"] {
            let row = AXElementSnapshot(ref: 1, role: "AXRow", label: name, frame: [0, 0, 1, 1])
            #expect(AXRowSelection.risk(bundle: "com.apple.finder", row: row, name: name, selected: 0, dialog: false) == .run, "\(name)")
        }
        // A blank row in the window is counted, not offered, and its name never reads as another row's.
        let window = FakeWindow()
        let table = window.list(1)
        let blank = window.add("AXRow", in: table)
        window.add("AXStaticText", value: "  \n ", in: blank)
        let found = window.read()
        #expect(found.rows.map(\.name) == ["Report 0.pdf"] && found.reading.moreRows == 1)
        #expect(AXScreenReading.name(of: blank, reader: window.reader) == nil)
    }

    @Test func rowsWithOneNameAreToldApartOrAsked() {
        func twins(_ details: [String], frames: Bool = true, complete: Bool = true, name: (Int) -> String = { _ in "Notes" })
            -> [AXSameLabel?] {
            let rows = details.enumerated().map { index, detail in
                AXScreenReading<Int>.Row(node: index, name: name(index), detail: detail,
                                         frame: frames ? CGRect(x: 0, y: index * 20, width: 90, height: 20) : nil, selected: false)
            }
            let groups = AXScreenReading.twins(rows, complete: complete)
            return rows.map { groups[$0.label]?.place(of: $0.node) }
        }
        #expect(twins(["March", "April"]).map { $0?.distinct } == [true, true])
        #expect(twins(["March", "April"]).map { $0?.position } == [1, 2])
        // Same detail, no detail, no frame, or a row nobody read: Pip has to ask.
        #expect(twins(["March", "March"]).allSatisfy { $0?.distinct == false })
        #expect(twins(["", "April"]).first??.distinct == false)
        #expect(twins(["March", "April"], frames: false).allSatisfy { $0?.distinct == false })
        #expect(twins(["March", "April"], complete: false).allSatisfy { $0?.distinct == false })
        // Names that differ only past the listed part count as the same name.
        let long = String(repeating: "a", count: 96)
        #expect(twins(["", ""], name: { long + "\($0)" }).allSatisfy { $0?.count == 2 && $0?.distinct == false })
        #expect(twins(["", ""], name: { "Notes \($0)" }).allSatisfy { $0 == nil })
        // A duplicate past the listing limit still counts.
        let many = twins(Array(repeating: "", count: AXScreenReadingLimits.listed + 1),
                         name: { $0 == 0 || $0 == AXScreenReadingLimits.listed ? "Notes" : "Item \($0)" })
        #expect(many[0]?.count == 2)
    }

    // MARK: After approval

    @MainActor @Test func anAnswerCountsOnlyForTheControlThatWasShown() async throws {
        func run(before: TargetRefusal?, after: TargetRefusal?) async throws -> (DesktopResult, [String]) {
            var log: [String] = []
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision), expires = Date().timeIntervalSince1970 + 60
            try #require(gate.beginCommand(revision: revision, expiresAt: expires))
            let wire: [String: Any] = ["cmd_id": "c1", "kind": "ax_press", "element": 1, "args": [String: String](), "permit": [
                "permit_id": "p", "session_id": "s", "cmd_id": "c1", "target_app": "a.b", "frame_seq": 0,
                "issued_at": 0.0, "expires_at": expires, "signature": "x"]]
            let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
            let result = await GeneralAction.perform(
                action, authority: gate, risk: .ask("Sending"),
                confirm: { _ in log.append("asked"); return true },
                identity: .init(before: { log.append("before"); return before }, after: { log.append("after"); return after }),
                current: { true }, recheck: { .ask("Sending") },
                write: { log.append("sent"); return .delivered }, effect: { .verified("done") }, evidence: "")
            return (result, log)
        }
        let good = try await run(before: nil, after: nil)
        #expect(good.1 == ["before", "asked", "after", "sent"] && good.0.verified)
        let swapped = try await run(before: nil, after: .replaced)
        #expect(swapped.1 == ["before", "asked", "after"] && !swapped.0.ok)
        #expect(swapped.0.message.contains(TargetRefusal.replaced.message))
        let unclear = try await run(before: .lookAlike, after: nil)
        #expect(unclear.1 == ["before"] && !unclear.0.ok)
    }

    @Test func fullNamesAndPopoversCanBeConfirmed() {
        let name = "Reset password for " + String(repeating: "a very long account name ", count: 6)
        func look(_ label: String, extra: [AXElementSnapshot] = []) -> DesktopObservation {
            DesktopObservation(bundleID: "a.b", elements: [
                .init(ref: 1, role: "AXButton", label: label, frame: [900, 10, 50, 20])] + extra, scopeID: Self.scope)
        }
        let window = WindowCaptureScope(pid: 9, bundle: "a.b", windowID: 3, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        func check(_ now: DesktopObservation, full: Bool = true, surface: CGRect? = CGRect(x: 850, y: 0, width: 200, height: 200)) -> TargetRefusal? {
            if case .failure(let refusal) = VerifiedTarget.reidentify(ref: 1, from: look(name), in: now, originalScope: window,
                                                                      currentScope: window, fullNames: full, surface: surface) { return refusal }
            return nil
        }
        #expect(check(look(name)) == nil)
        #expect(check(look(name), full: false) == .incompleteLabel)
        #expect(check(look(name), surface: nil) == .outsideWindow)
        #expect(check(look(name + "x")) == .labelChanged)
        let fake = AXElementSnapshot(ref: 2, role: "AXButton", label: name.replacingOccurrences(of: "o", with: "о"), frame: [900, 40, 50, 20])
        #expect(check(look(name, extra: [fake])) == .lookAlike)
        #expect(VerifiedTarget.hasLookAlike(name, in: look(name, extra: [fake]).elements))
        #expect(!VerifiedTarget.hasLookAlike(name, in: look(name).elements))
    }
    private static let scope = UUID()

    @Test func theFrontWindowIsTheOneAskedAbout() {
        let bounds = CGRect(x: 5, y: 5, width: 100, height: 100)
        func row(_ id: UInt32, pid: pid_t = 7, layer: Int = 0, bounds: CGRect = bounds) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
             kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary]
        }
        let rows = [row(1, pid: 8), row(2, layer: 3), row(3, bounds: .zero), row(4), row(5)]
        #expect(VerifiedTarget.frontWindowID(pid: 7, bounds: bounds, rows: rows) == 4)
        #expect(VerifiedTarget.frontWindowID(pid: 9, bounds: bounds, rows: rows) == nil)
    }

    // MARK: Protected apps

    @Test func passwordManagersAreNeverRead() {
        for bundle in ["com.1password.1password", "com.agilebits.onepassword-osx", "com.agilebits.onepassword7", "com.bitwarden.desktop",
                       "org.keepassxc.keepassxc", "com.lastpass.LastPass", "com.dashlane.Dashlane", "com.apple.Passwords",
                       "com.apple.keychainaccess", "in.sinew.Enpass-Desktop"] {
            #expect(!CapturePrivacyFilter().allowsWindow(bundleID: bundle))
            #expect(!CapturePrivacyFilter(excludedBundleIDs: []).allowsWindow(bundleID: bundle))
            // Control names, rows and text all start from this target.
            #expect(DesktopTarget(pid: 4242, bundle: bundle, window: nil) == nil)
            #expect(ActionRisk.protected(bundle))
        }
        #expect(CapturePrivacyFilter().allowsWindow(bundleID: "com.apple.finder"))
    }
}
