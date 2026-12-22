import AppKit
import Testing
@testable import CanopyBrainClient

extension ReachTests {
    final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 2 }
    }

    func table(_ bundle: String = "com.apple.finder", second: String = "Other",
               parent: String = "AXGroup", editor: Bool = false) throws -> Window {
        let items = [
            Node(role: "AXWindow", children: [1], frame: frame),
            Node(role: parent, children: [2], title: "Files", frame: frame),
            Node(role: "AXTable", children: [3, 4], frame: frame),
            Node(role: "AXRow", children: [5], frame: frame),
            Node(role: "AXRow", children: [6], frame: frame),
            Node(role: "AXStaticText", frame: frame, staticText: "First"),
            Node(role: editor ? "AXTextField" : "AXStaticText", frame: frame, staticText: second)
        ]
        guard case .complete(let result) = Window.scan(root: 0, bundle: bundle, read: { items[$0] })
        else { throw CocoaError(.fileReadUnknown) }
        return result
    }

    @Test func nativeSelection() async throws {
        let data = Rows()
        let view = NSTableView(frame: frame)
        view.dataSource = data
        view.reloadData()
        let snapshot = try table()
        let row = try #require(snapshot.row(3))
        var reads = 0
        let result = await row.select(current: { true }, refresh: { try? table() }, write: {
            view.selectRowIndexes([0], byExtendingSelection: false)
            return true
        }, selected: {
            reads += 1
            return view.selectedRowIndexes.map { $0 + 3 }
        })
        #expect(result == .verified && reads == 2)
        let changed = await row.select(current: { true }, refresh: { try? table() }, write: { true }, selected: {
            reads += 1
            return reads == 3 ? [3] : [3, 4]
        })
        #expect(changed == .unverified)
        let renamed = try table(second: "Changed")
        let other = try #require(try table().row(4))
        let stale = await other.select(current: { true }, refresh: { renamed }, write: { true }, selected: { [4] })
        #expect(stale == .refused)
        withExtendedLifetime(data) {}
    }

    @Test func rowRestrictions() async throws {
        for bundle in ["com.apple.finder", "com.apple.Notes", "com.apple.reminders",
                       "com.apple.Preview", "com.apple.systempreferences"] {
            #expect(try table(bundle).row(3)?.name == "First")
        }
        #expect(try table("com.apple.mail").row(3) == nil)
        #expect(try table(parent: "AXWebArea").row(3) == nil)
        #expect(try table(editor: true).row(3) == nil)
        let duplicate = try table(second: "First")
        let row = try #require(duplicate.row(3))
        let result = await row.select(current: { true }, refresh: { duplicate }, write: { true }, selected: { [3] })
        #expect(result == .refused)
    }
}

extension ReachTests {
    @Test func selectionBindsLaterInput() throws {
        let window = try table()
        let row = try #require(window.row(3))
        #expect(row.decision(surface: .finderList, previous: [], locked: nil) == .select)
        #expect(row.decision(surface: nil, previous: [], locked: nil) == .refuse)
        #expect(row.decision(surface: .finderList, previous: nil, locked: nil) == .refuse)
        #expect(row.decision(surface: .finderList, previous: [3, 4], locked: nil) == .ask)
        #expect(row.stillSelected(in: window, selected: [3]))
        #expect(!row.stillSelected(in: window, selected: [4]))
        #expect(!row.stillSelected(in: nil, selected: [3]))
        let note = try #require(try table("com.apple.Notes").row(3))
        #expect(note.decision(surface: .notes, previous: [], locked: true) == .ask)
        #expect(note.decision(surface: .notes, previous: [], locked: nil) == .ask)
        #expect(note.decision(surface: .notes, previous: [], locked: false) == .select)
    }
}
