import CryptoKit
import Foundation

/// Local equality evidence only. Each action still requires its own signed permit.
enum TextEditSaveProof {
    static func resolvedWindow(scope: WindowCaptureScope, permit: UInt32?,
                               resolve: (WindowCaptureScope) -> WindowCaptureScope?) -> UInt32? {
        guard let id = resolve(scope)?.windowID, id != 0,
              permit == nil || permit == id else { return nil }
        return id
    }

    static func stamp(owner: String, window: UInt32?, document: String, text: String) -> String? {
        guard !owner.isEmpty, let window, window != 0,
              let url = URL(string: document), url.isFileURL, !url.path.isEmpty else { return nil }
        return digest(owner: owner, window: window, document: document, text: text)
    }

    static func untitled(owner: String, window: UInt32, identity: UUID, text: String) -> String {
        "untitled:" + digest(owner: owner, window: window, document: identity.uuidString, text: text)
    }

    private static func digest(owner: String, window: UInt32, document: String, text: String) -> String {
        var data = Data("canopy TextEdit save v1\n\(window)\n\(document.utf8.count):".utf8)
        data.append(contentsOf: document.utf8)
        data.append(contentsOf: text.utf8)
        let key = SymmetricKey(data: Data(owner.utf8))
        return HMAC<SHA256>.authenticationCode(for: data, using: key)
            .map { String(format: "%02x", $0) }.joined()
    }
}
