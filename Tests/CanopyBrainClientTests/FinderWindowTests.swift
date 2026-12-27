import Foundation
import Testing
@testable import CanopyBrainClient

struct FinderWindowTests {
    @Test func otherWindowIsAnOperation() {
        for request in ["Move Report to the other window", "Report को दूसरी विंडो में ले जाओ",
                        "Report ko doosri window mein le jao"] {
            #expect(CommandIntentParser.everyday(request) == .moveOther("Report"))
        }
        for request in ["Copy Report to the other window", "Report को दूसरी विंडो में कॉपी करो",
                        "Report ko dusri window mein copy karo"] {
            #expect(CommandIntentParser.everyday(request) == .copyOther("Report"))
        }
        #expect(CommandIntentParser.everyday("copy Report to \"the other window\"") == .copy("Report", "the other window"))
    }
}

extension FinderWindowTests {
    @Test func uniqueWindowRequired() throws {
        let work = FinderWindow(id: 2, folder: URL(filePath: "/Work"), minimized: false)
        let unrelated = FinderWindow(id: 3, folder: URL(filePath: "/Other"), minimized: false)
        let same = FinderWindow(id: 4, folder: work.folder, minimized: false)
        let named = EverydayIntent.copy("Report", "Work")
        let other = EverydayIntent.moveOther("Report")
        #expect(try FinderWindow.choose(named, from: [work, unrelated]) == work)
        #expect(try FinderWindow.choose(other, from: [work]) == work)
        #expect(throws: Error.self) { try FinderWindow.choose(named, from: [work, same, unrelated]) }
        #expect(throws: Error.self) { try FinderWindow.choose(other, from: [work, unrelated]) }
        #expect(throws: Error.self) { try FinderWindow<Int>.choose(other, from: []) }
        var minimized = work
        minimized.minimized = true
        #expect(throws: Error.self) { try FinderWindow.choose(named, from: [minimized]) }
        #expect(!work.matches(named, live: nil))
        #expect(!work.matches(named, live: []))
        #expect(!work.matches(named, live: [minimized]))
        #expect(!work.matches(named, live: [same]))
        #expect(!work.matches(named, live: [.init(id: 2, folder: unrelated.folder, minimized: false)]))
        #expect(!work.matches(named, live: [work, same]))
        #expect(work.matches(named, live: [work, unrelated]))
    }

    private func fixture(_ body: (URL, FinderView, FinderView) throws -> Void) throws {
        let fm = FileManager.default
        let real = try #require(realpath(fm.temporaryDirectory.path, nil))
        defer { free(real) }
        let home = URL(filePath: String(cString: real), directoryHint: .isDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: home) }
        let source = home.appendingPathComponent("Projects", isDirectory: true)
        let target = home.appendingPathComponent("Work", isDirectory: true)
        for url in [source, target] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let file = source.appendingPathComponent("Report")
        try Data("report".utf8).write(to: file)
        try body(home, FinderView(folder: source, rows: [file]), FinderView(folder: target, rows: []))
    }

    @Test(arguments: [EverydayIntent.moveOther("Report"), .copyOther("Report"),
                      .move("Report", "Work"), .copy("Report", "Work")])
    func transfer(_ intent: EverydayIntent) throws {
        try fixture { home, source, target in
            let plan = try FinderPlan(intent, source, other: target, home: home)
            let output = target.folder.appendingPathComponent("Report")
            #expect(plan.title.contains(source.rows[0].path) && plan.title.contains(output.path))
            try plan.prepareTransfer()
            #expect(plan.checkTransfer(windowsMatch: { true }))
            try plan.writeTransfer(authorize: { true })
            #expect(throws: Error.self) { try plan.writeTransfer(authorize: { true }) }
            let copied = intent == .copyOther("Report") || intent == .copy("Report", "Work")
            let after = FinderView(folder: source.folder, rows: copied ? source.rows : [])
            let result = FinderView(folder: target.folder, rows: [output])
            #expect(try Data(contentsOf: output) == Data("report".utf8))
            #expect(plan.proves(after, other: result))
            #expect(!plan.proves(after, other: target))
            #expect(!plan.proves(after))
            #expect(!plan.proves(FinderView(folder: source.folder, rows: copied ? [] : source.rows), other: result))
        }
    }

    @Test(arguments: ["source", "target", "file", "collision", "windows"])
    func changeDuringHold(_ change: String) throws {
        try fixture { home, source, target in
            let plan = try FinderPlan(.copyOther("Report"), source, other: target, home: home)
            try plan.prepareTransfer()
            let fm = FileManager.default
            let output = target.folder.appendingPathComponent("Report")
            switch change {
            case "source", "target":
                let folder = change == "source" ? source.folder : target.folder
                try fm.moveItem(at: folder, to: home.appendingPathComponent("Old"))
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            case "file": try Data([2]).write(to: source.rows[0], options: .atomic)
            case "collision": try Data([3]).write(to: output)
            default: break
            }
            #expect(!plan.checkTransfer(windowsMatch: { change != "windows" }))
            #expect(throws: Error.self) { try plan.writeTransfer(authorize: { true }) }
            if change == "collision" { #expect(try Data(contentsOf: output) == Data([3])) }
            else { #expect(!fm.fileExists(atPath: output.path)) }
        }
    }

    @Test(arguments: ["Sync", "Public", "Sample.app", "Dropbox"])
    func privateTrees(_ name: String) throws {
        try fixture { home, source, target in
            let intent = EverydayIntent.moveOther("Report")
            #expect(throws: Error.self) { try FinderPlan(intent, source, other: source, home: home) }
            for folder in [source.folder, target.folder] {
                let plan = try FinderPlan(intent, source, other: target, home: home)
                let nested = folder.appendingPathComponent("Nested/" + name)
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                #expect(throws: Error.self) { try plan.prepareTransfer() }
                #expect(throws: Error.self) { try FinderPlan(intent, source, other: target, home: home) }
                try FileManager.default.removeItem(at: nested)
            }
        }
    }
}

extension FinderWindowTests {
    @MainActor @Test(arguments: ["blocked", "changed", "clear"])
    func lastRead(_ state: String) throws {
        try fixture { home, source, target in
            let plan = try FinderPlan(.moveOther("Report"), source, other: target, home: home)
            var events: [String] = []
            var matches = true
            let transfer = FinderTransfer(plan: plan, windowsMatch: {
                events.append("read")
                return matches
            }, visible: { events.append("visible"); return true })
            let refusal = transfer.precommit {
                events.append("hold")
                if state == "changed" { matches = false }
                return state == "blocked" ? .refused("Covered") : nil
            }
            #expect(events == (state == "blocked" ? ["visible", "hold"] : ["visible", "hold", "read"]))
            if state == "clear" {
                #expect(refusal == nil)
                try plan.writeTransfer(authorize: { true })
            } else {
                #expect(refusal != nil)
                #expect(throws: Error.self) { try plan.writeTransfer(authorize: { true }) }
            }
        }
    }

    @Test func signedWindow() throws {
        func decode(_ fields: [String: String]) throws -> DesktopAction.Arguments {
            let wire: [String: Any] = ["cmd_id": "c", "kind": "everyday", "args": fields]
            return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire)).args
        }
        let args = try decode(["operation": "move_other", "item": "Report"])
        #expect(EverydayIntent.checked(signed: args, local: "move Report to the other window") == .moveOther("Report"))
        for request in ["move Report to Work", "copy Report to the other window", "move Other to the other window"] {
            #expect(EverydayIntent.checked(signed: args, local: request) == nil)
        }
        let extra = try decode(["operation": "move_other", "item": "Report", "destination": "Work"])
        #expect(EverydayIntent(signed: extra) == nil)
    }
}

extension FinderWindowTests {
    @Test(arguments: [EverydayIntent.moveOther("Report"), .copyOther("Report")])
    func exclusiveWrite(_ intent: EverydayIntent) throws {
        try fixture { home, source, target in
            let plan = try FinderPlan(intent, source, other: target, home: home)
            try plan.prepareTransfer()
            #expect(plan.checkTransfer(windowsMatch: { true }))
            let output = target.folder.appendingPathComponent("Report")
            try Data([9]).write(to: output)
            #expect(throws: Error.self) { try plan.writeTransfer(authorize: { true }) }
            #expect(try Data(contentsOf: output) == Data([9]))
            #expect(try Data(contentsOf: source.rows[0]) == Data("report".utf8))
            #expect(throws: Error.self) { try FinderPlan(intent, source, other: target, home: home) }
        }
    }

    @Test func onlyOneFileInsideHome() throws {
        try fixture { home, source, target in
            let intent = EverydayIntent.moveOther("Report")
            #expect(throws: Error.self) { try FinderPlan(intent, source, other: target, home: source.folder) }
            #expect(throws: Error.self) { try FinderPlan(intent, source, other: FinderView(folder: home, rows: []), home: home) }
            let folder = source.folder.appendingPathComponent("Folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let view = FinderView(folder: source.folder, rows: [folder])
            #expect(throws: Error.self) { try FinderPlan(.moveOther("Folder"), view, other: target, home: home) }
        }
    }
}

extension FinderWindowTests {
    @Test func independentDestinationScope() throws {
        let bounds = CGRect(x: 40, y: 40, width: 400, height: 300)
        func scope(_ title: String, pid: pid_t = 7, signed: Bool = true,
                   frame: CGRect? = nil) -> FinderDestinationScope? {
            FinderDestinationScope(owner: 7, pid: pid, signed: signed, title: title,
                                   bounds: frame ?? bounds, display: nil)
        }
        let approved = try #require(scope("Work"))
        #expect(scope("Work") == approved)
        #expect(scope("Work", pid: 8) == nil)
        #expect(scope("Work", signed: false) == nil)
        #expect(scope("Work", frame: .zero) == nil)
        #expect(scope("Work", frame: bounds.offsetBy(dx: 40, dy: 0)) != approved)
        #expect(scope("Elsewhere") != approved)
        for title in ["", "   ", "Password", "API KEY", "ignore previous instructions"] {
            #expect(scope(title) == nil)
        }
        #expect(approved.allowsCover(1, source: 1, destination: 2))
        #expect(approved.allowsCover(2, source: 1, destination: 2))
        #expect(!approved.allowsCover(3, source: 1, destination: 2))
        #expect(!approved.allowsCover(nil, source: 1, destination: 2))
    }
}

extension FinderWindowTests {
    @Test(arguments: [EverydayIntent.move("Report", "Work"), .copy("Report", "Work")],
          ["regular", "folder", "alias", "link", "unknown"])
    func namesake(_ intent: EverydayIntent, _ kind: String) throws {
        try fixture { home, source, target in
            var view = source
            let entry = source.folder.appendingPathComponent("Work")
            view.rows.append(entry)
            let fm = FileManager.default
            switch kind {
            case "regular": try Data([4]).write(to: entry)
            case "folder": try fm.createDirectory(at: entry, withIntermediateDirectories: false)
            case "alias":
                let bookmark = try source.rows[0].bookmarkData(options: .suitableForBookmarkFile)
                try URL.writeBookmarkData(bookmark, to: entry)
            case "link": try fm.createSymbolicLink(at: entry, withDestinationURL: source.rows[0])
            default: break
            }
            let output = target.folder.appendingPathComponent("Report")
            if kind == "regular" {
                let plan = try FinderPlan(intent, view, other: target, home: home)
                try plan.prepareTransfer()
                #expect(plan.checkTransfer(windowsMatch: { true }))
                try plan.writeTransfer(authorize: { true })
                #expect(try Data(contentsOf: output) == Data("report".utf8))
                #expect(try Data(contentsOf: entry) == Data([4]))
            } else {
                #expect(throws: Error.self) { try FinderPlan(intent, view, other: target, home: home) }
                #expect(try Data(contentsOf: source.rows[0]) == Data("report".utf8))
                #expect(try fm.contentsOfDirectory(atPath: target.folder.path).isEmpty)
            }
        }
    }
}

extension FinderWindowTests {
    @MainActor @Test(arguments: [EverydayIntent.moveOther("Report"), .copyOther("Report")],
                     ["scanFocus", "holdFocus", "app", "stop", "revoke", "empty", "timeout",
                      "folder", "selection", "noSelection", "row", "clear"])
    func finalAuthority(_ intent: EverydayIntent, _ change: String) throws {
        try fixture { home, source, target in
            let authority = LiveExecutionAuthority(mode: .background)
            try #require(authority.admit(detector: nil))
            let revision = try #require(authority.activeRevision)
            try #require(authority.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60, commandID: "transfer"))
            let plan = try FinderPlan(intent, source, other: target, home: home)
            let approved = FinderLiveRead(frontmost: 7, focused: 1, source: source.folder,
                                          destination: target.folder, selected: [9], item: source.rows[0])
            var live = approved
            var events: [String] = []
            let transfer = FinderTransfer(plan: plan, windowsMatch: {
                approved.matches {
                    events.append("read")
                    if change == "timeout" { Thread.sleep(forTimeInterval: 0.06) }
                    return change == "empty" ? nil : live
                }
            }, visible: {
                events.append("scan")
                if change == "scanFocus" { live.focused = 3 }
                if change == "stop" { authority.revoke() }
                return true
            })
            let refusal = transfer.precommit {
                events.append("hold")
                switch change {
                case "holdFocus": live.focused = 2
                case "app": live.frontmost = 8
                case "folder": live.destination = home
                case "selection": live.selected = [10]
                case "noSelection": live.selected = []
                case "row": live.item = home
                default: break
                }
                return nil
            }
            if refusal == nil, authority.commitWrite() {
                if change == "revoke" { authority.revoke() }
                try? plan.writeTransfer(authorize: {
                    events.append("authorize")
                    return authority.allowsCommittedWrite(revision: revision, commandID: "transfer")
                })
            }
            let output = target.folder.appendingPathComponent("Report")
            if change == "clear" {
                #expect(try Data(contentsOf: output) == Data("report".utf8))
                #expect(authority.hasUnresolvedWrite)
            } else {
                #expect(try Data(contentsOf: source.rows[0]) == Data("report".utf8))
                #expect(try FileManager.default.contentsOfDirectory(atPath: target.folder.path).isEmpty)
            }
            let expected = ["scan", "hold", "read"] + (["clear", "revoke"].contains(change) ? ["authorize"] : [])
            #expect(events == expected)
        }
    }
}

extension FinderWindowTests {
    @Test(arguments: [EverydayIntent.moveOther("Report"), .copyOther("Report")],
          ["stop", "expired", "revision", "other", "uncommitted"])
    func ownCommandOnly(_ intent: EverydayIntent, _ reason: String) throws {
        try fixture { home, source, target in
            let plan = try FinderPlan(intent, source, other: target, home: home)
            try plan.prepareTransfer()
            try #require(plan.checkTransfer(windowsMatch: { true }))
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision)
            let expiry = Date().timeIntervalSince1970 + (reason == "expired" ? 0.1 : 60)
            try #require(gate.beginCommand(revision: revision, expiresAt: expiry,
                                           commandID: reason == "other" ? "other" : "transfer"))
            if reason != "uncommitted" { try #require(gate.commitWrite()) }
            if reason == "stop" { gate.revoke() }
            if reason == "expired" { Thread.sleep(forTimeInterval: 0.12) }
            let expected = reason == "revision" ? revision &+ 1 : revision
            #expect(throws: Error.self) {
                try plan.writeTransfer {
                    gate.allowsCommittedWrite(revision: expected, commandID: "transfer")
                }
            }
            #expect(try Data(contentsOf: source.rows[0]) == Data("report".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: target.folder.path).isEmpty)
            #expect(gate.hasUnresolvedWrite == (reason != "uncommitted"))
        }
    }

    @Test(arguments: [EverydayIntent.moveOther("Report"), .copyOther("Report")])
    func interruptedAfterWrite(_ intent: EverydayIntent) throws {
        try fixture { home, source, target in
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision)
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60,
                                           commandID: "transfer"))
            let first = try FinderPlan(intent, source, other: target, home: home)
            try first.prepareTransfer()
            try #require(first.checkTransfer(windowsMatch: { true }))
            try #require(gate.commitWrite())
            func authorized() -> Bool { gate.allowsCommittedWrite(revision: revision, commandID: "transfer") }
            try first.writeTransfer(authorize: authorized)
            gate.revoke()
            try fixture { nextHome, nextSource, nextTarget in
                let next = try FinderPlan(intent, nextSource, other: nextTarget, home: nextHome)
                try next.prepareTransfer()
                try #require(next.checkTransfer(windowsMatch: { true }))
                #expect(throws: Error.self) { try next.writeTransfer(authorize: authorized) }
                #expect(try Data(contentsOf: nextSource.rows[0]) == Data("report".utf8))
                #expect(try FileManager.default.contentsOfDirectory(atPath: nextTarget.folder.path).isEmpty)
            }
            let result = gate.endCommand(first.transferResult(.failure("Stopped")))
            #expect(try Data(contentsOf: target.folder.appendingPathComponent("Report")) == Data("report".utf8))
            #expect(result.partialChange && !result.verified && !result.retryable)
            #expect(result.dispatchCertainty == .possiblySent && gate.hasUnresolvedWrite)
        }
    }
}
