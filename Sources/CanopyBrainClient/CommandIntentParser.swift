import Foundation

/// Typed local command intent parsed from English, Hindi, or Hinglish text.
/// Returns intent only — never permission or admission.
package enum CommandIntent: Equatable, Sendable {
    case stop
    case pause
    case resume
    case correction(String)
    case continueHere
    case stroke(StrokeEdit)
    case compound([CommandIntent])
    case unclear
}

/// Pure, local parser mapping English, Hindi, and Hinglish commands (typed or spoken)
/// to a single typed `CommandIntent`. Unknown or ambiguous text returns `.unclear`.
package enum CommandIntentParser {
    package static let maxUTF8Length = 200

    private static let trailingPunctuation = CharacterSet(charactersIn: " .,!?:;।॥")
    private static let quoteEdges = CharacterSet(charactersIn: "\"'“”‘’«»")

    // MARK: - Normalized Phrase Tables

    private static func nfc(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
    }

    private static func nfcSet(_ values: [String]) -> Set<String> {
        Set(values.map { $0.precomposedStringWithCanonicalMapping })
    }

    private static let bareStopPhrases: Set<String> = nfcSet([
        // English
        "stop", "stop stop", "stop it", "stop that", "stop listening", "stop recording",
        "stop the task", "stop the current task", "stop voice capture",
        "cancel", "cancel it", "cancel that", "cancel recording", "cancel the task", "cancel the current task",
        "abort", "halt", "take over", "takeover", "i'll take over", "i will take over", "let me take over",
        "i'll take it from here", "i will take it from here", "let me take it from here",
        // Hinglish
        "stop karo", "cancel karo", "abort karo",
        "ruko", "ruko ruko", "roko", "roko roko", "ruk", "ruk ja", "ruk jaa", "ruk jao", "rok do",
        "rukiye", "rokiye", "band karo", "band kar do", "bandh karo", "bandh kar do",
        "chhod do", "chhodo", "chhod", "bas kar", "bas karo", "mat kar", "mat karo",
        "sunna band karo", "sunna band kar do",
        "main sambhal lunga", "main sambhal lungi", "main sambhalta hoon", "main sambhalta hun", "main sambhalti hoon",
        "nahi ruko",
        // Hindi
        "स्टॉप", "कैंसल", "कैंसल करो",
        "रोको", "रोको रोको", "रुको", "रुको रुको", "रुक जा", "रुक जाओ", "रोक दो", "रोक दीजिए", "रुकिए",
        "बंद करो", "बंद कर दो", "बन्द करो", "बन्द कर दो", "बंद कीजिए", "बन्द कीजिए", "रद्द करो", "रद करो",
        "छोड़ दो", "छोड़ो", "छोड़", "बस कर", "बस करो", "मत करो",
        "सुनना बंद करो", "सुनना बंद कर दो", "सुनना बन्द करो", "सुनना बन्द कर दो",
        "मैं संभाल लूँगा", "मैं संभाल लूंगा", "मैं संभाल लूँगी", "मैं संभालता हूँ", "मैं संभालता हूं", "मैं संभालती हूँ",
        "नहीं रुको",
    ])

    private static let pausePhrases: Set<String> = nfcSet([
        // English
        "pause", "pause here", "pause the task", "hold on", "wait", "wait a moment", "wait a second",
        // Hinglish
        "pause karo", "pause kar do", "ek minute", "ek second", "thoda ruko", "zara ruko", "jara ruko",
        "thehro", "thahro",
        // Hindi
        "पॉज़", "पॉज़ करो", "पॉज करो", "एक मिनट", "एक सेकंड", "थोड़ा रुको", "ज़रा रुको", "जरा रुको", "ठहरो",
    ])

    private static let resumePhrases: Set<String> = nfcSet([
        // English
        "resume", "resume the task", "continue", "keep going",
        // Hinglish
        "resume karo", "resume kar do", "aage badho", "jaari rakho", "jari rakho", "chalu rakho",
        // Hindi
        "रिज़्यूम", "रिज़्यूम करो", "रिज्यूम करो", "आगे बढ़ो", "जारी रखो", "चालू रखो",
    ])

    private static let continueHerePhrases: Set<String> = nfcSet([
        // English
        "do the same here", "same here", "continue here",
        "do the same in this window", "do the same in this app", "what about here",
        // Hinglish
        "yahan bhi wahi karo", "yaha bhi wahi karo", "yahan bhi wahi kar do", "yaha bhi wahi kar do",
        "yahan bhi wahi", "yaha bhi wahi", "yahan wahi karo", "yaha wahi karo",
        "yahan bhi same karo", "yaha bhi same karo", "idhar bhi wahi karo", "idhar bhi wahi kar do",
        "yahin jari rakho", "yahan jari rakho", "yahin jaari rakho", "yahan jaari rakho",
        "is window mein bhi wahi karo", "is window me bhi wahi karo",
        "is window mein bhi wahi kar do", "is window me bhi wahi kar do",
        "is app mein bhi wahi karo", "is app me bhi wahi karo",
        "is app mein bhi wahi kar do", "is app me bhi wahi kar do",
        // Hindi
        "यहाँ भी वही करो", "यहां भी वही करो", "यहाँ भी वही कर दो", "यहां भी वही कर दो",
        "यहाँ भी वही", "यहां भी वही", "यहाँ वही करो", "यहां वही करो",
        "इधर भी वही करो", "इधर भी वही कर दो",
        "यहीं जारी रखो", "यहाँ जारी रखो", "यहां जारी रखो",
        "इस विंडो में भी वही करो", "इस विंडो में भी वही कर दो",
        "इस ऐप में भी वही करो", "इस ऐप में भी वही कर दो",
    ])

    private static let strokeStopHerePhrases: Set<String> = nfcSet([
        // English
        "stop there", "stop here", "that's enough", "thats enough", "that is enough",
        "leave it there", "leave it there then", "pen up",
        // Hinglish
        "yahin roko", "yahin ruk jao", "wahin roko", "wahin ruk jao",
        "bas yahin tak", "bas itna hi", "itna kaafi hai", "itna kafi hai",
        "yahin chhod do", "wahin chhod do", "pen uthao", "pen upar karo",
        // Hindi
        "यहीं रोको", "यहीं रुक जाओ", "वहीं रोको", "वहीं रुक जाओ",
        "बस यहीं तक", "बस इतना ही", "इतना काफी है", "इतना काफ़ी है",
        "यहीं छोड़ दो", "वहीं छोड़ दो", "पेन उठाओ",
    ])

    private static let strokeSkipRestPhrases: Set<String> = nfcSet([
        // English
        "skip the rest", "leave the rest", "don't draw the rest", "dont draw the rest",
        "finish this stroke and stop", "finish this line and stop", "just finish this stroke",
        // Hinglish
        "baaki chhod do", "baki chhod do", "baaki mat banao", "baki mat banao",
        "ye line khatam karke roko", "bas ye stroke khatam karo",
        // Hindi
        "बाकी छोड़ दो", "बाक़ी छोड़ दो", "बाकी मत बनाओ", "बाक़ी मत बनाओ",
        "यह लाइन खत्म करके रोको", "बस यह स्ट्रोक खत्म करो",
    ])

    // MARK: - Public API

    /// Normalizes text with Unicode NFC, Devanagari-to-ASCII digits, whitespace collapsing,
    /// and unsafe control/bidi character rejection. Preserves case when `lowercase` is false.
    package static func normalizeText(_ raw: String, maxUTF8Length: Int = maxUTF8Length,
                                      lowercase: Bool = true, rejectEdgeNewlines: Bool = false) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= maxUTF8Length else { return nil }
        if rejectEdgeNewlines, raw.contains("\n") || raw.contains("\r") { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || v == 0x200E || v == 0x200F || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v) || v == 0xFEFF || v == 0xFFFD {
                return nil
            }
        }
        var mapped = String()
        mapped.reserveCapacity(trimmed.count)
        for scalar in trimmed.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.value {
            case 0x0966...0x096F:
                mapped.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0x0966))!)
            case 0x2018, 0x2019:
                mapped.append("'")
            default:
                mapped.unicodeScalars.append(scalar)
            }
        }
        let collapsed = mapped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return lowercase ? collapsed.lowercased() : collapsed
    }

    /// Normalizes unquoted text (NFC, Devanagari digits, curly apostrophes, whitespace collapsing)
    /// while preserving quoted spans (`"..."`, `“...”`, `«...»`) verbatim so literal revision payloads
    /// keep exact spacing, Devanagari digits, and curly apostrophes.
    private static func normalizePreservingQuotedSpans(_ raw: String, maxUTF8Length: Int = maxUTF8Length) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= maxUTF8Length else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || v == 0x200E || v == 0x200F || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v) || v == 0xFEFF || v == 0xFFFD {
                return nil
            }
        }

        func normalizeUnquotedSegment(_ segment: Substring) -> String {
            var mapped = String()
            mapped.reserveCapacity(segment.count)
            for scalar in String(segment).precomposedStringWithCanonicalMapping.unicodeScalars {
                switch scalar.value {
                case 0x0966...0x096F:
                    mapped.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0x0966))!)
                case 0x2018, 0x2019:
                    mapped.append("'")
                default:
                    mapped.unicodeScalars.append(scalar)
                }
            }
            var result = String()
            result.reserveCapacity(mapped.count)
            var inSpace = false
            for ch in mapped {
                if ch.isWhitespace {
                    if !inSpace {
                        result.append(" ")
                        inSpace = true
                    }
                } else {
                    result.append(ch)
                    inSpace = false
                }
            }
            return result
        }

        var output = String()
        output.reserveCapacity(trimmed.count)
        var index = trimmed.startIndex
        var segmentStart = index
        var closingQuote: Character?

        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if let expectedClose = closingQuote {
                if ch == expectedClose {
                    let next = trimmed.index(after: index)
                    output.append(contentsOf: trimmed[segmentStart..<next])
                    segmentStart = next
                    closingQuote = nil
                    index = next
                    continue
                }
            } else if ch == "\"" || ch == "“" || ch == "«" {
                if segmentStart < index {
                    output.append(normalizeUnquotedSegment(trimmed[segmentStart..<index]))
                }
                segmentStart = index
                closingQuote = (ch == "“") ? "”" : (ch == "«" ? "»" : "\"")
            }
            index = trimmed.index(after: index)
        }

        if segmentStart < trimmed.endIndex {
            if closingQuote != nil {
                output.append(contentsOf: trimmed[segmentStart..<trimmed.endIndex])
            } else {
                output.append(normalizeUnquotedSegment(trimmed[segmentStart..<trimmed.endIndex]))
            }
        }

        let final = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return final.isEmpty ? nil : final
    }

    /// Fast O(1) bare stop check. Bare stop words stop immediately on every path.
    package static func isBareStop(_ raw: String) -> Bool {
        guard let normalized = normalizeText(raw), !isQuotedOrMetaSpeech(normalized) else { return false }
        let stripped = stripWakeWord(normalized)
        guard !stripped.isEmpty, !isQuotedOrMetaSpeech(stripped) else { return false }
        return matchesBareStop(stripped)
    }

    /// Returns whether the text is an explicit mid-task correction (English, Hindi, or Hinglish).
    /// Implicit replacement phrases like "Open another tab" or "use the other document" are
    /// intentionally excluded here so idle standalone requests are not rejected by `submitCommand`;
    /// they are still parsed as `.correction` by `parse(_:)` when a task is active or paused.
    package static func isMidTaskCorrection(_ raw: String) -> Bool {
        guard let original = normalizePreservingQuotedSpans(raw) else { return false }
        let lower = original.lowercased()
        guard !isWrappedInQuotes(lower) else { return false }
        let stripped = stripWakeWord(original)
        guard !stripped.isEmpty else { return false }
        let strippedLower = stripped.lowercased()
        guard !isWrappedInQuotes(strippedLower), !isUnledQuotedOrMetaSpeech(strippedLower) else { return false }
        if matchesExplicitCorrection(stripped, includeImplicitReplacement: false) != nil { return true }
        if case .correction = parseWaitOrRuko(stripped) { return true }
        return false
    }

    /// Returns whether the text starts with an explicit correction lead word (e.g. "actually", "instead", "darasal").
    package static func hasCorrectionLead(_ raw: String) -> Bool {
        guard let normalized = normalizeText(raw) else { return false }
        let pattern = nfc(#"^(?:actually|instead|darasal|nahi|nahin|balki|iske bajay|iski jagah|दरअसल|नहीं|बल्कि|इसके बजाय|इसकी जगह)\b"#)
        return normalized.range(of: pattern, options: .regularExpression) != nil
    }

    /// Parses English, Hindi, or Hinglish text into a typed `CommandIntent`.
    package static func parse(_ raw: String) -> CommandIntent {
        guard let original = normalizePreservingQuotedSpans(raw) else { return .unclear }
        let lower = original.lowercased()
        guard !isWrappedInQuotes(lower) else { return .unclear }
        let stripped = stripWakeWord(original)
        guard !stripped.isEmpty else { return .unclear }
        let strippedLower = stripped.lowercased()
        guard !isWrappedInQuotes(strippedLower), !isUnledQuotedOrMetaSpeech(strippedLower) else { return .unclear }

        // 1. Bare stop fast path
        if !containsQuotes(strippedLower), !isMetaSpeech(strippedLower), matchesBareStop(strippedLower) {
            return .stop
        }

        // 2. Single-clause intent
        let single = parseSingleClause(stripped)
        if single != .unclear { return single }

        // 3. Ordered compound clauses joined by and / aur / और
        if let compound = parseCompound(stripped) { return compound }

        return .unclear
    }

    // MARK: - Single Clause Parsing

    private static func parseSingleClause(_ text: String) -> CommandIntent {
        let lower = text.lowercased()
        let cleaned = lower.trimmingCharacters(in: trailingPunctuation)
        guard !cleaned.isEmpty, !isWrappedInQuotes(lower), !isUnledQuotedOrMetaSpeech(lower) else { return .unclear }

        let hasQuotesOrMeta = containsQuotes(lower) || isMetaSpeech(lower)
        if !hasQuotesOrMeta {
            if matchesBareStop(lower) { return .stop }
            if pausePhrases.contains(cleaned) { return .pause }
            if resumePhrases.contains(cleaned) { return .resume }

            // Reject negated non-correction commands before checking continueHere / stroke.
            if isNegatedControl(cleaned) { return .unclear }

            if continueHerePhrases.contains(cleaned) { return .continueHere }
        }

        // Wait / Ruko + follow-on (with or without punctuation)
        if let waitIntent = parseWaitOrRuko(text) { return waitIntent }

        // Redirect
        if let redirectMatch = text.firstMatch(of: #/^redirect(?:\s+to\s+|\s*[:,]\s*)(\S.*)$/#.ignoresCase()) {
            let tail = String(redirectMatch.1).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                return .correction(tail)
            }
        }

        // Strict stroke edit (never accepts quoted text or meta-speech)
        if !hasQuotesOrMeta, let stroke = parseStroke(lower) { return .stroke(stroke) }

        // Explicit mid-task correction ("Actually, ...", "Darasal ...", "use the other document", etc.)
        if let revised = matchesExplicitCorrection(text, includeImplicitReplacement: !hasQuotesOrMeta) {
            return .correction(revised)
        }

        return .unclear
    }

    // MARK: - Bare Stop & Negation & Quote Guards

    private static func matchesBareStop(_ lower: String) -> Bool {
        let trimmed = lower.trimmingCharacters(in: trailingPunctuation)
        guard !trimmed.isEmpty else { return false }
        if isNegatedStop(trimmed) { return false }
        if bareStopPhrases.contains(trimmed) { return true }
        let leadPattern = nfc(#"^(?:please|कृपया|no|nahi|nahin|नहीं)[ ,]+"#)
        let tailPattern = nfc(#"[ ,]+(?:now|please|अभी|abhi)$"#)
        let phrase = trimmed
            .replacingOccurrences(of: leadPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: tailPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: trailingPunctuation)
        guard !isNegatedStop(phrase) else { return false }
        return bareStopPhrases.contains(phrase)
    }

    private static func isNegatedStop(_ lower: String) -> Bool {
        let pattern = nfc(#"^(?:don'?t|do not)\s+(?:stop|cancel|abort|halt|pause)\b|^(?:mat|मत)\s+(?:ruko|roko|rukna|ruk|band|bandh|pause|रुको|रोको|रुकना|रुक|बंद|बन्द|पॉज़|पॉज)\b|^(?:ruko|roko|rukna|band|bandh|pause|रुको|रोको|रुकना|बंद|बन्द|पॉज़|पॉज)\s+(?:mat|मत)(?:\s+(?:karo|kar|करो|कर))?$"#)
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    private static func isNegatedControl(_ lower: String) -> Bool {
        if isNegatedStop(lower) { return true }
        if strokeSkipRestPhrases.contains(lower) { return false }
        let englishNeg = #"^(?:don'?t|do not)\s+(?:move|shift|nudge|put|make|draw|write|do|continue|resume|keep|pause|stop)\b"#
        if lower.range(of: englishNeg, options: .regularExpression) != nil { return true }
        let hindiNeg = nfc(#"(?:^|\s)(?:mat|मत)\s+(?:karo|kar|banao|hatao|khiskao|le\s+jao|rakh|rakho|jaari|jari|करो|कर|बनाओ|हटाओ|खिसकाओ|ले\s+जाओ|रखो|जारी)\b"#)
        if lower.range(of: hindiNeg, options: .regularExpression) != nil {
            // Bare "mat kar" / "mat karo" / "मत करो" already handled as bareStop above.
            return true
        }
        return false
    }

    private static func isWrappedInQuotes(_ lower: String) -> Bool {
        let trimmed = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.unicodeScalars.first else { return false }
        return quoteEdges.contains(first)
    }

    private static func containsQuotes(_ lower: String) -> Bool {
        let trimmed = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("\"") || trimmed.contains("“") || trimmed.contains("”")
            || trimmed.contains("«") || trimmed.contains("»") {
            return true
        }
        return isWrappedInQuotes(trimmed)
    }

    private static func isMetaSpeech(_ lower: String) -> Bool {
        let trimmed = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let metaLead = nfc(#"^(?:type|say|he said|she said|they said|i said|someone said|likho|bolo|usne kaha|type karo|लिखो|बोलो|उसने कहा|टाइप करो)\s+"#)
        if trimmed.range(of: metaLead, options: .regularExpression) != nil { return true }
        let metaTail = nfc(#"\s+(?:likho|type karo|लिखो|टाइप करो)[.!।॥?]*$"#)
        if trimmed.range(of: metaTail, options: .regularExpression) != nil { return true }
        return false
    }

    private static func hasExplicitCorrectionOrControlLead(_ lower: String) -> Bool {
        let pattern = nfc(#"^(?:no\s*,|redirect(?:\s+to\s+|\s*[:,])|(?:actually|instead|wait|hold on|pause|ruko|roko|ruk jao|ek minute|thoda ruko|darasal|nahi|nahin|balki|iske bajay|iski jagah|रुको|रोको|रुक जाओ|एक मिनट|थोड़ा रुको|दरअसल|नहीं|बल्कि|इसके बजाय|इसकी जगह)(?:\b|(?=\s|[,.:!—–\-।])))"#)
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    /// Rejects quoted commands and meta-speech unless introduced by an unquoted explicit correction lead
    /// (e.g. `Actually, type "Friday" instead`), whose payload remains opaque to control matching.
    private static func isUnledQuotedOrMetaSpeech(_ lower: String) -> Bool {
        if hasExplicitCorrectionOrControlLead(lower) { return false }
        return containsQuotes(lower) || isMetaSpeech(lower)
    }

    private static func isQuotedOrMetaSpeech(_ lower: String) -> Bool {
        containsQuotes(lower) || isMetaSpeech(lower)
    }

    private static func stripWakeWord(_ text: String) -> String {
        let pattern = nfc(#"^(?:(?:hey|ok|okay|हे|अरे)\s+)?(?:canopy|pip|कैनोपी|कैनेपी|पिप)[,.:!?।\s]+"#)
        guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
            return text
        }
        return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Wait / Ruko + Follow-on Correction

    private static let englishImperativeVerbs =
        "use|keep|make|draw|change|move|open|select|replace|skip|try|switch|pick|choose|write|put|send|save|close|delete|check|find|show|bold|italic|undo|redo|copy|paste|type|click|scroll|go|do|take|set|add|remove|rename|format|align"

    private static let hindiActionTailPattern = nfc(
        #"(?:कर\s*दो|करो|रखो|रख\s*दो|खोलो|खोल\s*दो|बनाओ|बदलो|बदल\s*दो|लगाओ|हटाओ|भेजो|चुनो|देखो|लो|ले\s*लो|दबाओ|कीजिए|करें|वाला|वाली|kar\s*do|kardo|karo|rakho|rakh\s*do|kholo|khol\s*do|banao|badlo|badal\s*do|lagao|hatao|bhejo|chuno|dekho|le\s*lo|dabao|wala|wali|instead)\s*[.!।॥?]*$"#
    )

    private static func parseWaitOrRuko(_ text: String) -> CommandIntent? {
        let leadWords = nfc(#"(?:wait|hold on|pause|ruko|roko|ruk jao|ek minute|thoda ruko|रुको|रोको|रुक जाओ|एक मिनट|थोड़ा रुको)"#)
        // 1. Explicit separator after lead word (e.g. "Wait, open Notes", "Wait — open Notes", "रुको, दूसरा डॉक्यूमेंट यूज़ करो।")
        let sepPattern = #"^\#(leadWords)\s*[,.:!—–\-।]\s*(\S.*)$"#
        if let range = text.range(of: sepPattern, options: [.regularExpression, .caseInsensitive]) {
            _ = range
            let prefixPattern = #"^\#(leadWords)\s*[,.:!—–\-।]\s*"#
            guard let prefixRange = text.range(of: prefixPattern, options: [.regularExpression, .caseInsensitive]) else {
                return nil
            }
            var tail = String(text[prefixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tail.isEmpty else { return nil }
            let tailLower = tail.lowercased()
            let tailClean = tailLower.trimmingCharacters(in: trailingPunctuation)
            let tailOpaque = containsQuotes(tailLower) || isMetaSpeech(tailLower)
            if !tailOpaque {
                if matchesBareStop(tailLower) { return .stop }
                if pausePhrases.contains(tailClean) || resumePhrases.contains(tailClean) { return .pause }
            }
            // Preserve existing "Wait, actually keep ..." -> "keep ..." normalization
            if let keepRange = tail.range(of: #"^(?:actually|instead)[,\s]+(?=keep\s+)"#,
                                          options: [.regularExpression, .caseInsensitive]) {
                tail = String(tail[keepRange.upperBound...])
            }
            return .correction(tail)
        }

        // 2. Missing punctuation (space only): e.g. "wait use the other document",
        //    "Canopy wait actually keep the latest five", "ruko dusra document use karo", "रुको दूसरा डॉक्यूमेंट यूज़ करो"
        let spacePrefixPattern = #"^\#(leadWords)\s+"#
        guard let prefixRange = text.range(of: spacePrefixPattern, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        var tail = String(text[prefixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else { return nil }
        let tailLower = tail.lowercased()
        let tailClean = tailLower.trimmingCharacters(in: trailingPunctuation)

        // Reject non-command continuations like "wait for the download", "wait a moment", "ruko mat", "रुको ज़रा"
        let nonCommandLead = nfc(#"^(?:for|until|till|a|an|the|here|there|mat|zara|jara|thoda|मत|ज़रा|जरा|थोड़ा)\b"#)
        if tailLower.range(of: nonCommandLead, options: .regularExpression) != nil { return nil }
        let tailOpaque = containsQuotes(tailLower) || isMetaSpeech(tailLower)
        if !tailOpaque {
            if pausePhrases.contains(tailClean) || resumePhrases.contains(tailClean) { return nil }
            if matchesBareStop(tailLower) { return .stop }
        }

        // Check if tail is a clear command/correction clause
        let correctionLead = nfc(#"^(?:actually|instead|darasal|nahi|nahin|balki|दरअसल|नहीं|बल्कि)\s+\S"#)
        let imperativeLead = #"^(?:\#(englishImperativeVerbs))\s+\S"#
        let isClearTail =
            tailLower.range(of: correctionLead, options: .regularExpression) != nil
            || tailLower.range(of: imperativeLead, options: .regularExpression) != nil
            || tailLower.range(of: hindiActionTailPattern, options: .regularExpression) != nil
            || (!tailOpaque && parseStroke(tailLower) != nil)

        guard isClearTail else { return nil }
        if let keepRange = tail.range(of: #"^(?:actually|instead)[,\s]+(?=keep\s+)"#,
                                      options: [.regularExpression, .caseInsensitive]) {
            tail = String(tail[keepRange.upperBound...])
        }
        return .correction(tail)
    }

    // MARK: - Explicit Mid-Task Corrections

    private static func matchesExplicitCorrection(_ text: String,
                                                  includeImplicitReplacement: Bool = true) -> String? {
        let lower = text.lowercased()
        let cleaned = lower.trimmingCharacters(in: trailingPunctuation)
        guard !cleaned.isEmpty, !isNegatedStop(cleaned) else { return nil }

        // "no, <tail>" -> return tail so LiveCorrectionCommand prefixes "Instead, "
        if let noRange = text.range(of: #"^no,\s*"#, options: [.regularExpression, .caseInsensitive]) {
            let tail = String(text[noRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { return tail }
        }

        // Explicit lead with comma: "Actually, ...", "Darasal, ...", "दरअसल, ...", "नहीं, ..."
        let commaLead = nfc(#"^(?:actually|instead|darasal|nahi|nahin|balki|iske bajay|iski jagah|दरअसल|नहीं|बल्कि|इसके बजाय|इसकी जगह)\s*,\s*\S"#)
        if lower.range(of: commaLead, options: .regularExpression) != nil {
            return text
        }

        // Explicit lead without comma + English imperative verb: "Actually use Friday", "Nahi use the other document"
        let verbLead = nfc(#"^(?:actually|instead|darasal|nahi|nahin|balki|दरअसल|नहीं|बल्कि)\s+(?:\#(englishImperativeVerbs))\s+\S"#)
        if lower.range(of: verbLead, options: .regularExpression) != nil {
            return text
        }

        // Explicit lead without comma + Hindi/Hinglish action suffix: "Darasal Friday kar do", "दरअसल शुक्रवार कर दो"
        let hindiLead = nfc(#"^(?:actually|instead|darasal|nahi|nahin|balki|दरअसल|नहीं|बल्कि)\s+.+\#(hindiActionTailPattern)"#)
        if lower.range(of: hindiLead, options: .regularExpression) != nil {
            return text
        }

        guard includeImplicitReplacement else { return nil }

        // Replacement phrasing without lead word (only gated on active/paused task at submission):
        // "use the other document", "dusra document use karo", "दूसरा डॉक्यूमेंट यूज़ करो"
        let englishReplace = #"^(?:use|open|select|pick|choose|try|switch to|take)\s+(?:the\s+)?(?:other|another|previous|next|different)\s+\S"#
        if lower.range(of: englishReplace, options: .regularExpression) != nil {
            return text
        }
        let hinglishReplace = #"^(?:dusra|doosra|dusri|doosri|alag|pichhla|pichla|agla)\s+\S.*\#(hindiActionTailPattern)"#
        if lower.range(of: hinglishReplace, options: .regularExpression) != nil {
            return text
        }
        let hindiReplace = nfc(#"^(?:दूसरा|दूसरी|अलग|पिछला|अगला)\s+\S.*\#(hindiActionTailPattern)"#)
        if lower.range(of: hindiReplace, options: .regularExpression) != nil {
            return text
        }

        return nil
    }

    // MARK: - Strict Stroke Edit Parsing

    private static func parseStroke(_ lower: String) -> StrokeEdit? {
        var text = lower.trimmingCharacters(in: trailingPunctuation)
        guard !text.isEmpty, !isNegatedControl(text) else { return nil }

        // Strip optional conversational lead words
        let leadPattern = nfc(#"^(?:actually|instead|now|please|and|oh|darasal|nahi|nahin|दरअसल|नहीं|अब|कृपया)\b\s*[,:]?\s*"#)
        while let range = text.range(of: leadPattern, options: .regularExpression), !range.isEmpty {
            text.removeSubrange(range)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        guard !text.isEmpty, !isNegatedControl(text) else { return nil }

        if strokeStopHerePhrases.contains(text) { return .stopHere }
        if strokeSkipRestPhrases.contains(text) { return .skipRest }

        // English shift & scale
        if let edit = parseEnglishStroke(text) { return edit }

        // Hindi / Hinglish shift & scale
        if let edit = parseIndicStroke(text) { return edit }

        return nil
    }

    private static func parseEnglishStroke(_ text: String) -> StrokeEdit? {
        let object = #"(?:it|that|this|the rest|the drawing|the text|the writing|the line|the shape)"#
        let amount = #"(?:a (?:little|bit|touch)(?: more)?|slightly|a lot|much|way|more|further|a little further)"#
        let direction = #"(left|right|up|down|higher|lower)"#
        let shift = try! Regex(
            #"^(?:(?:move|shift|put|nudge|draw|write)\s+\#(object)\s+)?(?:(\#(amount))\s+)?(?:(?:to|towards)\s+the\s+)?\#(direction)(?:\s+(\#(amount)))?$"#)
        if let match = text.wholeMatch(of: shift) {
            guard let word = match.output[2].substring.map(String.init) else { return nil }
            let lead = match.output[1].substring.map(String.init)
            let tail = match.output[3].substring.map(String.init)
            // A bare direction ("left") is too ambiguous to steer the pen.
            if match.output[0].substring?.split(separator: " ").count == 1 { return nil }
            let dir: StrokeEdit.Direction = switch word {
            case "left": .left
            case "right": .right
            case "up", "higher": .up
            default: .down
            }
            return .shift(dir, amountFor(lead ?? tail))
        }

        let size = try! Regex(
            #"^(?:(?:make|draw|write)\s+\#(object)\s+)?(?:(\#(amount))\s+)?(bigger|larger|smaller|tinier)(?:\s+(\#(amount)))?$"#)
        if let match = text.wholeMatch(of: size), let word = match.output[2].substring {
            let lead = match.output[1].substring.map(String.init)
            let tail = match.output[3].substring.map(String.init)
            return .scale(grow: word == "bigger" || word == "larger", amountFor(lead ?? tail))
        }
        return nil
    }

    private static func parseIndicStroke(_ text: String) -> StrokeEdit? {
        let object = nfc(#"(?:ise|isko|isey|isse|ye|yeh|drawing(?:\s+ko)?|line(?:\s+ko)?|baaki(?:\s+ko)?|baki(?:\s+ko)?|shape(?:\s+ko)?|इसे|इसको|यह|ये|ड्राइंग(?:\s+को)?|लाइन(?:\s+को)?|बाकी(?:\s+को)?|आकृति(?:\s+को)?)"#)
        let amount = nfc(#"(?:thoda\s+sa|thoda\s+aur|thoda|zara\s+sa|zara|jara\s+sa|jara|halka\s+sa|halka|bahut\s+zyada|bahut|bohot|kaafi|kafi|zyada|jyada|aur|थोड़ा\s+सा|थोड़ा\s+और|थोड़ा|ज़रा\s+सा|ज़रा|जरा\s+सा|जरा|हल्का\s+सा|हल्का|बहुत\s+ज़्यादा|बहुत|काफ़ी|काफी|ज़्यादा|ज्यादा|और)"#)
        let direction = nfc(#"(?:baayi\s+taraf|bayi\s+taraf|baayen|bayen|baaye|baye|left\s+side|left\s+mein|left\s+me|left|daayi\s+taraf|dayi\s+taraf|daayen|dayen|daaye|daye|right\s+side|right\s+mein|right\s+me|right|upar|oopar|neeche|niche|बाईं\s+तरफ|बाईं\s+ओर|बाएँ|बाएं|बायें|लेफ्ट|दाईं\s+तरफ|दाईं\s+ओर|दाएँ|दाएं|दायें|राइट|ऊपर|नीचे)"#)
        let verb = nfc(#"(?:kar\s+do|kardo|karo|le\s+jao|khiska\s+do|khiskao|sarkao|rakh\s+do|rakho|banao|कर\s+दो|करो|ले\s+जाओ|खिसका\s+दो|खिसकाओ|सरकाओ|रख\s+दो|रखो|बनाओ)"#)

        let shiftRegex = try! Regex(
            #"^(?:(\#(object))\s+)?(?:(\#(amount))\s+)?(\#(direction))(?:\s+(\#(amount)))?(?:\s+(\#(verb)))?$"#
        )
        if let match = text.wholeMatch(of: shiftRegex),
           let dirWord = match.output[3].substring.map(String.init) {
            let obj = match.output[1].substring
            let leadAmt = match.output[2].substring.map(String.init)
            let tailAmt = match.output[4].substring.map(String.init)
            let tailVerb = match.output[5].substring
            // A bare direction ("ऊपर", "upar", "left") without object, amount, or verb is too ambiguous.
            if obj == nil && leadAmt == nil && tailAmt == nil && tailVerb == nil { return nil }
            let dir = directionFor(dirWord)
            return .shift(dir, amountFor(leadAmt ?? tailAmt))
        }

        let growWord = nfc(#"(?:badaa|bada|badi|bigger|larger|बड़ा|बड़ी)"#)
        let shrinkWord = nfc(#"(?:chhota|chota|chhoti|choti|smaller|tinier|छोटा|छोटी)"#)
        let sizeWord = "(?:\(growWord)|\(shrinkWord))"
        let sizeRegex = try! Regex(
            #"^(?:(\#(object))\s+)?(?:(\#(amount))\s+)?(\#(sizeWord))(?:\s+(\#(amount)))?(?:\s+(\#(verb)))?$"#
        )
        if let match = text.wholeMatch(of: sizeRegex),
           let word = match.output[3].substring.map(String.init) {
            let obj = match.output[1].substring
            let leadAmt = match.output[2].substring.map(String.init)
            let tailAmt = match.output[4].substring.map(String.init)
            let tailVerb = match.output[5].substring
            // Bare Hindi adjective like "बड़ा" or "छोटा" alone without verb/amount/object is ambiguous unless English "bigger"/"smaller"
            let isBareIndic = (obj == nil && leadAmt == nil && tailAmt == nil && tailVerb == nil)
                && !["bigger", "larger", "smaller", "tinier"].contains(word)
            if isBareIndic { return nil }
            let grow = word.range(of: "^(?:\(growWord))$", options: .regularExpression) != nil
            return .scale(grow: grow, amountFor(leadAmt ?? tailAmt))
        }

        // Direct verbs like "बढ़ाओ" / "badhao"
        let growVerbRegex = try! Regex(
            nfc(#"^(?:(\#(object))\s+)?(?:(\#(amount))\s+)?(?:badhao|बढ़ाओ)$"#)
        )
        if let match = text.wholeMatch(of: growVerbRegex) {
            let amt = match.output[2].substring.map(String.init)
            return .scale(grow: true, amountFor(amt))
        }

        return nil
    }

    private static func directionFor(_ word: String) -> StrokeEdit.Direction {
        switch word {
        case "left", "left side", "left mein", "left me",
             "baayen", "bayen", "baaye", "baye", "baayi taraf", "bayi taraf",
             nfc("बाएँ"), nfc("बाएं"), nfc("बायें"), nfc("बाईं तरफ"), nfc("बाईं ओर"), nfc("लेफ्ट"):
            return .left
        case "right", "right side", "right mein", "right me",
             "daayen", "dayen", "daaye", "daye", "daayi taraf", "dayi taraf",
             nfc("दाएँ"), nfc("दाएं"), nfc("दायें"), nfc("दाईं तरफ"), nfc("दाईं ओर"), nfc("राइट"):
            return .right
        case "up", "higher", "upar", "oopar", nfc("ऊपर"):
            return .up
        default:
            return .down
        }
    }

    private static func amountFor(_ phrase: String?) -> StrokeEdit.Amount {
        guard let phrase else { return .normal }
        if phrase.hasPrefix("a little") || phrase.hasPrefix("a bit") || phrase.hasPrefix("a touch")
            || phrase == "slightly"
            || phrase.hasPrefix("thoda") || phrase.hasPrefix("zara") || phrase.hasPrefix("jara")
            || phrase.hasPrefix("halka")
            || phrase.hasPrefix(nfc("थोड़ा")) || phrase.hasPrefix(nfc("ज़रा"))
            || phrase.hasPrefix(nfc("जरा")) || phrase.hasPrefix(nfc("हल्का")) {
            return .small
        }
        if ["a lot", "much", "way", "bahut", "bohot", "kaafi", "kafi", "zyada", "jyada", "bahut zyada",
            nfc("बहुत"), nfc("काफ़ी"), nfc("काफी"), nfc("ज़्यादा"), nfc("ज्यादा"), nfc("बहुत ज़्यादा")].contains(phrase) {
            return .large
        }
        return .normal
    }

    // MARK: - Ordered Compound Clauses (and / aur / और)

    private static func parseCompound(_ text: String) -> CommandIntent? {
        let separator = nfc(#"(?:,\s*|\s+)(?:and|aur|और)\s+"#)
        let parts = splitByRegex(text, pattern: separator)
        guard parts.count >= 2, parts.count <= 4 else { return nil }

        var intents: [CommandIntent] = []
        var hasPrimaryIntent = false

        for rawPart in parts {
            let clause = rawPart.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            guard !clause.isEmpty, !isQuotedOrMetaSpeech(clause.lowercased()) else { return nil }
            let single = parseSingleClause(clause)
            if single != .unclear {
                hasPrimaryIntent = true
                intents.append(single)
            } else if isFollowOnActionClause(clause) {
                intents.append(.correction(clause))
            } else {
                return nil
            }
        }

        guard hasPrimaryIntent else { return nil }
        return .compound(intents)
    }

    private static func isFollowOnActionClause(_ clause: String) -> Bool {
        let lower = clause.lowercased().trimmingCharacters(in: trailingPunctuation)
        guard !lower.isEmpty, !isNegatedControl(lower), !isQuotedOrMetaSpeech(lower) else { return false }
        let englishAction = #"^(?:\#(englishImperativeVerbs))\s+\S"#
        if lower.range(of: englishAction, options: .regularExpression) != nil { return true }
        if lower.range(of: hindiActionTailPattern, options: .regularExpression) != nil { return true }
        return false
    }

    private static func splitByRegex(_ text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return [text]
        }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return [text] }
        var result: [String] = []
        var lastEnd = 0
        for match in matches {
            let range = NSRange(location: lastEnd, length: match.range.location - lastEnd)
            result.append(nsText.substring(with: range))
            lastEnd = match.range.location + match.range.length
        }
        let tailRange = NSRange(location: lastEnd, length: nsText.length - lastEnd)
        result.append(nsText.substring(with: tailRange))
        return result
    }
}
