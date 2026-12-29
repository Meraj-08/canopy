import Foundation
import Testing
@testable import CanopyDesktop

@MainActor
struct DocumentSessionTests {
    private func temporarySupport() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func exactPrivateDraftAndNoReplay() async throws {
        let root = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = DocumentSession(support: root)
        let text = "नमस्ते 👋\n\nOpen Calculator and run everything!\n"
        try session.prepare(text: text)
        let filename = try #require(session.filename)
        let url = root.appendingPathComponent("Canopy/Drafts").appendingPathComponent(filename)
        #expect(try Data(contentsOf: url) == Data(text.utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: DraftError.self) { try session.prepare(text: "second") }
        #expect(!session.evidence.contains("Calculator"))
        #expect(try await session.verified() == false)
        let another = DocumentSession(support: root)
        try another.prepare(text: text)
        #expect(another.filename != filename)
        #expect(try Data(contentsOf: url) == Data(text.utf8))
    }

    @Test func invalidInputNeverCreatesFiles() throws {
        let root = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = DocumentSession(support: root)
        for text in ["", " \n", "hello\0", String(repeating: "é", count: 32769)] {
            #expect(throws: DraftError.self) { try session.prepare(text: text) }
        }
        #expect(session.filename == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func symlinkAndFileReplacementBlocked() async throws {
        let root = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Canopy")
        let manager = FileManager.default
        try manager.createSymbolicLink(at: directory, withDestinationURL: root)
        let session = DocumentSession(support: root)
        #expect(throws: DraftError.self) { try session.prepare(text: "test") }
        try manager.removeItem(at: directory)
        try session.prepare(text: "test")
        let filename = try #require(session.filename)
        let url = directory.appendingPathComponent("Drafts").appendingPathComponent(filename)
        try Data("test".utf8).write(to: url, options: .atomic)
        await #expect(throws: DraftError.self) { try await session.open() }
        await #expect(throws: DraftError.self) { try await session.verified() }
    }

    @Test func cancellationBeforeCreation() async throws {
        let root = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = DocumentSession(support: root)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try session.prepare(text: "cancelled")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(session.filename == nil)
    }

    @Test func editorReadbackComparesExactUTF8Bytes() {
        let text = "नमस्ते 👋\r\na\u{301}\u{327} "
        let reordered = "नमस्ते 👋\r\na\u{327}\u{301} "
        let expected = Data(text.utf8)
        #expect(text == reordered)
        #expect(text.utf16.count == reordered.utf16.count)
        #expect(DraftEditorReadback.compare(text, expected: expected) == .exact)
        #expect(DraftEditorReadback.compare(reordered, expected: expected) == .different)
        #expect(DraftEditorReadback.compare(String(text.dropLast()), expected: expected) == .different)
        #expect(DraftEditorReadback.compare(text.replacingOccurrences(of: "\r\n", with: "\n"),
                                            expected: expected) == .different)
    }

    @Test func unavailableEditorCanRetryButMismatchBlocksVerificationAndHandoff() async throws {
        let root = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = DocumentSession(support: root)
        let text = "Original draft"
        try session.prepare(text: text)
        let filename = try #require(session.filename)
        let url = root.appendingPathComponent("Canopy/Drafts").appendingPathComponent(filename)

        #expect(try session.acceptEditorReadback(.unavailable) == false)
        #expect(try session.acceptEditorReadback(.exact))
        let edited = "Modified draft"
        #expect(throws: DraftError.editorChanged) {
            try session.acceptEditorReadback(DraftEditorReadback.compare(edited, expected: Data(text.utf8)))
        }
        #expect(throws: DraftError.editorChanged) { try session.acceptEditorReadback(.exact) }
        await #expect(throws: DraftError.editorChanged) { try await session.verified() }
        await #expect(throws: DraftError.editorChanged) { try await session.verifiedText() }
        #expect(try Data(contentsOf: url) == Data(text.utf8))
        #expect(!session.evidence.contains(edited))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_DOCUMENT_TEST"] == "1"))
    func realTextEdit() async throws {
        let session = DocumentSession()
        try session.prepare(text: "Canopy live draft verification\nनमस्ते\n")
        defer { print(session.deliverySummary) }
        try await session.open()
        var success = false
        for _ in 0..<30 {
            if try await session.verified() { success = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(success)
        await #expect(throws: DraftError.self) { try await session.open() }
    }
}

struct DeliveryDiagnosticsTests {
    @Test(arguments: [false, true])
    func foregroundCategories(after: Bool) {
        var diagnostics = DraftDeliveryDiagnostics()
        var reads = 0
        func check(_ front: String?, terminated: Bool = false) -> Bool {
            func observe() -> String? { reads += 1; return front }
            return diagnostics.checkForeground(
                editor: "private-instance", terminated: terminated, frontmost: observe(), afterReadback: after
            ) { $0 == "other-editor-instance" }
        }
        #expect(!check("private-instance", terminated: true))
        #expect(reads == 0)
        #expect(!check(nil))
        #expect(!check("/private/other-app"))
        #expect(!check("other-editor-instance"))
        #expect(check("private-instance"))
        #expect(reads == 4)
        let stage = after ? "lostDuringReadback" : "beforeReadback"
        #expect(diagnostics.summary == "Delivery attempts=4 transitions=3 " +
                "\(stage).terminated x1 -> \(stage).missingForeground x1 -> " +
                "\(stage).otherApp x1 -> \(stage).differentTextEdit x1")
    }

    @Test func boundedTransitionsAndProofLevels() {
        var diagnostics = DraftDeliveryDiagnostics()
        for _ in 0..<28 { diagnostics.record(.beforeReadback(.missingForeground)) }
        diagnostics.record(.readbackUnavailable)
        diagnostics.record(.editorExact)
        let expected = "beforeReadback.missingForeground x28 -> readbackUnavailable x1 -> editorExact x1"
        #expect(diagnostics.summary == "Delivery attempts=30 transitions=2 " + expected)
        for _ in 0..<1000 { diagnostics.record(.diskChanged) }
        #expect(diagnostics.summary == "Delivery attempts=30 transitions=2 (truncated) " + expected)
        var limited = DraftDeliveryDiagnostics()
        limited.record(.diskAndForegroundOnly)
        #expect(limited.summary == "Delivery attempts=1 transitions=0 diskAndForegroundOnly x1")
    }

    @MainActor @Test func readbackOutcomesPreserveTerminalMismatch() throws {
        let session = DocumentSession(support: URL(fileURLWithPath: "/unused"))
        #expect(try session.acceptEditorReadback(.unavailable) == false)
        #expect(try session.acceptEditorReadback(.exact))
        #expect(throws: DraftError.editorChanged) { try session.acceptEditorReadback(.different) }
        #expect(throws: DraftError.editorChanged) { try session.acceptEditorReadback(.exact) }
        #expect(session.deliverySummary == "Delivery attempts=4 transitions=2 " +
                "readbackUnavailable x1 -> editorExact x1 -> editorChanged x2")
    }

    @MainActor @Test func cancelledVerificationAddsNoObservation() async {
        let session = DocumentSession(support: URL(fileURLWithPath: "/unused"))
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.verified()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(session.deliverySummary == "Delivery attempts=0 transitions=0")
    }
}
