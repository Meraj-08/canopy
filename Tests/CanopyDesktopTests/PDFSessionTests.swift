import Foundation
import PDFKit
import Testing
@testable import CanopyDesktop

@MainActor
struct PDFSessionTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func location(_ session: PDFSession, root: URL) throws -> URL {
        let name = try #require(session.filename)
        return root.appendingPathComponent("Canopy/Exports").appendingPathComponent(name)
    }

    @Test func privateBilingualSelectablePDF() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PDFSession(support: root)
        try await session.prepare(text: "Travel report\nभारत की रेल यात्रा\nMysore")
        let url = try location(session, root: root)
        let pdf = try #require(PDFDocument(url: url))
        #expect(url.pathExtension == "pdf")
        #expect(pdf.pageCount == 1)
        let text = try #require(pdf.string)
        #expect(text.contains("Travel report"))
        #expect(text.contains("भारत"))
        #expect(text.contains("Mysore"))
        #expect(!session.evidence.contains("Mysore"))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        #expect(try await session.verified() == false)
        await #expect(throws: PDFExportError.repeated) { try await session.prepare(text: "New") }
    }

    @Test func everyLineSurvivesPagination() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PDFSession(support: root)
        let lines = (1000...1100).map { "Line-\($0)" }
        try await session.prepare(text: lines.joined(separator: "\r\n"))
        let url = try location(session, root: root)
        let pdf = try #require(PDFDocument(url: url))
        #expect(pdf.pageCount > 1)
        let text = try #require(pdf.string)
        for line in lines {
            #expect(text.components(separatedBy: line).count == 2)
        }
        let second = PDFSession(support: root)
        try await second.prepare(text: "Different content")
        #expect(second.filename != session.filename)
        #expect(PDFDocument(url: url)?.string == text)
    }

    @Test func invalidInputsLeaveNoFile() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PDFSession(support: root)
        for text in ["", " \t\n ", "a\0b", String(repeating: "é", count: 32_769)] {
            await #expect(throws: PDFExportError.invalid) { try await session.prepare(text: text) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func rejectsDirectorySymlinksAndIdenticalFileReplacement() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PDFSession(support: root)
        let app = root.appendingPathComponent("Canopy")
        try FileManager.default.createSymbolicLink(at: app, withDestinationURL: root)
        await #expect(throws: PDFExportError.storage) { try await session.prepare(text: "Example") }
        try FileManager.default.removeItem(at: app)
        try await session.prepare(text: "Example")
        let file = try location(session, root: root)
        try Data(contentsOf: file).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        await #expect(throws: PDFExportError.changed) { _ = try await session.verified() }
    }

    @Test func cancellationPreventsCreation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PDFSession(support: root)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await session.prepare(text: "Cancelled")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(session.filename == nil)
    }
}
