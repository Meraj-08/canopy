import CryptoKit
import Foundation

/// Local equality evidence only. Each action still requires its own signed permit.
enum TextEditSaveProof {
    static func stamp(owner: String, window: UInt32?, document: String, text: String) -> String? {
        guard !owner.isEmpty, let window, window != 0,
              let url = URL(string: document), url.isFileURL, !url.path.isEmpty else { return nil }
        var data = Data("canopy TextEdit save v1\n\(window)\n\(document.utf8.count):".utf8)
        data.append(contentsOf: document.utf8)
        data.append(contentsOf: text.utf8)
        let key = SymmetricKey(data: Data(owner.utf8))
        return HMAC<SHA256>.authenticationCode(for: data, using: key)
            .map { String(format: "%02x", $0) }.joined()
    }
}
