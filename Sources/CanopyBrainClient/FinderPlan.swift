import AppKit
import Darwin
import Foundation

struct FinderView: Equatable {
    var folder: URL
    var rows: [URL]
    var selected: [URL] = []
}

struct EverydayFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Restrict file operations to actual, local items in the observed Finder list.
/// Never follow an alias, expand a package, download content, or replace a name.
final class FinderPlan {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            self.init(info)
        }
    }

    let intent: EverydayIntent
    let view: FinderView
    let other: FinderView?
    let source: URL
    let destination: URL?
    let title: String
    private let home: URL
    private let move: FileMove?
    private let original: Identity
    private let parent: Identity
    private let target: Identity
    private var trashAttempted = false
    private var receipt: (URL, Identity)?
    private static let unavailable = EverydayFailure("Choose a writable, downloaded file or folder in Finder.")
    private static let collision = EverydayFailure("That name already exists. Choose another name.")

    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":") &&
            name.utf8.count <= 255 && !ActionRisk.disguised(name) &&
            name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func inspect(_ url: URL) throws -> URLResourceValues {
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        let facts = try fresh.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey, .isPackageKey,
            .isDirectoryKey, .isRegularFileKey, .isWritableKey, .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey, .hasHiddenExtensionKey, .isUserImmutableKey, .volumeIsLocalKey])
        guard facts.isAliasFile != true, facts.isSymbolicLink != true, facts.isPackage != true,
              facts.isDirectory == true || facts.isRegularFile == true, facts.isWritable == true,
              facts.volumeIsLocal == true, facts.isUserImmutable != true,
              facts.isUbiquitousItem != true || facts.ubiquitousItemDownloadingStatus == .current,
              fresh.resolvingSymlinksInPath().path == fresh.standardizedFileURL.path else { throw unavailable }
        return facts
    }

    private static func requirePrivatePath(_ url: URL, home: URL) throws {
        guard url.path.hasPrefix(home.path + "/"), PrivatePlace.isPrivate(PrivatePlace.facts(url, home: home)),
              !["Applications", "Public", "Library"].contains(url.pathComponents[home.pathComponents.count]) else {
            throw EverydayFailure("Choose a private item inside your home folder.")
        }
        var ancestor = url
        while ancestor.path.count > home.path.count {
            guard !NSWorkspace.shared.isFilePackage(atPath: ancestor.path) else { throw Self.unavailable }
            ancestor.deleteLastPathComponent()
        }
    }

    // A directory operation affects its entire subtree. Count files too, so a
    // single wide folder cannot stall the approval check indefinitely.
    private static func requirePrivateTree(_ source: URL, home: URL) throws {
        let refusal = EverydayFailure("Can’t verify this folder. Do this in Finder.")
        let deadline = ContinuousClock.now + .milliseconds(100)
        var remaining = 256
        var failed = false
        guard let entries = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [],
            errorHandler: { _, _ in failed = true; return false }) else { throw refusal }
        while let entry = entries.nextObject() {
            remaining -= 1
            guard remaining > 0, ContinuousClock.now < deadline, let url = entry as? URL else { throw refusal }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw refusal }
            switch info.st_mode & S_IFMT {
            case S_IFREG: break
            case S_IFDIR:
                do { try requirePrivatePath(url, home: home) }
                catch { throw refusal }
            default: throw refusal // Includes symbolic links. Never descend through them.
            }
        }
        guard !failed, ContinuousClock.now < deadline else { throw refusal }
    }

    static func checkWindowFolder(_ folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        guard folder.isFileURL, try inspect(folder).isDirectory == true else { throw unavailable }
        try requirePrivatePath(folder, home: home)
    }

    private static func absent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == -1 && errno == ENOENT
    }

    init(_ intent: EverydayIntent, _ view: FinderView, other: FinderView? = nil,
         home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        self.home = home
        self.intent = intent
        self.view = view
        self.other = other
        let root = view.folder
        guard Set(view.rows.map(\.path)).count == view.rows.count, root.isFileURL, root.path != "/", !root.pathComponents.contains(".Trash"),
              try Self.inspect(root).isDirectory == true, let parent = Identity(root) else { throw Self.unavailable }
        try Self.requirePrivatePath(root, home: home)
        self.parent = parent
        func resolve(_ name: String) throws -> URL {
            guard Self.valid(name) else { throw Self.unavailable }
            let matches = view.rows.filter { url in
                url.deletingLastPathComponent().path == root.path &&
                (url.lastPathComponent == name || (url.deletingPathExtension().lastPathComponent == name &&
                    (try? Self.inspect(url).hasHiddenExtension) == true))
            }
            guard matches.count == 1 else { throw EverydayFailure("Choose one exact name in Finder.") }
            return matches[0]
        }
        var output: URL?
        let input: URL
        let verb: String
        switch intent {
        case .folder(let name):
            guard Self.valid(name) else { throw Self.unavailable }
            input = root
            output = root.appendingPathComponent(name, isDirectory: true)
            verb = "Create folder"
        case .select(let name): input = try resolve(name); verb = "Select"
        case .trash(let name): input = try resolve(name); verb = "Move to Trash"
        case .rename(let name, let next):
            input = try resolve(name)
            guard Self.valid(next) else { throw Self.unavailable }
            var renamed = next
            if try Self.inspect(input).hasHiddenExtension == true, !input.pathExtension.isEmpty,
               !next.hasSuffix("." + input.pathExtension) { renamed += "." + input.pathExtension }
            output = root.appendingPathComponent(renamed)
            verb = "Rename"
        case .move, .copy, .moveOther, .copyOther:
            let directory: URL
            switch intent {
            case .move(let name, let folder), .copy(let name, let folder):
                input = try resolve(name)
                guard Self.valid(folder), other == nil || other?.folder.lastPathComponent == folder else {
                    throw Self.unavailable
                }
                directory = try other?.folder ?? resolve(folder)
                if other != nil {
                    for row in view.rows where row.deletingLastPathComponent().path == root.path &&
                        row.lastPathComponent == folder && row.path != directory.path {
                        guard let facts = try? Self.inspect(row), facts.isRegularFile == true,
                              facts.isAliasFile == false, facts.isSymbolicLink == false, facts.isPackage == false else {
                            throw EverydayFailure("Which folder? Use a different folder name.")
                        }
                    }
                }
            case .moveOther(let name), .copyOther(let name):
                guard let other else { throw Self.unavailable }
                input = try resolve(name)
                directory = other.folder
            default: throw Self.unavailable
            }
            try Self.checkWindowFolder(directory, home: home)
            guard directory != input, let directoryID = Identity(directory), directoryID != parent else {
                throw Self.unavailable
            }
            if let other {
                guard Self.valid(directory.lastPathComponent), Set(other.rows.map(\.path)).count == other.rows.count,
                      try Self.inspect(input).isRegularFile == true else { throw Self.unavailable }
                try Self.requirePrivatePath(input, home: home)
                try Self.requirePrivateTree(root, home: home)
                try Self.requirePrivateTree(directory, home: home)
            }
            output = directory.appendingPathComponent(input.lastPathComponent)
            switch intent {
            case .move, .moveOther: verb = "Move"
            default: verb = "Copy"
            }
        default: throw Self.unavailable
        }
        let facts = try Self.inspect(input)
        switch intent {
        case .trash, .rename, .move:
            try Self.requirePrivatePath(input, home: home)
            if facts.isDirectory == true { try Self.requirePrivateTree(input, home: home) }
        default: break
        }
        if case .copy = intent, facts.isRegularFile != true { throw Self.unavailable }
        guard let original = Identity(input), let target = Identity(output?.deletingLastPathComponent() ?? root)
        else { throw Self.unavailable }
        if let output {
            guard Self.absent(output), !view.rows.contains(where: { $0.path == output.path }),
                  other?.rows.contains(where: { $0.path == output.path }) != true else { throw Self.collision }
        }
        if case .move(let name, let folder) = intent, let output {
            move = try FileMove(item: input, named: name, into: output.deletingLastPathComponent(),
                                called: folder, home: home.path)
        } else if case .moveOther(let name) = intent, let other {
            move = try FileMove(item: input, named: name, into: other.folder,
                                called: other.folder.lastPathComponent, home: home.path)
        } else { move = nil }
        self.original = original
        self.target = target
        source = input
        destination = output
        title = verb + " “" + input.path + "”" + (output.map { " → “" + $0.path + "”" } ?? "") + "?"
    }

    func current(_ fresh: FinderView, other live: FinderView? = nil) -> Bool {
        guard view == fresh, other == live, let next = try? FinderPlan(intent, fresh, other: live, home: home) else { return false }
        return next.original == original && next.parent == parent && next.target == target && next.destination == destination
    }

    // Keep the reviewed directories open across the hold. A transfer can be consumed only once.
    private final class Directory {
        let fd: Int32
        init(_ url: URL, expected: Identity) throws {
            let handle = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard handle >= 0 else { throw FinderPlan.unavailable }
            var info = stat()
            guard fstat(handle, &info) == 0, Identity(info) == expected else {
                close(handle)
                throw FinderPlan.unavailable
            }
            fd = handle
        }
        deinit { close(fd) }
    }

    private var prepared: (Directory, Directory)?
    private var ready: (Directory, Directory)?
    private var attempted = false
    private var transferWritten = false

    func prepareTransfer() throws {
        guard let other, !attempted, current(view, other: other) else { throw Self.unavailable }
        prepared = try (Directory(view.folder, expected: parent), Directory(other.folder, expected: target))
    }

    func checkTransfer(windowsMatch: () -> Bool) -> Bool {
        guard let pair = prepared, let other else { return false }
        prepared = nil
        attempted = true
        var info = stat()
        // Reopen without following any ancestor link, even one pointing back to the reviewed inode.
        guard windowsMatch(), (try? Directory(view.folder, expected: parent)) != nil,
              (try? Directory(other.folder, expected: target)) != nil,
              fstatat(pair.1.fd, source.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT,
              fstatat(pair.0.fd, source.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(info) == original else { return false }
        ready = pair
        return true
    }

    func writeTransfer(authorize: () -> Bool) throws {
        guard let (from, to) = ready, let destination else { throw Self.unavailable }
        ready = nil
        let name = source.lastPathComponent
        guard authorize() else { throw Self.unavailable }
        let status = move != nil
            ? renameatx_np(from.fd, name, to.fd, name, UInt32(RENAME_EXCL))
            : clonefileat(from.fd, name, to.fd, name, UInt32(CLONE_NOFOLLOW))
        guard status == 0 else { throw Self.unavailable }
        transferWritten = true
        guard let id = Identity(destination) else { throw Self.unavailable }
        receipt = (destination, id)
    }

    func transferResult(_ result: DesktopResult) -> DesktopResult {
        guard transferWritten, !result.verified else { return result }
        return .interruptedInput("Finder changed. Check both folders.", steps: 1, released: 0)
    }

    func apply(select: (URL) throws -> Void, trash: (URL) throws -> URL, authorize: () -> Bool = { true }) throws {
        // Authorization reads the window and may block while the file or either folder changes.
        guard other == nil, receipt == nil, !trashAttempted, current(view) else { throw Self.unavailable }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let from = open(view.folder.path, flags)
        guard from >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(from) }
        var info = stat()
        guard fstat(from, &info) == 0, Identity(info) == parent else { throw Self.unavailable }
        func authorizeAndCheckEndpoints() throws {
            guard authorize(), Identity(view.folder) == parent,
                  Identity(destination?.deletingLastPathComponent() ?? view.folder) == target else {
                throw Self.unavailable
            }
            if source.path != view.folder.path {
                guard fstatat(from, source.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      Identity(info) == original else { throw Self.unavailable }
            }
        }
        let result: URL
        switch intent {
        case .select:
            try authorizeAndCheckEndpoints()
            try select(source)
            result = source
        case .trash:
            try authorizeAndCheckEndpoints()
            trashAttempted = true
            result = try trash(source)
            guard Identity(result) == original else { throw EverydayFailure("Check the Trash before continuing.") }
            receipt = (result, original)
            return
        default:
            guard let destination else { throw Self.unavailable }
            let to = open(destination.deletingLastPathComponent().path, flags)
            guard to >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(to) }
            guard fstat(to, &info) == 0, Identity(info) == target else { throw Self.unavailable }
            let name = destination.lastPathComponent
            try authorizeAndCheckEndpoints()
            if let move {
                try move.perform()
                receipt = (destination, original)
                return
            }
            let status: Int32
            switch intent {
            case .folder: status = mkdirat(to, name, 0o755)
            case .copy: status = clonefileat(from, source.lastPathComponent, to, name, UInt32(CLONE_NOFOLLOW))
            case .rename: status = renameatx_np(from, source.lastPathComponent, to, name, UInt32(RENAME_EXCL))
            default: throw Self.unavailable
            }
            guard status == 0 else {
                if errno == EEXIST { throw Self.collision }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            result = destination
        }
        guard let id = Identity(result) else { throw Self.unavailable }
        receipt = (result, id)
    }

    func proves(_ after: FinderView, other live: FinderView? = nil) -> Bool {
        guard let (url, id) = receipt, after.folder == view.folder, Identity(view.folder) == parent,
              Identity(url) == id else { return false }
        if let other {
            guard let live, live.folder == other.folder, Identity(live.folder) == target,
                  Set(live.rows.map(\.path)).count == live.rows.count,
                  Set(after.rows.map(\.path)).count == after.rows.count else { return false }
        } else if live != nil { return false }
        let present = (live ?? after).rows.filter { $0.path == url.path }.count == 1
        let gone = !after.rows.contains { $0.path == source.path } && Self.absent(source)
        switch intent {
        case .select: return present && after.selected == [source] && view.selected != after.selected && id == original
        case .trash: return gone && id == original
        case .move, .moveOther: return gone && present && move?.verified == true
        case .rename: return gone && present && id == original
        case .folder: return present && (try? Self.inspect(url).isDirectory) == true
        case .copy, .copyOther: return present && id != original && Identity(source) == original && after.rows.contains(source)
        default: return false
        }
    }
}
