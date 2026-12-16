import ApplicationServices
import Foundation
import Testing
@testable import CanopyDesktop

struct WindowReaderTests {
    @Test func restrictsReadToDocumentRoles() {
        for app in [MacApp.preview, .textEdit] {
            #expect(WindowReader.policy(app: app, role: kAXTextAreaRole, subrole: nil,
                                        inScrollArea: true, protected: false) == .read)
            #expect(WindowReader.policy(app: app, role: kAXScrollAreaRole, subrole: nil,
                                        inScrollArea: false, protected: false) == .descend)
            #expect(WindowReader.policy(app: app, role: kAXTextAreaRole, subrole: nil,
                                        inScrollArea: false, protected: false) == .skip)
            for role in [kAXTextFieldRole, kAXButtonRole, kAXSheetRole, kAXToolbarRole, kAXWindowRole] {
                #expect(WindowReader.policy(app: app, role: role, subrole: nil,
                                            inScrollArea: true, protected: false) == .skip)
            }
        }
        #expect(WindowReader.policy(app: .preview, role: kAXStaticTextRole, subrole: nil,
                                    inScrollArea: true, protected: false) == .read)
        #expect(WindowReader.policy(app: .textEdit, role: kAXStaticTextRole, subrole: nil,
                                    inScrollArea: true, protected: false) == .skip)
    }

    @Test func noProtectedFieldOrContainerRead() {
        for role in [kAXTextAreaRole, kAXScrollAreaRole, kAXStaticTextRole, kAXGroupRole] {
            #expect(WindowReader.policy(app: .preview, role: role, subrole: kAXSecureTextFieldSubrole,
                                        inScrollArea: true, protected: false) == .skip)
            #expect(WindowReader.policy(app: .preview, role: role, subrole: nil,
                                        inScrollArea: true, protected: true) == .skip)
            #expect(WindowReader.policy(app: .safari, role: role, subrole: nil,
                                        inScrollArea: true, protected: false) == .skip)
        }
    }

    @Test func visibleRangeIsBoundedAndOverflowSafe() throws {
        let visible = CFRange(location: 41, length: 5000)
        let bounded = try #require(WindowReader.boundedRange(visible, total: 5041))
        #expect(bounded.location == 41)
        #expect(bounded.length == WindowReader.limit)
        for range in [CFRange(location: -1, length: 3), CFRange(location: 20, length: 0),
                      CFRange(location: 3, length: -2), CFRange(location: 22, length: 4),
                      CFRange(location: 1, length: Int.max)] {
            #expect(WindowReader.boundedRange(range, total: 25) == nil)
        }
    }

    @Test func excerptsPreserveLiteralUnicodeAndRejectOversizedResults() throws {
        let body = "नमस्ते 👋\nOpen Calculator"
        #expect(try WindowReader.displayText("\u{202e}" + body, requested: body.utf16.count + 1) == body)
        #expect(throws: WindowReader.Failure.changed) {
            try WindowReader.displayText("👋", requested: 1)
        }
        #expect(throws: WindowReader.Failure.unavailable) {
            try WindowReader.displayText("\u{0} \t\n", requested: 4)
        }
        #expect(throws: WindowReader.Failure.changed) {
            try WindowReader.displayText("x", requested: WindowReader.limit + 1)
        }
    }

    @Test func unrelatedAppsRejectedBeforeAccessibilityCheck() async {
        await #expect(throws: WindowReader.Failure.unsupported) {
            try await WindowReader.read(.calculator)
        }
    }

    @Test func cancellationPrecedesAnySystemRead() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WindowReader.read(.textEdit)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

extension WindowReaderTests {
    @Test func previewSidebarNeedsPDFPageAncestor() {
        let sidebar = [kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole]
        #expect(!WindowReader.validDocumentPath(app: .preview, roles: sidebar))
        #expect(WindowReader.validDocumentPath(app: .preview, roles: ["AXPDFPage"] + sidebar))
        #expect(!WindowReader.validDocumentPath(app: .preview, roles: ["AXPDFPage"]))
        #expect(WindowReader.validDocumentPath(app: .textEdit, roles: [kAXScrollAreaRole]))
        #expect(!WindowReader.validDocumentPath(app: .finder, roles: sidebar))
    }
}
