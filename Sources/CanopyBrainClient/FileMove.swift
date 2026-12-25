import AppKit
import Darwin

/// One reviewed drag of a Finder item onto a folder, carried out as a single
/// rename. No pointer is held, nothing is overwritten and nothing is copied.
struct FileMove: Equatable, Sendable {
    let source: String
    let destination: String
    private let item: Identity
    private let folder: Identity

    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t

        init?(_ path: String) {
            var info = stat()
            // A link is never followed. It could lead outside the reviewed folder.
            guard lstat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            type = info.st_mode & S_IFMT
        }
    }

    enum Problem: Error, Equatable {
        case unnamed, outsideHome, protected, unsupported, sameFolder, intoItself, otherVolume, taken, changed, failed

        var message: String {
            switch self {
            case .unnamed: "The items under the two points are not the ones that were named."
            case .outsideHome: "Canopy only moves items inside your home folder."
            case .protected: "Canopy does not move items to or from this location."
            case .unsupported: "Only an ordinary file or folder can be moved into an ordinary folder."
            case .sameFolder: "This item is already in that folder."
            case .intoItself: "A folder cannot be moved into itself."
            case .otherVolume: "That folder is on another disk, so this would copy instead of move."
            case .taken: "That folder already has an item with this name."
            case .changed: "The file or folder changed. Nothing was moved."
            case .failed: "macOS did not allow this move."
            }
        }
    }

    init(item url: URL, named name: String, into folderURL: URL, called folderName: String,
         home: String = NSHomeDirectory()) throws(Problem) {
        guard url.isFileURL, folderURL.isFileURL else { throw .unnamed }
        let source = url.path, folder = folderURL.path
        guard Self.matches(url, name), Self.matches(folderURL, folderName) else { throw .unnamed }
        for path in [source, folder] {
            // Every parent must be real, so the reviewed path is the actual one.
            guard let real = realpath(path, nil) else { throw .changed }
            defer { free(real) }
            guard String(cString: real) == path else { throw .unsupported }
            guard path.hasPrefix(home + "/") else { throw .outsideHome }
            let parts = path.dropFirst(home.count + 1).split(separator: "/")
            guard let top = parts.first, !["Library", "Public", "Applications"].contains(String(top)),
                  !parts.contains(where: { $0.hasPrefix(".") }) else { throw .protected }
        }
        guard let item = Identity(source), let target = Identity(folder) else { throw .changed }
        // Desktop, Documents and the other folders directly in the home folder stay put.
        if item.type == S_IFDIR, url.deletingLastPathComponent().path == home { throw .protected }
        guard [S_IFREG, S_IFDIR].contains(item.type), target.type == S_IFDIR,
              !NSWorkspace.shared.isFilePackage(atPath: folder) else { throw .unsupported }
        // A file inside an app or a library is part of it, not an item in a folder.
        var parent = url.deletingLastPathComponent()
        while parent.path.count > home.count {
            guard !NSWorkspace.shared.isFilePackage(atPath: parent.path) else { throw .unsupported }
            parent.deleteLastPathComponent()
        }
        parent = folderURL.deletingLastPathComponent()
        while parent.path.count > home.count {
            guard !NSWorkspace.shared.isFilePackage(atPath: parent.path) else { throw .unsupported }
            parent.deleteLastPathComponent()
        }
        guard url.deletingLastPathComponent().path != folder else { throw .sameFolder }
        guard folder != source, !folder.hasPrefix(source + "/") else { throw .intoItself }
        guard item.device == target.device else { throw .otherVolume }
        let destination = folder + "/" + url.lastPathComponent
        guard Identity(destination) == nil else { throw .taken }
        self.source = source
        self.destination = destination
        self.item = item
        self.folder = target
    }

    /// Finder can hide an extension, so the shown name may lack it.
    private static func matches(_ url: URL, _ name: String) -> Bool {
        !name.isEmpty && (url.lastPathComponent == name || url.deletingPathExtension().lastPathComponent == name)
    }

    /// Both endpoints are still the reviewed ones and the name is still free.
    var current: Bool {
        Identity(source) == item && Identity((destination as NSString).deletingLastPathComponent) == folder &&
            Identity(destination) == nil
    }

    /// Atomic. The system refuses it if the name was taken in the meantime.
    func perform() throws(Problem) {
        guard current else { throw .changed }
        guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? .taken : .failed
        }
    }

    var verified: Bool { Identity(source) == nil && Identity(destination) == item }

    /// Local review text. It is never part of a reply to a model.
    var detail: String {
        func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
        return "Moves " + short(source) + "\nto " + short(destination)
    }
}

extension GesturePreview {
    /// The one file behind the visible point. Finder publishes its address on
    /// the item, and a name drawn anywhere else has none.
    @MainActor func finderItem(at point: CGPoint, window: AXUIElement, passiveOverlayID: UInt32?) -> URL? {
        guard operation == .file,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]],
              unobscured(at: point, rows: rows, passiveOverlayID: passiveOverlayID) else { return nil }
        var hit: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                                &hit) == .success, var node = hit,
              AXUIElementGetPid(node, &pid) == .success, pid == frame.scope.pid,
              node.element(kAXWindowAttribute) == window else { return nil }
        for _ in 0..<6 {
            guard node != window, !node.sensitive,
                  !["AXOutline", "AXList", "AXTable", "AXBrowser", "AXScrollArea", "AXToolbar"]
                    .contains(node.string(kAXRoleAttribute)) else { return nil }
            var nodes = [node], found: Set<URL> = [], seen = 0
            while let next = nodes.popLast(), seen < 24 {
                seen += 1
                if let url = next.read(kAXURLAttribute) as? URL, url.isFileURL,
                   let path = (url as NSURL).filePathURL { found.insert(path.standardizedFileURL) }
                nodes += (next.read(kAXChildrenAttribute) as? [AXUIElement])?.prefix(12) ?? []
            }
            if !found.isEmpty { return found.count == 1 ? found.first : nil }
            guard let parent = node.element(kAXParentAttribute) else { return nil }
            node = parent
        }
        return nil
    }

    @MainActor func fileMove(window: AXUIElement, passiveOverlayID: UInt32?) -> Result<FileMove, FileMove.Problem> {
        guard let points, points.count == 2,
              let item = finderItem(at: points[0], window: window, passiveOverlayID: passiveOverlayID),
              let folder = finderItem(at: points[1], window: window, passiveOverlayID: passiveOverlayID)
        else { return .failure(.unnamed) }
        return Result { () throws(FileMove.Problem) in
            try FileMove(item: item, named: target, into: folder, called: effect)
        }
    }
}
