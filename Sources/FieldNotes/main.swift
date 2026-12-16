import AppKit

private enum Note: String, CaseIterable {
    case atlas = "note.atlas"
    case birch = "note.birch"
    case harbor = "note.harbor"
    case archive = "note.atlas.archive"

    var title: String {
        switch self {
        case .atlas, .archive: "Atlas"
        case .birch: "Birch"
        case .harbor: "Harbor"
        }
    }

    var text: String {
        switch self {
        case .atlas: "Trace the ridge above the lake. Mark the switchback where the old trail meets the new one."
        case .birch: "The white trunks catch the last light. A pair of robins has returned to the clearing."
        case .harbor: "At low tide the footpath runs all the way to the lighthouse. Return before dusk."
        case .archive: "Archived survey. The north trail was closed for repairs when we visited last year."
        }
    }
}

@MainActor
private final class Notebook: NSObject, NSApplicationDelegate {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 358),
        styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let selectedTitle = NSTextField(labelWithString: "")
    private let selectedID = NSTextField(labelWithString: "")
    private let paragraph = NSTextField(wrappingLabelWithString: "")
    private let notes = NSStackView()
    private var buttons: [Note: NSButton] = [:]
    private let ignore = NSButton(checkboxWithTitle: "Accept without opening", target: nil, action: nil)
    private let duplicates = NSButton(checkboxWithTitle: "Duplicate Atlas", target: nil, action: nil)
    private let reset = NSButton(title: "Reset", target: nil, action: nil)

    override init() {
        super.init()
        window.title = "Field Notes"
        window.isReleasedWhenClosed = false
        selectedTitle.setAccessibilityRole(.staticText)
        selectedTitle.setAccessibilityIdentifier("selected.title")
        selectedTitle.font = .systemFont(ofSize: 30, weight: .semibold)
        selectedID.setAccessibilityRole(.staticText)
        selectedID.setAccessibilityIdentifier("selected.id")
        selectedID.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        selectedID.textColor = .secondaryLabelColor
        paragraph.font = .systemFont(ofSize: 16)
        paragraph.maximumNumberOfLines = 4

        let heading = NSTextField(labelWithString: "NOTEBOOK")
        heading.textColor = .secondaryLabelColor
        heading.font = .systemFont(ofSize: 11, weight: .semibold)
        notes.orientation = .vertical
        notes.alignment = .leading
        notes.spacing = 10
        notes.addArrangedSubview(heading)
        for note in Note.allCases {
            let button = NSButton(title: note.title, target: self, action: #selector(openNote(_:)))
            button.setAccessibilityRole(.button)
            button.setAccessibilityTitle(note.title)
            button.setAccessibilityIdentifier(note.rawValue)
            button.widthAnchor.constraint(equalToConstant: 144).isActive = true
            button.controlSize = .large
            buttons[note] = button
            if note != .archive { notes.addArrangedSubview(button) }
        }

        ignore.setAccessibilityIdentifier("fixture.noop")
        duplicates.setAccessibilityIdentifier("fixture.duplicates")
        duplicates.target = self
        duplicates.action = #selector(toggleDuplicate)
        reset.setAccessibilityIdentifier("fixture.reset")
        reset.target = self
        reset.action = #selector(resetNotebook)
        let controls = NSStackView(views: [ignore, duplicates, reset])
        controls.spacing = 24
        let detail = NSStackView(views: [selectedTitle, selectedID, paragraph])
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.setCustomSpacing(20, after: selectedID)
        let separator = NSBox()
        separator.boxType = .separator
        let root = NSView(frame: window.contentLayoutRect)
        window.contentView = root
        for view in [notes, detail, separator, controls] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            notes.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            notes.topAnchor.constraint(equalTo: root.topAnchor, constant: 30),
            detail.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 210),
            detail.topAnchor.constraint(equalTo: notes.topAnchor),
            detail.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -32),
            paragraph.widthAnchor.constraint(equalTo: detail.widthAnchor),
            controls.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            separator.leadingAnchor.constraint(equalTo: notes.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -18)
        ])
        show(.birch)
    }

    private func show(_ note: Note) {
        selectedID.stringValue = note.rawValue
        selectedTitle.stringValue = note.title
        paragraph.stringValue = note.text
    }

    @objc private func openNote(_ sender: NSButton) {
        guard ignore.state == .off, let note = buttons.first(where: { $0.value === sender })?.key else { return }
        show(note)
    }

    @objc private func toggleDuplicate() {
        guard let archive = buttons[.archive] else { return }
        if duplicates.state == .on {
            if archive.superview == nil { notes.addArrangedSubview(archive) }
        } else {
            notes.removeArrangedSubview(archive)
            archive.removeFromSuperview()
            if selectedID.stringValue == Note.archive.rawValue { show(.birch) }
        }
    }

    @objc private func resetNotebook() {
        ignore.state = .off
        duplicates.state = .off
        toggleDuplicate()
        show(.birch)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Exercises native control actions without requiring a cross-process AX grant.
    func selfTest() {
        func verify(_ expected: Note) {
            print("Selected ID", selectedID.stringValue, selectedID.accessibilityValue() as Any, selectedTitle.accessibilityValue() as Any)
            precondition(selectedID.accessibilityValue() == expected.rawValue)
            precondition(selectedTitle.accessibilityValue() == expected.title)
        }
        func press(_ button: NSButton) {
            button.performClick(nil)
        }
        precondition(selectedID.accessibilityRole() == .staticText && selectedTitle.accessibilityRole() == .staticText)
        verify(.birch)
        for note in Note.allCases where note != .archive {
            let button = buttons[note]!
            precondition(button.accessibilityIdentifier() == note.rawValue)
            precondition(button.accessibilityRole() == .button && button.accessibilityTitle() == note.title)
            press(button)
            verify(note)
        }
        press(ignore)
        press(buttons[.atlas]!)
        verify(.harbor)
        press(ignore)
        press(duplicates)
        precondition(notes.arrangedSubviews.compactMap { $0 as? NSButton }.filter { $0.title == "Atlas" }.count == 2)
        press(buttons[.archive]!)
        verify(.archive)
        press(reset)
        precondition(selectedID.accessibilityRole() == .staticText && selectedTitle.accessibilityRole() == .staticText)
        verify(.birch)
        precondition(buttons[.archive]?.superview == nil && ignore.state == .off && duplicates.state == .off)
        print("Field Notes passed native AX control checks")
    }
}

let app = NSApplication.shared
private let notebook = Notebook()
if CommandLine.arguments.contains("--self-test") {
    notebook.selfTest()
} else {
    app.setActivationPolicy(.regular)
    app.delegate = notebook
    let menu = NSMenu()
    let item = menu.addItem(withTitle: "Field Notes", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    submenu.addItem(withTitle: "Quit Field Notes", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.submenu = submenu
    app.mainMenu = menu
    app.run()
}
