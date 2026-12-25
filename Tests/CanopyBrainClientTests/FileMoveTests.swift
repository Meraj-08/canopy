import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("A reviewed file drag moves one item and nothing else")
struct FileMoveTests {
    /// A disposable home folder. No test touches the real one or Finder.
    private final class Home {
        let url: URL
        var path: String { url.path }

        init() throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "canopy-move-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard let real = realpath(root.path, nil) else { throw CocoaError(.fileNoSuchFile) }
            defer { free(real) }
            url = URL(filePath: String(cString: real), directoryHint: .isDirectory)
            for folder in ["Work/Archive", "Work/Old", "Library/Notes", "Work/Tool.app/Contents", "Desktop"] {
                try FileManager.default.createDirectory(at: url.appending(path: folder), withIntermediateDirectories: true)
            }
            try Data("report".utf8).write(to: file("Work/report.pdf"))
        }

        deinit { try? FileManager.default.removeItem(at: url) }

        func file(_ path: String) -> URL { url.appending(path: path, directoryHint: .notDirectory) }

        func move(_ item: String, _ folder: String, named: String? = nil, called: String? = nil) throws(FileMove.Problem) -> FileMove {
            try FileMove(item: file(item), named: named ?? file(item).lastPathComponent, into: file(folder),
                         called: called ?? file(folder).lastPathComponent, home: path)
        }

        func problem(_ item: String, _ folder: String, named: String? = nil, called: String? = nil) -> FileMove.Problem? {
            do throws(FileMove.Problem) { _ = try move(item, folder, named: named, called: called) } catch { return error }
            return nil
        }
    }

    @Test func movesOnceAndReadsItBack() throws {
        let home = try Home()
        let move = try home.move("Work/report.pdf", "Work/Archive", named: "report")
        #expect(move.current && !move.verified)
        #expect(move.detail.contains("report.pdf") && move.detail.contains("Archive"))
        try move.perform()
        #expect(move.verified && !move.current)
        #expect(try String(contentsOf: home.file("Work/Archive/report.pdf"), encoding: .utf8) == "report")
        #expect(throws: FileMove.Problem.changed) { try move.perform() }
        // A whole folder moves with what is in it.
        let folder = try home.move("Work/Archive", "Work/Old")
        try folder.perform()
        #expect(folder.verified)
        #expect(FileManager.default.fileExists(atPath: home.file("Work/Old/Archive/report.pdf").path))
    }

    @Test func neverOverwrites() throws {
        let home = try Home()
        let move = try home.move("Work/report.pdf", "Work/Archive")
        // The name is taken after the review, just before the move.
        try Data("newer".utf8).write(to: home.file("Work/Archive/report.pdf"))
        #expect(throws: FileMove.Problem.changed) { try move.perform() }
        #expect(!move.verified)
        #expect(home.problem("Work/report.pdf", "Work/Archive") == .taken)
        #expect(try String(contentsOf: home.file("Work/Archive/report.pdf"), encoding: .utf8) == "newer")
        #expect(try String(contentsOf: home.file("Work/report.pdf"), encoding: .utf8) == "report")
    }

    @Test func aReplacedFileOrFolderEndsTheMove() throws {
        let home = try Home()
        let file = try home.move("Work/report.pdf", "Work/Archive")
        // Keep the first file alive, so its number cannot be reused.
        try FileManager.default.moveItem(at: home.file("Work/report.pdf"), to: home.file("Work/first.pdf"))
        try Data("another".utf8).write(to: home.file("Work/report.pdf"))
        #expect(!file.current)
        #expect(throws: FileMove.Problem.changed) { try file.perform() }

        let folder = try home.move("Work/report.pdf", "Work/Archive")
        try FileManager.default.moveItem(at: home.file("Work/Archive"), to: home.file("Work/Moved"))
        try FileManager.default.createSymbolicLink(at: home.file("Work/Archive"), withDestinationURL: home.file("Library"))
        #expect(throws: FileMove.Problem.changed) { try folder.perform() }
        #expect(FileManager.default.fileExists(atPath: home.file("Work/report.pdf").path))
    }

    @Test func refusesEverythingElseBeforeAsking() throws {
        let home = try Home()
        try FileManager.default.createSymbolicLink(at: home.file("Work/Link"), withDestinationURL: home.file("Work/Old"))
        try Data().write(to: home.file("Work/Tool.app/Contents/Info.plist"))
        try Data().write(to: home.file("Work/.hidden"))
        #expect(home.problem("Work/report.pdf", "Work/Archive", named: "notes.pdf") == .unnamed)
        #expect(home.problem("Work/report.pdf", "Work/Archive", called: "Old") == .unnamed)
        #expect(home.problem("Work/report.pdf", "Work") == .sameFolder)
        #expect(home.problem("Work/Archive", "Work/Archive") == .intoItself)
        #expect(home.problem("Work", "Work/Archive") == .protected)
        #expect(home.problem("Desktop", "Work") == .protected)
        #expect(home.problem("Work/report.pdf", "Library/Notes") == .protected)
        #expect(home.problem("Work/.hidden", "Work/Archive") == .protected)
        #expect(home.problem("Work/report.pdf", "Work/Tool.app", named: "report.pdf", called: "Tool") == .unsupported)
        #expect(home.problem("Work/Tool.app/Contents/Info.plist", "Work/Archive") == .unsupported)
        #expect(home.problem("Work/report.pdf", "Work/Tool.app/Contents") == .unsupported)
        #expect(home.problem("Work/report.pdf", "Work/Link") == .unsupported)
        #expect(home.problem("Work/missing.pdf", "Work/Archive") == .changed)
        #expect(throws: FileMove.Problem.outsideHome) {
            try FileMove(item: URL(filePath: "/usr/share"), named: "share", into: home.file("Work"), called: "Work", home: "/none")
        }
        #expect(FileManager.default.fileExists(atPath: home.file("Work/report.pdf").path))
    }

    @Test func onlyAFinderDragWithPlainNamesIsAFileMove() throws {
        let gestures = ReviewedGestureTests()
        #expect(try gestures.preview("report.pdf", "Archive", app: "com.apple.finder", end: 300)?.operation == .file)
        #expect(try gestures.preview("Icon Size", "75", app: "com.apple.finder", end: 300)?.operation == .slider)
        #expect(try gestures.preview("report.pdf", "Archive", app: "com.apple.TextEdit", end: 300)?.operation == nil)
        #expect(try gestures.preview("report.pdf", "../Archive", app: "com.apple.finder", end: 300)?.operation == nil)
        #expect(try gestures.preview("report.pdf", ".Trash", app: "com.apple.finder", end: 300)?.operation == nil)
    }
}
