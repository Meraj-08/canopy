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
