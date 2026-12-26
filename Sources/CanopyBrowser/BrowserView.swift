import AppKit
import SwiftUI
import WebKit

@MainActor
private final class Board: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = Board()
    let pages = WebTarget.lookupTargets.map { BrowserPage($0) }
    @Published var selection: WebTarget? {
        didSet {
            if let oldValue, oldValue != selection { page(oldValue).relinquish() }
        }
    }
    @Published var scratch = ""
    @Published private(set) var expanded = false
    private var window: NSWindow?

    func page(_ target: WebTarget) -> BrowserPage { pages.first { $0.target == target }! }

    func expand() {
        if let window { window.makeKeyAndOrderFront(nil); return }
        expanded = true
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let frame = bounds.insetBy(dx: bounds.width * 0.045, dy: bounds.height * 0.07)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Canopy Web"
        window.delegate = self
        window.contentMinSize = NSSize(width: 540, height: 480)
        window.contentView = NSHostingView(rootView: Workbench(board: self, large: true).padding(12))
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
        expanded = false
    }

    func stop() { pages.forEach { $0.cancel() } }

    func journal(_ url: URL) {
        let time = Date.now.formatted(date: .abbreviated, time: .standard)
        scratch += (scratch.isEmpty ? "" : "\n") + "\(time) · \(url.absoluteString)\n"
    }
}

public struct BrowserView: View {
    @ObservedObject private var board = Board.shared
    public init() {}
    public var body: some View {
        if board.expanded {
            VStack(spacing: 12) {
                Text("Web workspace is open in a separate window.")
                Button("Show workspace") { board.expand() }
                Button("Stop loading and pause media") { board.stop() }
            }
        } else {
            Workbench(board: board, large: false)
                .onDisappear { if !board.expanded { board.stop() } }
        }
    }
}

private struct Workbench: View {
    @ObservedObject var board: Board
    let large: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("View", selection: $board.selection) {
                    Text("Grid").tag(nil as WebTarget?)
                    ForEach(WebTarget.lookupTargets) { Text($0.rawValue).tag(Optional($0)) }
                }.labelsHidden().pickerStyle(.segmented)
                if !large {
                    Button { board.expand() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .help("Expand into a resizable window").accessibilityLabel("Expand")
                }
                Button("Stop all") { board.stop() }.help("Stop loading and pause all media")
            }.controlSize(.small)
            if let target = board.selection {
                Pane(page: board.page(target), board: board, small: false).id(target)
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Pane(page: board.page(.maps), board: board, small: true)
                        Pane(page: board.page(.music), board: board, small: true)
                    }.frame(maxHeight: .infinity)
                    HStack(spacing: 8) {
                        Pane(page: board.page(.weather), board: board, small: true)
                        VStack(alignment: .leading) {
                            Label("Scratch notes", systemImage: "note.text").font(.headline)
                            TextEditor(text: $board.scratch).font(.body)
                            Text("Local to this session").font(.caption).foregroundStyle(.secondary)
                        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    }.frame(maxHeight: .infinity)
                }
            }
            Text("Open links to load live sites. Complete any human checks yourself. Review results on the page.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Pane: View {
    @ObservedObject var page: BrowserPage
    let board: Board
    let small: Bool

    private func icon(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name) }.help(label).accessibilityLabel(label)
    }

    private var toolbar: some View {
        HStack(spacing: 5) {
            icon("chevron.backward", "Back") { page.goBack() }.disabled(!page.canGoBack)
            if page.loading {
                icon("xmark", "Stop loading") { page.cancel() }
            } else {
                icon("arrow.clockwise", "Reload") { page.page?.reload() }
            }
            Text(page.location?.host ?? page.target.rawValue).font(.caption).lineLimit(1)
                .truncationMode(.middle).help(page.location?.absoluteString ?? "")
            Spacer(minLength: 0)
            if small {
                icon("arrow.up.left.and.arrow.down.right", "Focus this pane") { board.selection = page.target }
            } else {
                icon("minus.magnifyingglass", "Zoom out") { page.magnify(-0.25) }
                Text("\(Int(page.zoom * 100))%").font(.caption.monospacedDigit())
                icon("plus.magnifyingglass", "Zoom in") { page.magnify(0.25) }
                if let location = page.location, WebTarget.permitted(location) {
                    icon("note.text.badge.plus", "Add this URL and time to scratch notes") { board.journal(location) }
                    icon("safari", "Open in default browser") { NSWorkspace.shared.open(location) }
                }
            }
            icon("house", "Close page and return to search") { page.reset() }
        }.controlSize(.small)
    }

    var body: some View {
        VStack(spacing: 6) {
            if let view = page.page {
                toolbar
                if !small && page.target == .video && !page.needsCheck {
                    if let url = page.location, WebJob.video(page.search).accepts(url) {
                        HStack {
                            TextField("Exact video title", text: $page.videoTitle)
                                .textFieldStyle(.roundedBorder)
                            Button(page.videoMatch == nil ? "Find match" : "Open match") {
                                let reviewed = page.videoMatch
                                Task { await page.checkVideo(opening: reviewed) }
                            }
                            .disabled(page.videoTitle.isEmpty)
                        }
                        .controlSize(.small)
                        .disabled(page.loading || page.checkingVideo || page.error != nil)
                    }
                    if let message = page.videoStatus {
                        Text(message).font(.caption).lineLimit(2).textSelection(.enabled)
                    }
                }
                if !small && page.target != .music && !page.needsCheck {
                    HStack {
                        Button("Read values") { page.readValues() }.controlSize(.small)
                            .disabled(page.loading || page.error != nil)
                        Text(page.evidence ?? "Extract matching values locally. Check their context below.")
                            .lineLimit(2).font(.caption).textSelection(.enabled)
                    }
                }
                if page.needsCheck {
                    HStack {
                        Text("Complete the check below.").font(.caption)
                        Button("Done") { page.acknowledge() }.controlSize(.small)
                    }
                }
                if let error = page.error {
                    Text(error).font(.caption).lineLimit(3).help(error)
                }
                WebSurface(view: view).id(ObjectIdentifier(view)).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer(minLength: 2)
                Text(page.target.rawValue).font(.headline)
                if page.target.editable {
                    Text(page.target.prompt).font(.caption).foregroundStyle(.secondary)
                    TextField(page.target.prompt, text: $page.search).textFieldStyle(.roundedBorder)
                        .onSubmit { page.open(page.target.destination(page.search)) }
                } else { Text(page.target.seed).font(.callout) }
                Button(actionTitle) { page.open(page.target.destination(page.search)) }
                    .disabled(page.target.destination(page.search) == nil)
                if page.target == .weather {
                    Button("Open weather.com") { page.open(URL(string: "https://weather.com/")) }
                }
                if page.target == .video {
                    Button("Open Varun Mayya’s channel") { page.open(URL(string: "https://www.youtube.com/@varunmayya")) }
                }
                if page.target == .maps {
                    Text("Compare NH 48 with the current routes.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
            }
        }.padding(8).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10)).clipped()
    }

    private var actionTitle: String {
        switch page.target {
        case .maps: "Airport directions in Maps"
        case .music: "Browse Pixabay Music"
        case .weather: "Search Google"
        case .video: "Search YouTube"
        case .rail: "View trains on ixigo"
        case .form: "Open form"
        }
    }
}

@MainActor
extension BrowserView {
    static func selectForTask(_ target: WebTarget) throws -> BrowserPage {
        let board = Board.shared
        if let selection = board.selection, board.page(selection).needsCheck { throw WebTaskError.humanCheck }
        board.selection = target
        if board.expanded { board.expand() }
        return board.page(target)
    }

    /// The pane that still shows this exact tab, if the user has not left it.
    static func page(for tab: BrowserTabIdentity) -> BrowserPage? {
        let board = Board.shared
        return board.pages.first { $0.tabID == tab.tabID && board.selection == $0.target }
    }

    static func isSelected(_ target: WebTarget) -> Bool { Board.shared.selection == target }
}
