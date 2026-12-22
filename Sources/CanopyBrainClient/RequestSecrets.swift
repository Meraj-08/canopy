import Foundation

/// Local pre-History check for user requests. A hit stops the entire request.
/// Keep this in sync with PrivacyShield.scrub_request and secret_text.py.
public enum RequestSecrets {
    private static let identifier = try! NSRegularExpression(pattern:
        #"\b(?:sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|"# +
        #"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|\d{3}-\d{2}-\d{4}|[A-Z]{5}\d{4}[A-Z])\b|"# +
        #"(?i:otp|verification code|passcode|2fa)[\s:=#-]{1,6}\d{4,8}\b"#)
    private static let card = try! NSRegularExpression(pattern: #"\b\d(?:[ -]*+\d){12,18}\b"#)
    private static let provider = try! NSRegularExpression(pattern: #"(?i)(?<!\w)G[- ]\d{6}(?!\d)"#)
    private static let ordinary = try! NSRegularExpression(pattern:
        #"(?i)\b(?:(?:pin\s*code|पिन\s+कोड|zip(?:\s+code)?)\s+\d{6}|(?:zip|postal|area)\s+code|"# +
        #"code\s+(?:review|of\s+conduct)|pin\s+(?:tab|to\s+top|board|this)|code \d{4} review)\b"#)
    private static let secret = try! NSRegularExpression(pattern:
        #"(?i)(?<![\p{L}\p{N}])(?:passwords?|passphrases?|passcodes?|secrets?|token|bearer|authorization|cvv|cvc|otp|2fa|"# +
        #"api[\W_]*key|private[\W_]+key|one[\W_]+time|pin[\W_]+code|"# +
        #"(?:security|verification|recovery|backup|login|access|authentication)[\W_]+codes?|"# +
        #"पासवर्ड|पासकोड|ओटीपी|सीवीवी|सुरक्षा कोड|सत्यापन कोड|रिकवरी कोड)(?![\p{L}\p{N}])"#)
    private static let context = try! NSRegularExpression(pattern:
        #"(?i)(?<![\p{L}\p{N}])(?:codes?|pin|otp|कोड|पिन|ओटीपी)(?![\p{L}\p{N}])"#)
    private static let number = try! NSRegularExpression(pattern: #"(?<!\d)\d(?:[\s\-‐‑–—]*\d){3,7}(?!\d)"#)
    private static let value = try! NSRegularExpression(pattern:
        #"(?i)\s*+([:=]|(?:is|hai|है)(?=[:=\s]|$)\s*+[:=]?)?\s*+([^\s,;]+)"#)

    public static func blocks(_ text: String) -> Bool {
        let folded = String(text.unicodeScalars.filter { $0.properties.generalCategory != .format })
            .precomposedStringWithCompatibilityMapping
        let range = NSRange(folded.startIndex..., in: folded)
        if identifier.firstMatch(in: folded, range: range) != nil ||
            provider.firstMatch(in: folded, range: range) != nil { return true }
        for match in card.matches(in: folded, range: range) {
            let digits = (folded as NSString).substring(with: match.range).filter(\.isNumber)
            // Python's checksum also accepts a candidate made entirely of zeros.
            if digits.allSatisfy({ $0.wholeNumberValue == 0 }) || PromptInjectionFilter.passesLuhn(digits) {
                return true
            }
        }

        let lines = folded.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var previousNumber = false
        var previousContext = false
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            // Keep UTF-16 offsets so a value after a keyword is checked in the original line.
            let source = NSMutableString(string: line)
            for match in ordinary.matches(in: line, range: range).reversed() {
                source.replaceCharacters(in: match.range, with: String(repeating: " ", count: match.range.length))
            }
            let words = source as String
            let hasContext = context.firstMatch(in: words, range: range) != nil
            let hasNumber = number.firstMatch(in: line, range: range) != nil
            if (hasContext && (hasNumber || previousNumber)) || (previousContext && hasNumber) { return true }
            previousContext = hasContext
            previousNumber = hasNumber

            for pattern in [secret, context] {
                for word in pattern.matches(in: words, range: range) {
                    let end = NSMaxRange(word.range)
                    let ns = line as NSString
                    if pattern === secret, index + 1 < lines.count,
                       !lines[index + 1].trimmingCharacters(in: .whitespaces).isEmpty,
                       ns.substring(to: word.range.location).trimmingCharacters(in: .whitespaces).isEmpty {
                        let suffix = ns.substring(from: end).trimmingCharacters(in: CharacterSet(charactersIn: " :=#\t"))
                        if suffix.isEmpty || suffix.lowercased() == "(current)" { return true }
                    }
                    let tail = NSRange(location: end, length: range.length - end)
                    guard let hit = value.firstMatch(in: line, options: .anchored, range: tail) else { continue }
                    let token = ns.substring(with: hit.range(at: 2))
                    if hit.range(at: 1).location != NSNotFound || token.hasPrefix("\"") ||
                        token.hasPrefix("'") || token.hasPrefix("“") ||
                        (pattern === secret && (token.hasPrefix("<") || token.contains(where: \.isNumber))) {
                        return true
                    }
                }
            }
        }
        return false
    }
}
