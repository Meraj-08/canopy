import Foundation

enum PipWatchIntent: Equatable, Sendable {
    case propose(PipWatchKind, PipWatchNotification, PipWatchLanguage)
    case clarifyText(PipWatchLanguage)
    case clarify
    case stopWatching
    case globalStop

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["CANOPY_PIP_WATCH_INTENT"] != "0"
    }

    /// Use only for locally submitted text or speech the user has reviewed.
    /// A proposal still needs the foreground picker and explicit Start.
    static func reviewed(_ text: String, enabled: Bool = PipWatchIntent.isEnabled) -> Self? {
        guard text.utf8.count <= 512 else { return nil }
        var phrase = text.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let punctuation = phrase.last, ".!।".contains(punctuation) {
            phrase.removeLast()
        }
        if phrase.hasPrefix("pip, ") { phrase.removeFirst("pip, ".count) }
        if phrase.hasPrefix("please ") { phrase.removeFirst("please ".count) }

        switch phrase {
        case "stop", "रुको", "रुक जाओ", "ruko", "ruk jao":
            return .globalStop
        case "stop watching", "वॉच बंद करो", "देखना बंद करो", "watch band karo", "dekhna band karo":
            return .stopWatching
        default:
            break
        }

        guard enabled else { return nil }
        for (kind, english, hindi) in [
            (PipWatchKind.export, "export", "एक्सपोर्ट"),
            (.download, "download", "डाउनलोड"),
            (.upload, "upload", "अपलोड"),
            (.render, "render", "रेंडर"),
            (.build, "build", "बिल्ड"),
        ] {
            if let outcome = englishOutcome(phrase, job: english) {
                return .propose(kind, outcome, .english)
            }
            if let outcome = hindiOutcome(phrase, job: hindi) {
                return .propose(kind, outcome, .hindi)
            }
            if let outcome = hinglishOutcome(phrase, job: english) {
                return .propose(kind, outcome, .hinglish)
            }
        }
        if let named = namedStatus(text) { return named }
        return needsClarification(phrase) ? .clarify : nil
    }

    private static func namedStatus(_ text: String) -> Self? {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
            of: #"^(?:pip,\s*)?(?:please\s+)?"#, with: "", options: [.regularExpression, .caseInsensitive]
        )
        let forms: [(PipWatchLanguage, String, String, String)] = [
            (.english, #"^watch for(?: the text)?(?:\s+|$)"#, "", ""),
            (.english,
             #"^(?:tell me|let me know|notify me)\s+(?:when|if)\s+"#,
             #"(?:this(?: window)?|the window|it|(?:the )?status)\s+(?:says|reads|shows)(?:\s+|$)"#, ""),
            (.hinglish, #"^(?:jab|agar)\s+"#, #"(?:(?:yeh?|is window|(?:the )?status)\s+)"#,
             #"\s+ho\s+jaa?ye\s+toh?\s+(?:mujhe\s+)?(?:batana|bata dena)"#),
            (.hindi, #"^(?:जब|अगर|यदि)\s+"#, #"(?:यह|ये|इस विंडो में|स्थिति|स्टेटस)\s+"#,
             #"\s+हो\s+जाए\s+तो\s+(?:मुझे\s+)?(?:बताना|बताओ)"#)
        ]
        for (language, lead, subject, reply) in forms {
            let pattern = lead + subject + #"(.*?)"# + reply + #"[.!।]?$"#
            if let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let match = expression.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)),
               let range = Range(match.range(at: 1), in: phrase) {
                if let label = exactText(String(phrase[range])) { return .propose(.export, .named(label), language) }
                return .clarifyText(language)
            }
            // Recognize a named Watch request with an unclear subject or label.
            let cue = language == .english ? #".*(?:\b(?:says|reads|shows)\b|\b(?:this|it)\s+is\b)"#
                : #"(?:status|स्थिति|स्टेटस|yeh?|यह|ये)\b"#
            if phrase.range(of: lead + cue, options: [.regularExpression, .caseInsensitive]) != nil {
                return .clarifyText(language)
            }
        }
        return nil
    }

    private static func exactText(_ text: String) -> String? {
        let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotes: [Character: Character] = ["\"": "\"", "“": "”", "'": "'", "‘": "’"]
        if let first = label.first, let end = quotes[first], label.last == end, label.count > 2 {
            let literal = label.dropFirst().dropLast()
            guard !literal.contains(first), !literal.contains(end) else { return nil }
            return PipWatchReader.wholeLabel(String(literal))
        }
        // Quotes distinguish literal punctuation or conjunctions from a second condition or action.
        guard label.range(of: #"[,;.!?।"'“”‘’]|\b(?:and|or|then|anything|something|aur|ya|phir|instead|while)\b|(?:^|\s)(?:और|या|फिर)(?:\s|$)|^(?:this|that)\s"#,
                          options: [.regularExpression, .caseInsensitive]) == nil,
              !["this", "that", "it", "the text", "the label", "यह", "वह", "वही", "yeh"].contains(label.lowercased())
        else { return nil }
        return PipWatchReader.wholeLabel(label)
    }

    private static func englishOutcome(_ phrase: String, job: String) -> PipWatchNotification? {
        for subject in [job, "the \(job)", "my \(job)", "this \(job)"] {
            if ["watch \(subject)", "monitor \(subject)", "keep watching \(subject)",
                "keep an eye on \(subject)"].contains(phrase) {
                return .completionOrFailure
            }
            for request in ["tell me", "let me know", "notify me"] {
                if ["if", "when"].contains(where: {
                    phrase == "\(request) \($0) \(subject) fails"
                }) {
                    return .failureOnly
                }
                if ["finishes", "completes", "succeeds", "is done", "is finished"].contains(where: {
                    phrase == "\(request) when \(subject) \($0)"
                }) {
                    return .completionOrFailure
                }
            }
        }
        return nil
    }

    private static func hindiOutcome(_ phrase: String, job: String) -> PipWatchNotification? {
        for prefix in ["", "अगर ", "यदि ", "जब "] {
            for reply in ["तो मुझे बताना", "तो मुझे बताओ", "तो बताना"] {
                if ["फेल हो जाए", "विफल हो जाए"].contains(where: {
                    phrase == "\(prefix)\(job) \($0) \(reply)"
                }) {
                    return .failureOnly
                }
                if phrase == "\(prefix)\(job) पूरा हो जाए \(reply)" {
                    return .completionOrFailure
                }
            }
        }
        return phrase == "इस \(job) पर नज़र रखो" ? .completionOrFailure : nil
    }

    private static func hinglishOutcome(_ phrase: String, job: String) -> PipWatchNotification? {
        for prefix in ["", "agar ", "jab "] {
            for reply in ["toh bata dena", "to bata dena", "toh mujhe batana", "to mujhe batana"] {
                if ["fail ho", "fail ho jaye", "fail ho jaaye"].contains(where: {
                    phrase == "\(prefix)\(job) \($0) \(reply)"
                }) {
                    return .failureOnly
                }
                if ["complete ho", "complete ho jaye", "poora ho jaye"].contains(where: {
                    phrase == "\(prefix)\(job) \($0) \(reply)"
                }) {
                    return .completionOrFailure
                }
            }
        }
        return phrase == "is \(job) par nazar rakho" ? .completionOrFailure : nil
    }

    private static func needsClarification(_ phrase: String) -> Bool {
        if ["watch", "watch this", "watch it", "monitor this", "monitor it", "stop?",
            "stop it", "no, the other window", "no, use the other window",
            "नहीं, दूसरी विंडो", "nahi, doosri window"].contains(phrase) {
            return true
        }
        if ["stop watching", "don't stop watching", "don’t stop watching", "do not stop watching",
            "don't watch", "don’t watch", "do not watch", "keep watching "]
            .contains(where: { phrase.hasPrefix($0) }) {
            return true
        }
        let words = Set(phrase.split { character in
            character.isWhitespace || character.isPunctuation
        })
        guard !words.isDisjoint(with: ["export", "download", "build", "upload", "render", "अपलोड", "रेंडर", "एक्सपोर्ट", "डाउनलोड", "बिल्ड"]) else {
            return false
        }
        return ["watch ", "monitor ", "keep an eye on ", "can you watch ",
                "tell me ", "let me know ", "notify me ", "don't monitor ", "don’t monitor ", "do not monitor ",
                "don't tell me ", "don’t tell me ", "do not tell me ", "no, ", "never watch "]
            .contains(where: { phrase.hasPrefix($0) }) ||
            !words.isDisjoint(with: ["बताना", "बताओ", "रखो", "नहीं", "मत", "bata", "batana", "nazar", "mat"])
    }
}
