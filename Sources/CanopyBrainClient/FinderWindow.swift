import AppKit
import ApplicationServices
import Foundation

struct FinderWindow<ID: Equatable>: Equatable {
    let id: ID
    let folder: URL
    var minimized: Bool

    // Candidates exclude the foreground window. Count matching windows, not unique paths.
    static func choose(_ intent: EverydayIntent, from candidates: [Self]) throws -> Self? {
        let matches: [Self]
        switch intent {
        case .move(_, let name), .copy(_, let name):
            matches = candidates.filter { $0.folder.lastPathComponent == name }
            if matches.isEmpty { return nil } // Existing expanded subfolder case.
        case .moveOther, .copyOther: matches = candidates
        default: return nil
        }
        guard matches.count == 1, let match = matches.first else {
            throw EverydayFailure("Which Finder window? Give the folder name.")
        }
        guard !match.minimized else { throw EverydayFailure("Restore the destination window first.") }
        return match
    }

    func matches(_ intent: EverydayIntent, live: [Self]?) -> Bool {
        guard let live, let match = try? Self.choose(intent, from: live) else { return false }
        return self == match
    }
}

extension EverydayAccessibility {
    typealias Window = FinderWindow<AXUIElement>

    func finderFolder(_ node: AXUIElement) -> URL? {
        let ref = node.documentReference
        guard !ref.isEmpty, let folder = ref.hasPrefix("/") ? URL(fileURLWithPath: ref) : URL(string: ref),
              folder.isFileURL, ["", "localhost"].contains(folder.host ?? ""), folder.path.hasPrefix("/"),
              !ActionRisk.disguised(folder.path) else { return nil }
        return folder
    }

    // Read only window identities and documents here. Never derive a path from a title or a row.
    func otherWindows(source: URL, destination: AXUIElement? = nil) -> [Window]? {
        guard let windows = root.read(kAXWindowsAttribute) as? [AXUIElement],
              windows.count <= 24, Set(windows).count == windows.count, windows.contains(window),
              root.element(kAXFocusedWindowAttribute) == window else { return nil }
        var others: [Window] = []
        var owner: pid_t = 0
        guard AXUIElementGetPid(root, &owner) == .success else { return nil }
        // Check unrelated windows first to rule out a new name collision.
        // Finish with the two reviewed windows. Never traverse controls here.
        var ordered = windows
        if let destination {
            guard destination != window, windows.contains(destination) else { return nil }
            ordered = windows.filter { $0 != window && $0 != destination } + [window, destination]
        }
        for node in ordered {
            var pid: pid_t = 0
            guard AXUIElementGetPid(node, &pid) == .success, pid == owner,
                  node.string(kAXSubroleAttribute) == kAXStandardWindowSubrole,
                  node.bool(kAXModalAttribute) == false, let minimized = node.bool(kAXMinimizedAttribute),
                  let folder = finderFolder(node) else { return nil }
            if node == window {
                guard !minimized, folder == source else { return nil }
            } else {
                others.append(Window(id: node, folder: folder, minimized: minimized))
            }
        }
        return others
    }
}

@MainActor
struct FinderTransfer {
    let plan: FinderPlan
    let windowsMatch: () -> Bool
    let visible: () -> Bool

    func precommit(hold: () -> DesktopResult?) -> DesktopResult? {
        let changed = DesktopResult.refused("Check the file and both Finder windows.")
        do { try plan.prepareTransfer() } catch { return changed }
        guard visible() else { return changed }
        if let refusal = hold() { return refusal }
        return plan.checkTransfer(windowsMatch: windowsMatch) ? nil : changed
    }
}

// AX-only scope for the matched Finder window. It stays behind the source.
// Its title is private comparison data and never supplies a file or folder name.
struct FinderDestinationScope: Equatable {
    let scope: WindowCaptureScope
    private let title: Data

    init?(owner: pid_t, pid: pid_t, signed: Bool, title: String, bounds: CGRect, display: DisplayGeometry?) {
        let bundle = "com.apple.finder"
        guard owner > 0, pid == owner, signed, CapturePrivacyFilter().allowsWindow(bundleID: bundle),
              !bounds.isEmpty, !bounds.isNull, !bounds.isInfinite,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              WindowCaptureScope.allowsText(title),
              WindowCaptureScope.pairedWindowRestriction(role: kAXWindowRole, subrole: kAXStandardWindowSubrole,
                                                          title: title, description: "") == nil else { return nil }
        self.scope = WindowCaptureScope(pid: pid, bundle: bundle, bounds: bounds, display: display)
        self.title = Data(title.utf8)
    }

    @MainActor static func read(_ node: AXUIElement, root: AXUIElement) -> Self? {
        var owner: pid_t = 0, pid: pid_t = 0
        guard AXUIElementGetPid(root, &owner) == .success, AXUIElementGetPid(node, &pid) == .success,
              pid == owner, let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated, !app.isHidden, app.bundleIdentifier == "com.apple.finder",
              node.string(kAXRoleAttribute) == kAXWindowRole,
              node.string(kAXSubroleAttribute) == kAXStandardWindowSubrole,
              node.bool(kAXModalAttribute) == false, node.bool(kAXMinimizedAttribute) == false,
              let bounds = AXTreeCrawler.frameAttribute(node) else { return nil }
        let display = DisplayGeometry.containing(windowBounds: bounds, in: WindowDisplay.currentDisplayGeometries())
        return Self(owner: owner, pid: pid, signed: AppleSignature.matches(pid: pid, bundle: "com.apple.finder"),
                    title: node.string(kAXTitleAttribute), bounds: bounds, display: display)
    }

    @MainActor func unchanged(_ node: AXUIElement) -> Bool {
        AXTreeCrawler.frameAttribute(node) == scope.bounds && node.string(kAXTitleAttribute).utf8.elementsEqual(title)
    }

    func allowsCover<ID: Equatable>(_ hit: ID?, source: ID, destination: ID) -> Bool {
        guard let hit else { return false }
        return hit == source || hit == destination
    }
}

// The full scan precedes the hold. Only these reviewed references may be read afterwards.
struct FinderLiveRead<ID: Equatable>: Equatable {
    var frontmost: pid_t
    var focused: ID
    var source, destination: URL
    var selected: [ID]
    var item: URL

    func matches(_ read: () -> Self?) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(40)
        guard let live = read(), ContinuousClock.now < deadline, live.selected.count == 1 else { return false }
        return live == self
    }
}

extension EverydayAccessibility {
    func finalFinderRead(destination: Window, scope: FinderDestinationScope, list: AXUIElement,
                         link: AXUIElement) -> FinderLiveRead<AXUIElement>? {
        for node in [root, window, destination.id, list, link] {
            guard AXUIElementSetMessagingTimeout(node, 0.04) == .success else { return nil }
        }
        guard scope.unchanged(destination.id), destination.id.bool(kAXMinimizedAttribute) == false,
              destination.id.bool(kAXModalAttribute) == false, window.bool(kAXMinimizedAttribute) == false,
              let target = finderFolder(destination.id), let source = finderFolder(window),
              let selected = list.read(kAXSelectedRowsAttribute) as? [AXUIElement], selected.count == 1,
              let raw = link.read(kAXURLAttribute) as? URL, raw.isFileURL,
              let item = (raw as NSURL).filePathURL, ["", "localhost"].contains(item.host ?? ""),
              let focused = root.element(kAXFocusedWindowAttribute),
              let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return FinderLiveRead(frontmost: frontmost, focused: focused, source: source,
                              destination: target, selected: selected, item: item)
    }
}
