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
