import AppKit
import ApplicationServices
import Darwin
import CoreText
import PDFKit

enum PDFExportError: LocalizedError {
    case invalid, repeated, changed, storage, delivery, layout

    var errorDescription: String? {
        switch self {
        case .layout: "Cannot render this text in a PDF of up to 128 pages."
        case .invalid: "Enter a nonempty PDF source of at most 64 KiB."
        case .repeated: "This export session has already advanced. Inspect the existing export."
        case .changed: "The original export changed or is missing. No further action taken."
        case .storage: "Cannot create a private file in Canopy’s Exports folder."
        case .delivery: "The export was saved, but Preview did not confirm delivery."
        }
    }
}

/// A single, user-approved export. Only verification may be retried.
@MainActor
public final class PDFSession {
    private struct Export {
        let url: URL
        let bytes: Data
        let device: dev_t
        let inode: ino_t
        let pages: Int

        func matches(checkPDF: Bool = false) -> Bool {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size == bytes.count else { return false }
            guard info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                  let actual = try? file.read(upToCount: bytes.count + 1), actual == bytes else { return false }
            guard checkPDF else { return true }
            guard let pdf = PDFDocument(data: actual), !pdf.isLocked, pdf.pageCount == pages else { return false }
            return (0..<pages).allSatisfy { pdf.page(at: $0) != nil }
        }
    }

    private let support: URL?
    private var export: Export?
    private var attempted = false
    private var editor: NSRunningApplication?
    private var requireWindow = false
    public var filename: String? { export?.url.lastPathComponent }
    public private(set) var evidence = "No export prepared."

    public init() {
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    init(support: URL) { self.support = support }

    private var rendering = false

    public func prepare(text: String) async throws {
        try Task.checkCancellation()
        guard export == nil, !rendering else { throw PDFExportError.repeated }
        rendering = true
        defer { rendering = false }
        guard text.utf8.count <= 65536, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PDFExportError.invalid }
        guard let support else { throw PDFExportError.storage }
        // Pin each directory before descending so a substituted symlink cannot redirect writes.
        let base = Darwin.open(support.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        guard base >= 0 else { throw PDFExportError.storage }
        defer { Darwin.close(base) }
        let app = try Self.directory("Canopy", under: base)
        defer { Darwin.close(app) }
        let folder = try Self.directory("Exports", under: app)
        defer { Darwin.close(folder) }

        let (bytes, pages) = try await Self.render(text)
        let name = "Canopy-\(UUID().uuidString).pdf"
        let url = support.appendingPathComponent("Canopy/Exports").appendingPathComponent(name)
        try Task.checkCancellation()
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDFExportError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw PDFExportError.storage }
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch {
            // Remove only our own incomplete file, never another file under a reused name.
            var current = stat()
            if fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
               current.st_dev == info.st_dev, current.st_ino == info.st_ino {
                unlinkat(folder, name, 0)
            }
            throw PDFExportError.storage
        }
        let saved = Export(url: url, bytes: bytes, device: info.st_dev, inode: info.st_ino, pages: pages)
        export = saved
        guard saved.matches(checkPDF: true) else { throw PDFExportError.changed }
        evidence = "Verified \(name) on disk · \(pages) page(s). Preview has not been requested."
    }

    // Core Text offsets refer to UTF-16 code units. Carry the visible range
    // forward unchanged to avoid splitting combining marks at page boundaries.
    nonisolated private static func render(_ text: String) async throws -> (Data, Int) {
        let content = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        paragraph.paragraphSpacing = 6
        let source = NSAttributedString(string: content, attributes: [
            .font: NSFont(name: "Helvetica Neue", size: 14) ?? NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraph
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(source)
        var media = CGRect(x: 0, y: 0, width: 595, height: 842)
        let area = CGPath(rect: media.insetBy(dx: 54, dy: 60), transform: nil)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &media,
                                      [kCGPDFContextCreator: "Canopy"] as CFDictionary)
        else { throw PDFExportError.layout }
        var offset = 0
        var pages = 0
        while offset < source.length {
            try Task.checkCancellation()
            guard pages < 128 else { throw PDFExportError.layout }
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: offset, length: 0), area, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.location == offset, visible.length > 0,
                  visible.length <= source.length - offset else { throw PDFExportError.layout }
            pages += 1
            context.beginPDFPage(nil)
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            let footer = NSAttributedString(string: "Canopy    /    \(pages)", attributes: [
                .font: NSFont.systemFont(ofSize: 9),
                .foregroundColor: NSColor(white: 0.35, alpha: 1)
            ])
            context.textPosition = CGPoint(x: 54, y: 32)
            CTLineDraw(CTLineCreateWithAttributedString(footer), context)
            context.endPDFPage()
            offset += visible.length
        }
        context.closePDF()
        guard data.length > 0 else { throw PDFExportError.layout }
        return (data as Data, pages)
    }

    private static func directory(_ name: String, under parent: Int32) throws -> Int32 {
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw PDFExportError.storage }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PDFExportError.storage }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            Darwin.close(fd)
            throw PDFExportError.storage
        }
        return fd
    }

    public func open() async throws {
        try Task.checkCancellation()
        guard !attempted else { throw PDFExportError.repeated }
        guard let export, export.matches(checkPDF: true) else { throw PDFExportError.changed }
        let application = URL(fileURLWithPath: "/System/Applications/Preview.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        requireWindow = AXIsProcessTrusted()
        attempted = true
        evidence = "Export saved. Preview delivery is uncertain."
        let result = try await NSWorkspace.shared.open([export.url], withApplicationAt: application, configuration: config)
        guard result.bundleIdentifier == MacApp.preview.bundle else { throw PDFExportError.delivery }
        editor = result
        try Task.checkCancellation()
    }

    public func verified() async throws -> Bool {
        try Task.checkCancellation()
        guard let export else { return false }
        guard export.matches() else {
            evidence = "Original export unavailable or changed."
            throw PDFExportError.changed
        }
        guard let editor, !editor.isTerminated, NSWorkspace.shared.frontmostApplication == editor else {
            evidence = "Disk content matches. Preview foreground not verified."
            return false
        }
        if requireWindow || AXIsProcessTrusted() {
            requireWindow = true
            let pid = editor.processIdentifier
            let expected = export.url
            let focused = await Task.detached {
                Self.focusedDocument(pid: pid, matches: expected)
            }.value
            try Task.checkCancellation()
            guard focused, !editor.isTerminated, NSWorkspace.shared.frontmostApplication == editor,
                  export.matches() else {
                evidence = "Could not verify the focused Preview export."
                return false
            }
            evidence = "Verified \(export.pages)-page PDF and focused Preview document · \(export.url.lastPathComponent)"
        } else {
            evidence = "Verified \(export.pages)-page PDF, URL delivery and Preview foreground · \(export.url.lastPathComponent). Document focus unconfirmed without Accessibility."
        }
        return true
    }

    nonisolated private static func focusedDocument(pid: pid_t, matches expected: URL) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.35)
        var focused: CFTypeRef?
        var document: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXDocumentAttribute as CFString, &document) == .success,
              let value = document as? String, let actual = URL(string: value), actual.isFileURL else { return false }
        return actual.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path
    }
}
