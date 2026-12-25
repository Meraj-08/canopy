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

extension WindowReaderTests {
    @Test func denseAppProfilesRenderVisibleSections() throws {
        typealias Section = WindowReader.Section
        let fixtures: [(MacApp, [(String, [String], Bool, Section, String)])] = [
            (.finder, [("AXRow", ["AXOutline"], false, .entries, "Plans"),
                       ("AXImage", ["AXScrollArea", "AXLayoutArea"], true, .selection, "Invoice.pdf")]),
            (.mail, [("AXRow", ["AXTable"], true, .selection, "Re: Saturday"),
                     ("AXRow", ["AXTable"], false, .entries, "Friday update"),
                     ("AXStaticText", ["AXScrollArea"], false, .headers, "From Maya"),
                     ("AXStaticText", ["AXWebArea"], false, .body, "Meet at the station")]),
            (.notes, [("AXRow", ["AXList"], true, .selection, "Groceries"),
                      ("AXTextArea", ["AXScrollArea"], false, .body, "Apples and tea")]),
            (.calendar, [("AXButton", ["AXLayoutArea"], false, .events, "10:30 Team sync")]),
            (.numbers, [("AXHeader", ["AXTable"], false, .headers, "Quarter"),
                        ("AXCell", ["AXTable", "AXRow"], false, .rows, "125.75")]),
            (.excel, [("AXCell", ["AXGrid", "AXRow"], true, .selection, "Subtotal")]),
        ] + [MacApp.safari, .chrome].map { app in
            (app, [("AXHeading", ["AXWebArea"], false, Section.headings, "City guide"),
                   ("AXStaticText", ["AXWebArea", "AXLandmarkMain"], false, .body, "The market opens early"),
                   ("AXLink", ["AXWebArea"], false, .links, "Opening hours")])
        }
        for (app, rows) in fixtures {
            let profile = WindowReader.Profile(app: app)
            #expect(profile.nodes > 1_000)
            #expect(profile.bytes >= 16_384)
            let fragments = try rows.map { role, parents, selected, expected, text in
                let section = try #require(profile.section(role: role, ancestors: parents, selected: selected))
                #expect(section == expected)
                return WindowReader.Fragment(section: section, text: text)
            }
            let rendered = try WindowReader.render(fragments, budget: profile.bytes)
            for (_, _, _, section, text) in rows {
                #expect(rendered.contains("[\(section.rawValue)]"))
                #expect(rendered.contains(text))
            }
            #expect(profile.section(role: "AXTextField", ancestors: ["AXWebArea", "AXToolbar"], selected: true) == nil)
            #expect(profile.section(role: "AXTextField", ancestors: ["AXTable", "AXRow"], selected: true) == nil)
            #expect(!profile.descends("AXToolbar"))
            #expect(!profile.descends("AXSheet"))
        }
    }

    @Test func browserExcludesChromeAndStripsLinkCredentials() throws {
        let profile = WindowReader.Profile(app: .chrome)
        #expect(profile.section(role: "AXStaticText", ancestors: ["AXToolbar"], selected: false) == nil)
        let link = try #require(URL(string: "https://example.org/reset/xyz?token=abc#fragment"))
        #expect(WindowReader.publicLink(link) == "https://example.org")
        #expect(WindowReader.publicLink(try #require(URL(string: "https://name:secret@example.org/"))) == nil)
        #expect(WindowReader.publicLink(try #require(URL(string: "file:///tmp/private.txt"))) == nil)
        for marker in ["Private Browsing", "Incognito", "Inco\u{200B}gnito", "AXSecureTextField", "Protected Content"] {
            #expect(WindowReader.sensitive(marker))
        }
    }

    @Test func bodyBudgetPreservesSmallerSectionsAndUnicode() throws {
        let profile = WindowReader.Profile(app: .safari)
        let fragments = (0..<180).map {
            WindowReader.Fragment(section: .body, text: "Paragraph \($0) " + String(repeating: "नमस्ते ", count: 22))
        } + [.init(section: .links, text: "Opening hours"), .init(section: .headings, text: "City guide")]
        let rendered = try WindowReader.render(fragments, budget: profile.bytes)
        #expect(rendered.utf8.count <= profile.bytes)
        #expect(rendered.utf8.count > 2_048)
        #expect(rendered.contains("[Headings]\nCity guide"))
        #expect(rendered.contains("[Links]\nOpening hours"))
    }

    @Test func tableRowsKeepRepeatedCellsAndSeparateRows() throws {
        let rows: [WindowReader.Fragment] = [
            .init(section: .rows, text: "February summary", row: 7, rowLabel: true),
            .init(section: .rows, text: "February", row: 7), .init(section: .rows, text: "8", row: 7),
            .init(section: .rows, text: "March", row: 8), .init(section: .rows, text: "8", row: 7),
            .init(section: .rows, text: "12", row: 8),
            .init(section: .rows, text: "Totals", row: 9, rowLabel: true)
        ]
        #expect(try WindowReader.render(rows, budget: 200) == "[Rows]\nFebruary | 8 | 8\nMarch | 12\nTotals")
    }

    @Test func allDenseSectionsWithholdCredentialsBeforeBudgeting() {
        for section in WindowReader.Section.allCases {
            for lines in [["Authorization: Bearer examplecredential"], ["Verification code", "482915"],
                          ["sk-proj-1234567890abcdef", "1234567890abcdef"], ["Password:", "hunter-example"]] {
                let fragments = lines.map { WindowReader.Fragment(section: section, text: $0) }
                #expect(throws: WindowReader.Failure.unsafe) {
                    try WindowReader.render(fragments, budget: 48)
                }
            }
        }
    }
}
