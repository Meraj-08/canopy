import Darwin
import Foundation
import Testing
@testable import CanopyDesktop

@MainActor
struct RoutineLibraryTests {
    private typealias Failure = RoutineLibrary.Failure
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var snapshot: URL { root.appendingPathComponent("routines.json") }
    private var library: RoutineLibrary { RoutineLibrary(directory: root) }
    private func cleanup() { try? FileManager.default.removeItem(at: root) }

    @Test func persistsExactSourceAcrossInstancesAndDeletesByID() throws {
        defer { cleanup() }
        let a = library
        let b = library
        #expect(try a.list().isEmpty)
        let one = try a.save(name: "  यात्रा  ", source: "कैलकुलेटर खोलो\nInspect it")
        let two = try b.save(name: "Train", source: "Find trains from Bengaluru to Mysore\nSave result to TextEdit")
        #expect(one.name == "यात्रा")
        #expect(try library.list() == [two, one])
        try a.remove(id: one.id)
        #expect(try b.list() == [two])
        #expect(throws: Failure.missing) { try b.remove(id: one.id) }
        try a.remove(id: two.id)
        #expect(try library.list().isEmpty)
    }

    @Test func duplicateNameAndInvalidCommandsLeaveSnapshotUntouched() throws {
        defer { cleanup() }
        try library.save(name: "Morning", source: "Open Calculator")
        let original = try Data(contentsOf: snapshot)
        #expect(throws: Failure.duplicate) {
            try library.save(name: " morning ", source: "Open TextEdit")
        }
        for name in ["", "  ", "First\nSecond", "bad\u{202E}", String(repeating: "a", count: 61)] {
            #expect(throws: Failure.invalidName) { try library.save(name: name, source: "Open Calculator") }
        }
        for command in ["Move it left", "Save result to TextEdit", "Open Calculator\nDelete everything"] {
            #expect(throws: WorkflowPlan.Failure.self) { try library.save(name: "New", source: command) }
        }
        #expect(throws: Failure.tooLong) {
            try library.save(name: "Big", source: "Draft in TextEdit: " + String(repeating: "a", count: 8192))
        }
        #expect(try Data(contentsOf: snapshot) == original)
    }

    @Test func corruptOrUnknownStorageIsPreserved() throws {
        defer { cleanup() }
        try library.save(name: "Check", source: "Open Calculator")
        for bytes in [Data(), Data("{".utf8), Data(#"{"version":2,"routines":[]}"#.utf8),
                      Data(repeating: 0, count: 1_048_577)] {
            try bytes.write(to: snapshot)
            #expect(throws: Failure.corrupt) { try library.list() }
            #expect(throws: Failure.corrupt) { try library.save(name: "Valid", source: "Open Calculator") }
            #expect(try Data(contentsOf: snapshot) == bytes)
        }
    }

    @Test func revalidatesCommandsAndIDsWhenOpening() throws {
        defer { cleanup() }
        let item = try library.save(name: "Test", source: "Open Calculator")
        var record = ["name": item.name, "source": item.source, "id": item.id.uuidString]
        let duplicate = record
        record["name"] = "Changed"
        try JSONSerialization.data(withJSONObject: ["version": 1, "routines": [record, duplicate]]).write(to: snapshot)
        #expect(throws: Failure.corrupt) { try library.list() }
        record["source"] = "Move it left"
        try JSONSerialization.data(withJSONObject: ["version": 1, "routines": [record]]).write(to: snapshot)
        #expect(throws: Failure.corrupt) { try library.remove(id: item.id) }
    }

    @Test func privateFilesAndRefusalOfSymlinks() throws {
        defer { cleanup() }
        try library.save(name: "../local", source: "Open Calculator")
        let files = FileManager.default
        #expect(try files.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int == 0o700)
        #expect(try files.attributesOfItem(atPath: snapshot.path)[.posixPermissions] as? Int == 0o600)
        let other = root.appendingPathComponent("other.json")
        try files.moveItem(at: snapshot, to: other)
        let original = try Data(contentsOf: other)
        try files.createSymbolicLink(at: snapshot, withDestinationURL: other)
        #expect(throws: Failure.unavailable) { try library.save(name: "New", source: "Open Calculator") }
        #expect(try Data(contentsOf: other) == original)
    }

    @Test func refusesConcurrentWriterWithoutBlockingUI() throws {
        defer { cleanup() }
        _ = try library.list()
        let fd = Darwin.open(root.appendingPathComponent(".lock").path, O_RDWR)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: Failure.busy) { try library.save(name: "New", source: "Open Calculator") }
    }
}
