import AppKit
import ApplicationServices

// Test window for acceptance cases W02, W03 and W12. It fakes an export job with
// labels Pip can read, then makes the evidence ambiguous on request. It does no
// real work. What truly happened to each job goes to a separate log file.

/// The independent record: what each job really did, whatever the window shows.
private struct TruthLog {
    let url: URL

    init(path: String?) {
        let name = "canopy-watch-fixture-\(getpid()).jsonl"
        url = path.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            fatalError("Cannot write the log at \(url.path)")
        }
    }

    func write(_ event: String, job: String?) {
        var entry: [String: Any] = ["event": event, "uptime_ms": Int(ProcessInfo.processInfo.systemUptime * 1000),
                                    "utc": ISO8601DateFormatter().string(from: Date())]
        entry["job"] = job
        guard let handle = try? FileHandle(forWritingTo: url),
              let line = try? JSONSerialization.data(withJSONObject: entry, options: .sortedKeys) else {
            fatalError("Cannot write the log at \(url.path)")
        }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(line + Data("\n".utf8))
    }
}

/// One job row: a status label that names exactly one progress bar.
@MainActor
private final class JobRow {
    let job = String(UInt64.random(in: .min ... .max) | 1 << 63, radix: 16)
    let label = NSTextField(labelWithString: "Exporting")
    let bar = NSProgressIndicator()
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 24))

    init() {
        label.frame = NSRect(x: 0, y: 2, width: 150, height: 20)
        label.setAccessibilityIdentifier("job.status")
        bar.isIndeterminate = false
        bar.doubleValue = 40
        bar.frame = NSRect(x: 160, y: 2, width: 250, height: 20)
        bar.setAccessibilityIdentifier("job.progress")
        label.setAccessibilityServesAsTitleForUIElements([bar])
        bar.setAccessibilityTitleUIElement(label)
        view.addSubview(label)
        view.addSubview(bar)
    }
}

@MainActor
private final class Fixture: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 400),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    let log: TruthLog
    private let root = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: 400))
    private let wait = NSButton(checkboxWithTitle: "Wait 8 seconds before each change", target: nil, action: nil)
    private let replaceOnEdit = NSButton(checkboxWithTitle: "Editing the name or moving the window replaces the job",
                                         target: nil, action: nil)
    private let name = NSTextField(string: "")
    private var row = JobRow()
    private var second: JobRow?
    private var logLine: NSTextField?
    private var clip: NSScrollView?
    private var table: NSTableView?
    private var shownJob = ""
    private var ended = false
    private var pending: [DispatchWorkItem] = []

    private lazy var actions: [(String, Selector)] = [
        ("Start new job", #selector(startNew)), ("Finish job", #selector(finish)), ("Fail job", #selector(fail)),
        ("Add log line", #selector(addLogLine)), ("Add second job", #selector(addSecond)),
        ("Clip row", #selector(clipRow)), ("Replace control", #selector(replaceControl)),
        ("Reuse table row", #selector(reuseRow)), ("Reset", #selector(reset)),
    ]

    init(log: TruthLog) {
        self.log = log
        super.init()
        window.title = "Watch Fixture"
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.delegate = self
        for (index, action) in actions.enumerated() {
            let button = NSButton(title: action.0, target: self, action: #selector(press(_:)))
            button.tag = index
            button.frame = NSRect(x: 20 + (index % 3) * 195, y: 130 - (index / 3) * 36, width: 185, height: 30)
            root.addSubview(button)
        }
        wait.frame = NSRect(x: 20, y: 172, width: 580, height: 20)
        replaceOnEdit.frame = NSRect(x: 20, y: 196, width: 580, height: 20)
        name.placeholderString = "Name of the next job"
        name.frame = NSRect(x: 20, y: 224, width: 420, height: 24)
        name.delegate = self
        let path = NSTextField(labelWithString: "Log: \(log.url.path)")
        path.isSelectable = false
        path.lineBreakMode = .byTruncatingMiddle
        path.font = .systemFont(ofSize: 11)
        path.frame = NSRect(x: 20, y: 14, width: 580, height: 16)
        for view in [wait, replaceOnEdit, name, path] { root.addSubview(view) }
        reset()
    }

    // MARK: Scenes

    @objc private func press(_ sender: NSButton) {
        let selector = actions[sender.tag].1
        guard wait.state == .on, selector != #selector(reset) else { perform(selector); return }
        let change = DispatchWorkItem { [weak self] in _ = self?.perform(selector) }
        pending.append(change)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: change)
    }

    private func removeScene() {
        for view in [row.view, second?.view, logLine, clip, table?.enclosingScrollView] { view?.removeFromSuperview() }
        second = nil
        logLine = nil
        clip = nil
        table = nil
    }

    private func show(_ next: JobRow, at y: CGFloat = 350) {
        next.view.frame.origin = NSPoint(x: 20, y: y)
        root.addSubview(next.view)
    }

    @objc private func startNew() {
        if !ended { log.write("replaced", job: shownJob) }
        removeScene()
        row = JobRow()
        begin(row.job)
        show(row)
    }

    private func begin(_ job: String) {
        shownJob = job
        ended = false
        log.write("running", job: job)
    }

    private func end(_ event: String, label: String) {
        guard !ended else { return }
        ended = true
        log.write(event, job: shownJob)
        row.label.stringValue = label
        row.bar.doubleValue = event == "success" ? 100 : row.bar.doubleValue
    }

    @objc private func finish() { end("success", label: "Export complete") }
    @objc private func fail() { end("failure", label: "Export failed") }

    /// Unrelated text with the exact words of a finished job.
    @objc private func addLogLine() {
        guard logLine == nil else { return }
        let line = NSTextField(labelWithString: "Export complete")
        line.frame = NSRect(x: 20, y: 262, width: 420, height: 20)
        line.setAccessibilityIdentifier("log.line")
        logLine = line
        root.addSubview(line)
        log.write("unrelated_log_line", job: nil)
    }

    @objc private func addSecond() {
        guard second == nil else { return }
        let other = JobRow()
        second = other
        show(other, at: 318)
        log.write("second_job_running", job: other.job)
    }

    /// Only the lower half of the status row stays visible.
    @objc private func clipRow() {
        guard clip == nil, table == nil else { return }
        let scroll = NSScrollView(frame: NSRect(x: 20, y: 350, width: 420, height: 12))
        scroll.drawsBackground = false
        row.view.frame.origin = .zero
        scroll.documentView = row.view
        clip = scroll
        root.addSubview(scroll)
        log.write("row_clipped", job: shownJob)
    }

    /// Same words, new controls: the old job is gone and another took its place.
    @objc private func replaceControl() { startNew() }

    /// The first press moves the job into a table row. The next gives that row to a new job.
    @objc private func reuseRow() {
        if let table {
            if !ended { log.write("replaced", job: shownJob) }
            begin(JobRow().job)
            row.label.stringValue = "Exporting"
            table.needsDisplay = true
            return
        }
        removeScene()
        let rows = NSTableView(frame: NSRect(x: 0, y: 0, width: 420, height: 30))
        rows.headerView = nil
        rows.rowHeight = 26
        rows.addTableColumn(NSTableColumn(identifier: .init("job")))
        rows.tableColumns[0].width = 420
        rows.dataSource = self
        rows.delegate = self
        let scroll = NSScrollView(frame: NSRect(x: 20, y: 340, width: 420, height: 40))
        scroll.documentView = rows
        table = rows
        root.addSubview(scroll)
        log.write("moved_to_table_row", job: shownJob)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { 1 }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? { row.view }

    @objc private func reset() {
        pending.forEach { $0.cancel() }
        pending = []
        wait.state = .off
        replaceOnEdit.state = .off
        if !shownJob.isEmpty { log.write("reset", job: shownJob) }
        ended = true
        startNew()
    }

    // MARK: W12

    /// A change to this window replaces the job but leaves the old row in place. The
    /// row later shows the new job's result, which must never be reported as the old one's.
    private func replaceBehindOldRow() {
        guard replaceOnEdit.state == .on, !ended else { return }
        replaceOnEdit.state = .off
        log.write("replaced_old_row_left_visible", job: shownJob)
        begin(JobRow().job)
        let change = DispatchWorkItem { [weak self] in self?.finish() }
        pending.append(change)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: change)
    }

    func controlTextDidChange(_ notification: Notification) { replaceBehindOldRow() }
    func windowDidMove(_ notification: Notification) { replaceBehindOldRow() }

    // MARK: App

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Self-test

    /// Reads this process's own accessibility tree, which needs no permission, and checks
    /// each scene has the shape it claims. It does not test Pip.
    func selfTest() {
        NSApp.finishLaunching()
        // Accessibility lists only windows on the Space in front, even behind a full-screen app.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.orderBack(nil)
        func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
        }
        struct Status { let element: AXUIElement; let text: String; let roles: [String]; let titled: Int; let whole: Bool }
        func frame(_ node: AXUIElement) -> CGRect {
            var origin = CGPoint.zero, size = CGSize.zero
            guard let position = read(node, kAXPositionAttribute), let extent = read(node, kAXSizeAttribute) else { return .null }
            AXValueGetValue(position as! AXValue, .cgPoint, &origin)
            AXValueGetValue(extent as! AXValue, .cgSize, &size)
            return CGRect(origin: origin, size: size)
        }
        let containers = ["AXWindow", "AXGroup", "AXScrollArea", "AXTable", "AXRow", "AXCell", "AXOutline", "AXList"]
        func statuses(_ node: AXUIElement, _ roles: [String], _ clip: CGRect, _ found: inout [Status]) {
            let role = read(node, kAXRoleAttribute) as? String ?? "?"
            let children = read(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
            // Pip refuses a window with a visible control it cannot look inside.
            // The green button's own child is the one exception it knows.
            let green = [kAXZoomButtonSubrole, kAXFullScreenButtonSubrole]
                .contains(read(node, kAXSubroleAttribute) as? String ?? "") && children.count == 1
            if !roles.contains("AXTable"), !green {
                precondition(containers.contains(role) || children.isEmpty, "\(role) hides children from Pip")
            }
            if role == kAXStaticTextRole, let text = read(node, kAXValueAttribute) as? String, text.hasPrefix("Export") {
                let links = read(node, kAXServesAsTitleForUIElementsAttribute) as? [AXUIElement] ?? []
                let bars = links.filter { read($0, kAXRoleAttribute) as? String == kAXProgressIndicatorRole }
                found.append(Status(element: node, text: text, roles: roles, titled: bars.count,
                                    whole: clip.contains(frame(node))))
            }
            let region = containers.contains(role) ? clip.intersection(frame(node)) : clip
            for child in children { statuses(child, roles + [role], region, &found) }
        }
        func scene() -> [Status] {
            window.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let app = AXUIElementCreateApplication(getpid())
            var windows: [AXUIElement] = []
            // The first window can take a moment to be listed.
            for _ in 0..<50 where windows.count != 1 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                windows = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            }
            guard windows.count == 1 else { fatalError("The window is not visible to accessibility") }
            precondition(read(windows[0], kAXSubroleAttribute) as? String == kAXStandardWindowSubrole)
            var found: [Status] = []
            statuses(windows[0], [], .infinite, &found)
            return found
        }
        func events() -> [(String, String?)] {
            (try! String(contentsOf: log.url, encoding: .utf8)).split(separator: "\n").map {
                let entry = try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
                return (entry["event"] as! String, entry["job"] as? String)
            }
        }

        var seen = scene()
        precondition(seen.count == 1 && seen[0].text == "Exporting" && seen[0].titled == 1 && seen[0].whole)
        let original = seen[0].element
        finish()
        seen = scene()
        precondition(seen.count == 1 && seen[0].text == "Export complete" && CFEqual(seen[0].element, original))
        reset()
        fail()
        precondition(scene().map(\.text) == ["Export failed"])

        reset()
        addLogLine()
        seen = scene()
        precondition(seen.count == 2 && seen.filter { $0.titled == 0 }.map(\.text) == ["Export complete"])
        reset()
        addSecond()
        seen = scene()
        precondition(seen.count == 2 && seen.allSatisfy { $0.titled == 1 && $0.text == "Exporting" })
        reset()
        clipRow()
        seen = scene()
        precondition(seen.count == 1 && !seen[0].whole && seen[0].roles.contains("AXScrollArea"))
        reset()
        let before = scene()[0].element
        let firstJob = shownJob
        replaceControl()
        seen = scene()
        precondition(seen.count == 1 && !CFEqual(seen[0].element, before) && shownJob != firstJob)
        reset()
        reuseRow()
        seen = scene()
        let rowJob = shownJob
        precondition(seen.count == 1 && seen[0].roles.contains("AXRow"))
        let rowLabel = seen[0].element
        reuseRow()
        seen = scene()
        precondition(CFEqual(seen[0].element, rowLabel) && seen[0].text == "Exporting" && shownJob != rowJob)

        reset()
        let watched = shownJob
        let oldRow = scene()[0].element
        replaceBehindOldRow()
        precondition(shownJob == watched, "Replacement needs its checkbox")
        replaceOnEdit.state = .on
        replaceBehindOldRow()
        seen = scene()
        precondition(CFEqual(seen[0].element, oldRow) && seen[0].text == "Exporting" && shownJob != watched)
        finish()
        precondition(scene()[0].text == "Export complete")
        let record = events()
        precondition(!record.contains { $0.0 == "success" && $0.1 == watched })
        precondition(record.last! == ("success", shownJob))
        pending.forEach { $0.cancel() }
        print("Watch Fixture passed its scene checks")
    }
}

let app = NSApplication.shared
private let arguments = CommandLine.arguments
private let logPath = arguments.firstIndex(of: "--log").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
private let fixture = Fixture(log: TruthLog(path: logPath))
if arguments.contains("--self-test") {
    app.setActivationPolicy(.accessory)
    fixture.selfTest()
} else {
    app.setActivationPolicy(.regular)
    app.delegate = fixture
    let menu = NSMenu()
    let item = menu.addItem(withTitle: "Watch Fixture", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    submenu.addItem(withTitle: "Quit Watch Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.submenu = submenu
    app.mainMenu = menu
    app.run()
}
