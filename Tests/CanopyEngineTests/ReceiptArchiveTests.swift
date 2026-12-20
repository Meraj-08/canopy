import Darwin
import Foundation
import Testing
@testable import CanopyEngine

@MainActor
struct ReceiptArchiveTests {
    private func folder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-Archive-" + UUID().uuidString)
    }

    private func receipt(id: UUID = UUID(), time: Int = 10) -> RunReceipt {
        let events = [Event(run: id, index: 0, phase: .started, detail: "secret source", milliseconds: 0),
                      Event(run: id, index: 1, phase: .complete, detail: "secret output", milliseconds: time)]
        return RunReceipt(Run(id: id, phase: .complete, events: events, actions: 0, observations: 1))
    }

    @Test func absenceDoesNotCreateStorage() throws {
        let dir = folder()
        let archive = ReceiptArchive(directory: dir)
        #expect(try archive.list().isEmpty)
        try archive.clear()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func boundsHistoryAndKeepsRecordsPrivate() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = ReceiptArchive(directory: dir)
        let input = (1...24).map { receipt(time: $0) }
        for item in input { try archive.append(item) }

        let reopened = ReceiptArchive(directory: dir)
        let expected = Array(input.suffix(20).reversed())
        #expect(try reopened.list() == expected)
        try reopened.append(input[5])
        let records = try archive.list()
        #expect(records.first == input[5])
        #expect(records.count == 20)
        #expect(Set(records.map(\.id)).count == 20)

        let file = dir.appendingPathComponent("receipts.json")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("secret") == false)
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(fileMode.map { $0 & 0o077 } == 0)
        try archive.clear()
        #expect(try reopened.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func corruptSnapshotIsPreservedUntilExplicitClear() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = ReceiptArchive(directory: dir)
        let item = receipt()
        try archive.append(item)
        let file = dir.appendingPathComponent("receipts.json")
        let corrupt = Data("invalid history".utf8)
        try corrupt.write(to: file)
        #expect(throws: ReceiptArchive.Failure.corrupt) { try archive.list() }
        #expect(throws: ReceiptArchive.Failure.corrupt) { try archive.append(receipt()) }
        #expect(try Data(contentsOf: file) == corrupt)
        try archive.clear()
        try archive.append(item)
        #expect(try archive.list() == [item])
    }

    enum RecordDamage: CaseIterable {
        case malformed, invalid, truncated
    }

    @Test(arguments: RecordDamage.allCases)
    func damagedLegacySnapshotIsPreservedUntilRestored(_ damage: RecordDamage) throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = ReceiptArchive(directory: dir)
        let older = receipt(time: 10)
        let newer = receipt(time: 20)
        try archive.append(newer)

        let file = dir.appendingPathComponent("receipts.json")
        // The legacy snapshot is indivisible, unlike the current line-oriented ledger.
        struct Snapshot: Encodable {
            let version = 1
            let receipts: [RunReceipt]
        }
        let original = try JSONEncoder().encode(Snapshot(receipts: [newer, older]))
        let damaged: Data
        switch damage {
        case .malformed, .invalid:
            var snapshot = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            var records = try #require(snapshot["receipts"] as? [[String: Any]])
            try #require(records.count == 2)
            if damage == .malformed {
                records[1]["actions"] = "unknown"
            } else {
                records[1]["actions"] = -1
            }
            snapshot["receipts"] = records
            damaged = try JSONSerialization.data(withJSONObject: snapshot)
        case .truncated:
            let id = Data(older.id.uuidString.utf8)
            let range = try #require(original.range(of: id))
            damaged = Data(original.prefix(range.lowerBound + id.count / 2))
        }
        try damaged.write(to: file)

        let reopened = ReceiptArchive(directory: dir)
        let next = receipt(time: 30)
        #expect(throws: ReceiptArchive.Failure.corrupt) { try reopened.list() }
        #expect(try Data(contentsOf: file) == damaged)
        #expect(throws: ReceiptArchive.Failure.corrupt) { try reopened.append(next) }
        #expect(try Data(contentsOf: file) == damaged)

        try original.write(to: file)
        #expect(try reopened.list() == [newer, older])
        try reopened.append(next)
        #expect(try reopened.list() == [next, newer, older])
    }

    @Test(arguments: RecordDamage.allCases)
    func damagedLedgerRecordIsQuarantinedWithoutLosingItsNeighbor(_ damage: RecordDamage) throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = ReceiptArchive(directory: dir)
        let older = receipt(time: 10)
        let newer = receipt(time: 20)
        try archive.append(older)
        try archive.append(newer)
        let file = dir.appendingPathComponent("receipts.json")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        try #require(lines.count == 2)
        var record = try #require(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        var payload = try #require(record["receipt"] as? [String: Any])
        switch damage {
        case .malformed: payload["actions"] = "unknown"
        case .invalid: payload["actions"] = -1
        case .truncated: break
        }
        record["receipt"] = payload
        var broken = try JSONSerialization.data(withJSONObject: record)
        if damage == .truncated { broken.removeLast() }
        try (Data((String(lines[0]) + "\n").utf8) + broken).write(to: file)

        let reopened = ReceiptArchive(directory: dir)
        #expect(try reopened.list() == [newer])
        let quarantine = dir.appendingPathComponent("receipts.quarantine")
        #expect(try Data(contentsOf: quarantine) == broken + Data([0x0A]))
        let next = receipt(time: 30)
        try reopened.append(next)
        #expect(try archive.list() == [next, newer])
    }

    @Test func archiveRejectsSymlinkAndSharedStorage() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = ReceiptArchive(directory: dir)
        try archive.append(receipt())
        let file = dir.appendingPathComponent("receipts.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: ReceiptArchive.Failure.unavailable) { try archive.list() }

        let target = dir.appendingPathComponent("target")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(throws: ReceiptArchive.Failure.unavailable) { try archive.list() }
        #expect(throws: ReceiptArchive.Failure.unavailable) { try archive.append(receipt()) }
        #expect(throws: ReceiptArchive.Failure.unavailable) { try archive.clear() }
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func crossSessionIsolationLockContentionAndUnresolvedPhases() throws {
        let dirA = folder()
        let dirB = folder()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let sessionA = ReceiptArchive(directory: dirA)
        let sessionB = ReceiptArchive(directory: dirB)

        let phases: [Phase] = [.complete, .blocked, .stopped, .uncertain]
        let saved = phases.enumerated().map { idx, phase -> RunReceipt in
            let id = UUID()
            let events = [Event(run: id, index: 0, phase: .started, detail: "start", milliseconds: 0),
                          Event(run: id, index: 1, phase: phase, detail: "end", milliseconds: idx + 1)]
            return RunReceipt(Run(id: id, phase: phase, events: events, actions: 1, observations: 1))
        }
        for item in saved { try sessionA.append(item) }
        #expect(try sessionB.list().isEmpty)

        // Reopen in another instance to verify unresolved (.uncertain) state survives restart.
        let reopenedA = ReceiptArchive(directory: dirA)
        let loaded = try reopenedA.list()
        #expect(loaded.map(\.phase) == [.uncertain, .stopped, .blocked, .complete])

        // Concurrent lock contention returns .busy without losing persisted records.
        let lockPath = dirA.appendingPathComponent(".lock").path
        let fd = Darwin.open(lockPath, O_RDWR)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        defer { _ = flock(fd, LOCK_UN) }
        #expect(throws: ReceiptArchive.Failure.busy) { try reopenedA.append(receipt()) }
        #expect(try sessionA.list() == loaded)
    }
}
