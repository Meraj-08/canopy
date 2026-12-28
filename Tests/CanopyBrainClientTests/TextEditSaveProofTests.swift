import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Test func textEditSaveRequiresExactContentAndFile() throws {
    func stamp(_ text: String, _ file: String = "file:///tmp/a", window: UInt32? = 41,
               owner: String = "key") -> String? {
        TextEditSaveProof.stamp(owner: owner, window: window, document: file, text: text)
    }
    let saved = try #require(stamp("é"))
    #expect(saved.count == 64)
    #expect(saved == stamp("é"))
    #expect(saved != stamp("e\u{301}"))
    #expect(saved != stamp("replacement"))
    #expect(saved != stamp("é", "file:///tmp/b"))
    #expect(saved != stamp("é", window: 42))
    #expect(saved != stamp("é", owner: "other"))
    #expect(stamp("é", "") == nil)
    #expect(stamp("é", window: nil) == nil)
}

@Test func textEditSaveSignatureAndPrivateReceipt() throws {
    let stamp = String(repeating: "a", count: 64)
    let data = Data("""
    {"cmd_id":"1","kind":"press","args":{"keys":"cmd+s","review":"required","save_stamp":"\(stamp)"}}
    """.utf8)
    let action = try JSONDecoder().decode(DesktopAction.self, from: data)
    let content = String(decoding: action.signedContent(signature: "sig"), as: UTF8.self)
    #expect(content.hasSuffix("8:required13:textedit-save64:" + stamp))
    var result = DesktopResult.success("Saved document matched exact text")
    result.editStamp = stamp
    #expect(result.wire(id: "1")["edit_stamp"] as? String == stamp)
    var refused = DesktopResult.refused("Changed")
    refused.editStamp = stamp
    #expect(refused.wire(id: "1")["edit_stamp"] == nil)
}

@Test func textEditResolvesOnlyOneMatchingNativeWindow() {
    let scope = WindowCaptureScope(pid: 123, bundle: "com.apple.TextEdit",
                                   bounds: CGRect(x: 1, y: 2, width: 300, height: 400))
    func resolve(_ ids: [UInt32], permit: UInt32? = nil) -> UInt32? {
        let rows: [[String: Any]] = ids.map { id in
            [kCGWindowOwnerPID as String: scope.pid, kCGWindowLayer as String: 0,
             kCGWindowNumber as String: id, kCGWindowBounds as String: scope.bounds.dictionaryRepresentation]
        }
        return TextEditSaveProof.resolvedWindow(scope: scope, permit: permit) {
            VerifiedTarget.resolve($0, rows: rows)
        }
    }
    #expect(resolve([41]) == 41)
    #expect(resolve([]) == nil)
    #expect(resolve([41, 42]) == nil)
    #expect(resolve([41], permit: 42) == nil)
    #expect(resolve([41], permit: 41) == 41)
}

@Test func untitledSaveCannotReuseAnotherEditorOrChangedText() {
    let identity = UUID()
    func stamp(_ id: UUID, _ text: String) -> String {
        TextEditSaveProof.untitled(owner: "key", window: 41, identity: id, text: text)
    }
    let original = stamp(identity, "Ready")
    #expect(original.hasPrefix("untitled:"))
    #expect(original == stamp(identity, "Ready"))
    #expect(original != stamp(UUID(), "Ready"))
    #expect(original != stamp(identity, "Changed"))
}

@Test func textEditSaveReadsExactTextInDocumentFormat() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let rich = folder.appendingPathComponent("existing.RTF")
    let plain = folder.appendingPathComponent("existing.txt")
    let text = "Ready é\nSecond line"
    let attributed = NSAttributedString(string: text, attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
    let rtf = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                  documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    try rtf.write(to: rich)
    #expect(TextEditSaveProof.diskMatches(rich, text: text))
    #expect(!TextEditSaveProof.diskMatches(rich, text: "Ready"))
    #expect(!TextEditSaveProof.diskMatches(rich, text: text + "\n"))
    #expect(!TextEditSaveProof.diskMatches(rich, text: "Ready e\u{301}\nSecond line"))
    try Data(text.utf8).write(to: plain)
    #expect(TextEditSaveProof.diskMatches(plain, text: text))
    #expect(!TextEditSaveProof.diskMatches(plain, text: text + " "))
    try rtf.write(to: plain)
    #expect(!TextEditSaveProof.diskMatches(plain, text: text))
    for malformed in ["Ready", #"{\rtf1 Ready"#, #"{\rtf1 Ready}trailing"#,
                          #"{\rtf1 Ready}{\rtf1 Other}"#, #"{\rtf1 Ready}}"#] {
        try Data(malformed.utf8).write(to: rich)
        #expect(!TextEditSaveProof.diskMatches(rich, text: "Ready"))
    }
    try Data(#"{\rtf1 Ready \{ \\}"#.utf8).write(to: rich)
    #expect(TextEditSaveProof.diskMatches(rich, text: "Ready { \\"))
    try FileManager.default.removeItem(at: rich)
    #expect(!TextEditSaveProof.diskMatches(rich, text: text))
}
