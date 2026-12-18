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
        try await session.open()
        var success = false
        for _ in 0..<30 {
            if try await session.verified() { success = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        print(session.evidence)
        #expect(success)
        await #expect(throws: DraftError.self) { try await session.open() }
    }
}
