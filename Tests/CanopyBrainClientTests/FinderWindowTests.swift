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
            try plan.writeTransfer()
            #expect(throws: Error.self) { try plan.writeTransfer() }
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
            #expect(throws: Error.self) { try plan.writeTransfer() }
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
                try plan.writeTransfer()
            } else {
                #expect(refusal != nil)
                #expect(throws: Error.self) { try plan.writeTransfer() }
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
            #expect(throws: Error.self) { try plan.writeTransfer() }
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
