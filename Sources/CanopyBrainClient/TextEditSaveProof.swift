import AppKit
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

    // AppKit accepts a valid prefix of a truncated or concatenated file.
    // Support a single text RTF group. Binary payloads need a separate parser.
    private static func completeRTF(_ data: Data) -> Bool {
        guard data.starts(with: #"{\rtf1"#.utf8) else { return false }
        var depth = 0
        var escaped = false
        for (index, byte) in data.enumerated() {
            if escaped {
                if byte == 0x62, data[index...].starts(with: "bin".utf8) { return false }
                escaped = false
            } else if byte == 0x5C { // backslash
                escaped = true
            } else if byte == 0x7B { // {
                depth += 1
            } else if byte == 0x7D { // }
                depth -= 1
                if depth == 0 {
                    return data[(index + 1)...].allSatisfy { [9, 10, 13, 32].contains($0) }
                }
            }
        }
        return false
    }

    static func diskMatches(_ url: URL, text: String) -> Bool {
        guard url.isFileURL else { return false }
        if url.pathExtension.lowercased() == "rtf" {
            guard let data = try? Data(contentsOf: url), completeRTF(data),
                  let rich = NSAttributedString(rtf: data, documentAttributes: nil) else { return false }
            return rich.string.utf8.elementsEqual(text.utf8)
        }
        guard let plain = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return plain.utf8.elementsEqual(text.utf8)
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
