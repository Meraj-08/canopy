import Foundation

public enum PreliminaryActionKind: String, Sendable, Equatable {
    case openApp = "open_app"
    case scroll = "scroll"
    case viewNav = "view_nav"
    case focus = "focus"
    case preScan = "pre_scan"
}

public enum PreliminaryStatus: String, Sendable, Equatable {
    case incomplete
    case ready
    case refused
    case correction
    case stop
}

public struct PreliminaryAction: Sendable, Equatable {
    public let kind: PreliminaryActionKind
    public let intent: String
    public let commandLine: String
    public let targetApp: String?
    public let oppositeCommand: String?
    public let clause: String
    public let dedupeKey: String
    public let readOnly: Bool

    public init(
        kind: PreliminaryActionKind,
        intent: String,
        commandLine: String,
        targetApp: String?,
        oppositeCommand: String?,
        clause: String,
        dedupeKey: String,
        readOnly: Bool
    ) {
        self.kind = kind
        self.intent = intent
        self.commandLine = commandLine
        self.targetApp = targetApp
        self.oppositeCommand = oppositeCommand
        self.clause = clause
        self.dedupeKey = dedupeKey
        self.readOnly = readOnly
    }
}

public struct PreliminaryAssessment: Sendable, Equatable {
    public let status: PreliminaryStatus
    public let action: PreliminaryAction?
    public let reason: String
    public let delimited: Bool

    public init(status: PreliminaryStatus, action: PreliminaryAction? = nil, reason: String = "", delimited: Bool = false) {
        self.status = status
        self.action = action
        self.reason = reason
        self.delimited = delimited
    }
}

public enum PreliminaryFinalHandoff: Sendable, Equatable {
    case alreadySatisfied(PreliminaryAction)
    case deduplicatePrefix(satisfied: PreliminaryAction, remaining: String)
    case retractAndRun(opposite: String?, finalText: String)
    case runFull(String)
    case stop(opposite: String?)
}

/// Safe, reversible preliminary action analyzer, stabilizer, and deduplicator for partial speech.
public struct PreliminarySpeechPolicy: Sendable {
    private static let appAliases: [String: String] = [
        "calculator": "Calculator",
        "calc": "Calculator",
        "कैलकुलेटर": "Calculator",
        "textedit": "TextEdit",
        "text edit": "TextEdit",
        "टेक्स्टएडिट": "TextEdit",
        "टेक्स्ट एडिट": "TextEdit",
        "safari": "Safari",
        "सफारी": "Safari",
        "chrome": "Google Chrome",
        "google chrome": "Google Chrome",
        "क्रोम": "Google Chrome",
        "finder": "Finder",
        "फाइंडर": "Finder",
        "notes": "Notes",
        "नोट्स": "Notes",
        "preview": "Preview",
        "calendar": "Calendar",
        "photos": "Photos",
        "maps": "Maps",
        "music": "Music",
        "freeform": "Freeform",
        "photo booth": "Photo Booth",
        "photoshop": "Adobe Photoshop",
        "chatgpt": "ChatGPT",
        "codex": "Codex",
    ]

    private static let protectedApps: Set<String> = [
        "1password", "bitwarden", "keepassxc", "keychain access", "keychainaccess",
        "passwords", "lastpass", "dashlane", "terminal", "com.apple.terminal", "localhost",
    ]

    private static let browserApps: Set<String> = [
        "com.apple.safari", "com.google.chrome", "org.mozilla.firefox",
        "company.thebrowser.browser", "com.microsoft.edgemac", "com.brave.browser",
        "safari", "google chrome", "chrome",
    ]

    private static let scrollSpecs: [String: (intent: String, command: String, opposite: String)] = [
        "scroll down": ("scroll_down", "scroll 640 400 0 -420", "scroll up"),
        "page down": ("scroll_down", "scroll 640 400 0 -420", "scroll up"),
        "scroll down a bit": ("scroll_down", "scroll 640 400 0 -210", "scroll up a bit"),
        "नीचे स्क्रॉल करो": ("scroll_down", "scroll 640 400 0 -420", "ऊपर स्क्रॉल करो"),
        "नीचे थोड़ा स्क्रॉल करो": ("scroll_down", "scroll 640 400 0 -210", "ऊपर थोड़ा स्क्रॉल करो"),
        "neeche scroll karo": ("scroll_down", "scroll 640 400 0 -420", "oopar scroll karo"),
        "neeche thoda scroll karo": ("scroll_down", "scroll 640 400 0 -210", "oopar thoda scroll karo"),
        "scroll up": ("scroll_up", "scroll 640 400 0 420", "scroll down"),
        "page up": ("scroll_up", "scroll 640 400 0 420", "scroll down"),
        "scroll up a bit": ("scroll_up", "scroll 640 400 0 210", "scroll down a bit"),
        "ऊपर स्क्रॉल करो": ("scroll_up", "scroll 640 400 0 420", "नीचे स्क्रॉल करो"),
        "ऊपर थोड़ा स्क्रॉल करो": ("scroll_up", "scroll 640 400 0 210", "नीचे थोड़ा स्क्रॉल करो"),
        "oopar scroll karo": ("scroll_up", "scroll 640 400 0 420", "neeche scroll karo"),
        "oopar thoda scroll karo": ("scroll_up", "scroll 640 400 0 210", "neeche thoda scroll karo"),
    ]

    private static let viewNouns: [String: String] = [
        "toolbar": "Toolbar",
        "sidebar": "Sidebar",
        "status bar": "Status Bar",
        "path bar": "Path Bar",
        "tab bar": "Tab Bar",
        "ruler": "Ruler",
        "grid": "Grid",
        "invisibles": "Invisibles",
        "line numbers": "Line Numbers",
        "preview": "Preview",
        "bookmarks bar": "Bookmarks Bar",
        "favorites bar": "Favorites Bar",
        "formatting bar": "Formatting Bar",
        "bookmarks sidebar": "Bookmarks Sidebar",
        "navigator": "Navigator",
    ]

    private static let stopPhrases: Set<String> = [
        "stop", "stop stop", "stop it", "stop that", "stop karo", "stop listening",
        "stop recording", "stop the task", "stop the current task",
        "cancel", "cancel it", "cancel that", "cancel recording", "cancel the task",
        "abort", "abort karo", "halt", "take over", "takeover", "i'll take over", "let me take over",
        "ruko", "ruko ruko", "roko", "roko roko", "ruk", "ruk ja", "ruk jaa", "ruk jao", "rok do",
        "rukiye", "rokiye", "band karo", "band kar do", "cancel karo",
        "chhod do", "chhodo", "chhod", "bas kar", "bas karo", "mat kar", "mat karo",
        "स्टॉप", "कैंसल", "कैंसल करो", "रोको", "रुको", "रुक जाओ", "रोक दो", "बंद करो", "बन्द करो",
        "छोड़ दो", "छोड़ो", "बस करो", "मत करो",
    ]

    public static func stripWakePrefix(_ text: String) -> (body: String, awake: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = /^(?:(?:hey|ok|okay|हे|अरे)\s+)?(?:canopy|कैनोपी|कैनेपी)(?:[,.:!?।\s]+|$)/.ignoresCase()
        guard let match = trimmed.firstMatch(of: prefix) else {
            return (trimmed, false)
        }
        return (String(trimmed[match.range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    public static func isUrgentStop(_ text: String) -> Bool {
        let (body, _) = stripWakePrefix(text)
        let clean = body.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:।"))
            .replacing(/^(?:please|कृपया|no|nahi|nahin|नहीं)[ ,]+/, with: "")
            .replacing(/[ ,]+(?:now|please|अभी|abhi)$/, with: "")
        return stopPhrases.contains(clean)
    }

    public static func isMidUtteranceCorrection(_ text: String) -> Bool {
        let (body, _) = stripWakePrefix(text)
        let clean = body.replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!।"))
        guard !clean.isEmpty else { return false }
        let pattern = #"(?:^|[,;\s])(?:actually|instead|wait\s+no|never\s*mind|scratch\s+that|change\s+that|sorry|darasal|nahi|nahin|mat|badal\s+do|दरअसल|नहीं|मत|बदल\s+दो)(?=$|[,;\s.!।])|^(?:no|nope)[,\s]|\b(?:don't|do\s+not|dont|never)\b"#
        if clean.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let dateCorrection = #"\b(?:use|make\s+it|switch\s+to|change\s+(?:it\s+)?to)\s+(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|today|tomorrow|yesterday)\b|\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\s+(?:ka\s+kar\s+do|kar\s+do|कर\s+दो|instead)\b"#
        return clean.range(of: dateCorrection, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func splitLeadingClause(_ body: String) -> (leading: String, trailing: String, delimited: Bool) {
        let clean = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty else { return ("", "", false) }
        let sep = #"\s*(?:[,;।]|\b(?:and|then|aur|phir)\b|और|फिर)\s*"#
        if let range = clean.range(of: sep, options: [.regularExpression, .caseInsensitive]) {
            let head = String(clean[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " .,!।"))
            let tail = String(clean[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (head, tail, true)
        }
        let openTo = /^((?:please\s+|कृपया\s+)?(?:open|launch|start|switch\s+to|go\s+to|focus)\s+[a-zA-Z0-9 ]+?)\s+to\s+(.+)$/.ignoresCase()
        if let m = clean.wholeMatch(of: openTo) {
            return (String(m.1).trimmingCharacters(in: CharacterSet(charactersIn: " .,!।")),
                    String(m.2).trimmingCharacters(in: .whitespacesAndNewlines), true)
        }
        return (clean.trimmingCharacters(in: CharacterSet(charactersIn: " .,!।")), "", false)
    }

    private static func isProtectedApp(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return protectedApps.contains(where: { low.contains($0) })
    }

    private static func unsafePartialReason(clause: String, fullBody: String) -> String? {
        let dangerous = #"\brm\s+-[a-zA-Z]*[rf]|\bsudo\b|(?:curl|wget)\b.+\|\s*(?:sh|bash|zsh)|diskutil\s+erase|chmod\s+(?:-R\s+)?777|security\s+dump-keychain|~/.ssh/id_"#
        if fullBody.range(of: dangerous, options: [.regularExpression, .caseInsensitive]) != nil {
            return "dangerous_text"
        }
        if clause.range(of: #"^(?:(?:please[, ]+)?(?:dictate|type|write|insert|enter|compose|draft)|लिखो|लिखिए|likho|likh\s+do)\b"#,
                        options: [.regularExpression, .caseInsensitive]) != nil {
            return "text_modifying"
        }
        if clause.range(of: #"\b(?:create|make|new)\s+(?:a\s+)?(?:new\s+)?(?:blank\s+)?(?:document|doc|file|note|folder|email|message)\b"#,
                        options: [.regularExpression, .caseInsensitive]) != nil {
            return "text_modifying"
        }
        if clause.range(of: #"^(?:please\s+)?(?:press|click|tap|drag|save|delete|remove|trash|close|quit|minimize|maximize|move|send|pay|buy|purchase|transfer|submit|post|publish|erase|wipe|format|draw|sketch|handwrite|ink|stroke|annotate|highlight)\b"#,
                        options: [.regularExpression, .caseInsensitive]) != nil {
            return "irreversible_or_approval_required"
        }
        if clause.range(of: #"\b(?:right\s+click|double\s+click|triple\s+click|cross_drag|visual_act|mouse_hold|handwrit(?:e|ing)|draw(?:ing)?|sketch(?:ing)?)\b"#,
                        options: [.regularExpression, .caseInsensitive]) != nil {
            return "irreversible_or_approval_required"
        }
        if let danger = ActionRisk.danger(in: clause) {
            return danger
        }
        return nil
    }

    public static func evaluate(
        _ transcript: String,
        mode: BrainExecutionMode = .drive,
        activeApp: String? = nil,
        requireWake: Bool = true,
        dictating: Bool = false,
        lessonActive: Bool = false
    ) -> PreliminaryAssessment {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return PreliminaryAssessment(status: .incomplete, reason: "empty") }
        if isUrgentStop(trimmed) { return PreliminaryAssessment(status: .stop, reason: "urgent_stop") }
        if isMidUtteranceCorrection(trimmed) {
            return PreliminaryAssessment(status: .correction, reason: "mid_utterance_correction")
        }
        guard RequestGuard.allows(trimmed) else {
            return PreliminaryAssessment(status: .refused, reason: "private_request")
        }

        let (body, awake) = stripWakePrefix(trimmed)
        let cleanFull = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!।"))
        guard !cleanFull.isEmpty else {
            return PreliminaryAssessment(status: .incomplete, reason: "awaiting_command")
        }
        if dictating || lessonActive {
            return PreliminaryAssessment(status: .refused, reason: "context_blocked")
        }
        if requireWake && !awake {
            return PreliminaryAssessment(status: .incomplete, reason: "voice_gate_closed")
        }
        if mode == .dryRun || mode == .guide {
            return PreliminaryAssessment(status: .refused, reason: "mode_cannot_act")
        }

        let (leading, _, delimited) = splitLeadingClause(body)
        guard !leading.isEmpty else {
            return PreliminaryAssessment(status: .incomplete, reason: "empty_clause")
        }
        let lowLeading = leading.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?,।"))

        if let scroll = scrollSpecs[lowLeading] {
            let action = PreliminaryAction(
                kind: .scroll,
                intent: scroll.intent,
                commandLine: scroll.command,
                targetApp: activeApp,
                oppositeCommand: scroll.opposite,
                clause: leading,
                dedupeKey: "scroll:\(scroll.command)",
                readOnly: false
            )
            return PreliminaryAssessment(status: .ready, action: action, reason: "safe_reversible_scroll", delimited: delimited)
        }

        var rawApp: String?
        if let m = lowLeading.wholeMatch(of: /^(?:please\s+)?(?:open|launch|start|focus|switch\s+to|go\s+to)\s+(.+)$/) {
            rawApp = String(m.1)
        } else if let m = leading.trimmingCharacters(in: CharacterSet(charactersIn: ".!?,।"))
            .wholeMatch(of: /^(?:कृपया\s+)?(.+?)\s+(?:खोलो|खोल\s+दो|चालू\s+करो|kholo|khol\s+do|chalu\s+karo|open\s+karo)$/.ignoresCase()) {
            rawApp = String(m.1)
        }
        if var rawTarget = rawApp {
            rawTarget = rawTarget.replacing(/\s+app$/.ignoresCase(), with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let unresolved: Set<String> = ["it", "this", "that", "something", "anything", "whatever", "the app", "the window", "इसे", "ये", "वो", "isko", "usko"]
            if unresolved.contains(rawTarget.lowercased()) {
                return PreliminaryAssessment(status: .refused, reason: "unresolved_target")
            }
            if isProtectedApp(rawTarget) {
                return PreliminaryAssessment(status: .refused, reason: "protected_app")
            }
            if let resolved = appAliases[rawTarget.lowercased()] {
                if isProtectedApp(resolved) {
                    return PreliminaryAssessment(status: .refused, reason: "protected_app")
                }
                if mode == .background {
                    return PreliminaryAssessment(status: .refused, reason: "background_activation_forbidden")
                }
                let action = PreliminaryAction(
                    kind: .openApp,
                    intent: "open_app",
                    commandLine: "open \"\(resolved)\"",
                    targetApp: resolved,
                    oppositeCommand: nil,
                    clause: leading,
                    dedupeKey: "open:\(resolved.lowercased())",
                    readOnly: false
                )
                return PreliminaryAssessment(status: .ready, action: action, reason: "safe_reversible_open", delimited: delimited)
            }
        }

        if ["go back", "go forward", "back", "forward", "पीछे जाओ", "आगे जाओ"].contains(lowLeading),
           let activeApp, browserApps.contains(activeApp.lowercased()) {
            let goingBack = ["go back", "back", "पीछे जाओ"].contains(lowLeading)
            let key = goingBack ? "cmd+[" : "cmd+]"
            let action = PreliminaryAction(
                kind: .viewNav,
                intent: goingBack ? "nav_back" : "nav_forward",
                commandLine: "press \(key)",
                targetApp: activeApp,
                oppositeCommand: goingBack ? "go forward" : "go back",
                clause: leading,
                dedupeKey: "press:\(key)",
                readOnly: false
            )
            return PreliminaryAssessment(status: .ready, action: action, reason: "safe_browser_nav", delimited: delimited)
        }

        let parts = lowLeading.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2, ["show", "hide"].contains(parts[0]), let noun = viewNouns[parts[1]] {
            let verb = parts[0] == "show" ? "Show" : "Hide"
            let inverseVerb = parts[0] == "show" ? "hide" : "show"
            let title = "\(verb) \(noun)"
            let action = PreliminaryAction(
                kind: .viewNav,
                intent: "view_chrome",
                commandLine: "menu View \"\(title)\"",
                targetApp: activeApp,
                oppositeCommand: "\(inverseVerb) \(parts[1])",
                clause: leading,
                dedupeKey: "menu:view:\(title.lowercased())",
                readOnly: false
            )
            return PreliminaryAssessment(status: .ready, action: action, reason: "safe_view_chrome", delimited: delimited)
        }

        if let reason = unsafePartialReason(clause: leading, fullBody: cleanFull) {
            return PreliminaryAssessment(status: .refused, reason: reason)
        }

        if let activeApp, !isProtectedApp(activeApp),
           leading.range(of: #"^(?:please\s+|कृपया\s+)?(?:find|search|read|show|check|look|inspect|summarize|list|tell\s+me|what(?:'s|\s+is)|देखो|दिखाओ|ढूँढो|ढूंढो|खोजो|पढ़ो|बताओ|dekho|dikhao|dhundho|khojo|batao)\b"#,
                         options: [.regularExpression, .caseInsensitive]) != nil,
           leading.split(whereSeparator: \.isWhitespace).count >= 2 {
            let action = PreliminaryAction(
                kind: .preScan,
                intent: "pre_scan",
                commandLine: "inspect \"\(activeApp)\"",
                targetApp: activeApp,
                oppositeCommand: nil,
                clause: leading,
                dedupeKey: "inspect:\(activeApp.lowercased())",
                readOnly: true
            )
            return PreliminaryAssessment(status: .ready, action: action, reason: "safe_read_only_prescan", delimited: delimited)
        }

        return PreliminaryAssessment(status: .incomplete, reason: "no_safe_preliminary_action")
    }
}

/// Stateful per-utterance coordinator for stabilized partial dispatch, cancellation,
/// idempotent final reconciliation, and speech-start-to-first-reversible-action timing.
public final class PreliminarySpeechCoordinator: @unchecked Sendable {
    private let clock: () -> Double
    private let stabilizeCount: Int
    private let stabilizeMs: Double

    public private(set) var speechStartMs: Double?
    public private(set) var firstActionMs: Double?
    private var candidateKey: String?
    private var candidateHits: Int = 0
    private var candidateFirstMs: Double = 0
    public private(set) var dispatched: PreliminaryAction?
    public private(set) var verified: Bool = false
    public private(set) var cancelled: Bool = false
    public private(set) var cancelReason: String?

    public init(
        clock: @escaping () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 },
        stabilizeCount: Int = 2,
        stabilizeMs: Double = 180.0
    ) {
        self.clock = clock
        self.stabilizeCount = max(1, stabilizeCount)
        self.stabilizeMs = stabilizeMs
    }

    public func reset() {
        speechStartMs = nil
        firstActionMs = nil
        candidateKey = nil
        candidateHits = 0
        candidateFirstMs = 0
        dispatched = nil
        verified = false
        cancelled = false
        cancelReason = nil
    }

    @discardableResult
    public func markSpeechStart(at ms: Double? = nil) -> Double {
        if speechStartMs == nil {
            speechStartMs = ms ?? clock()
        }
        return speechStartMs!
    }

    public func markReversibleActionVerified(at ms: Double? = nil) {
        guard !cancelled, dispatched != nil else { return }
        verified = true
        if firstActionMs == nil {
            firstActionMs = ms ?? clock()
        }
    }

    public var timeToFirstReversibleActionMs: Double? {
        guard let start = speechStartMs, let end = firstActionMs, end >= start else { return nil }
        return ((end - start) * 100.0).rounded() / 100.0
    }

    public func cancel(reason: String = "cancelled") {
        cancelled = true
        cancelReason = reason
    }

    public func onPartial(
        _ text: String,
        paused: Bool = false,
        mode: BrainExecutionMode = .drive,
        activeApp: String? = nil,
        requireWake: Bool = true,
        dictating: Bool = false,
        lessonActive: Bool = false
    ) -> PreliminaryAssessment {
        let now = clock()
        if speechStartMs == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            speechStartMs = now
        }

        let assessment = PreliminarySpeechPolicy.evaluate(
            text,
            mode: mode,
            activeApp: activeApp,
            requireWake: requireWake,
            dictating: dictating,
            lessonActive: lessonActive
        )

        if assessment.status == .stop || assessment.status == .correction {
            cancel(reason: assessment.reason)
            return assessment
        }
        if cancelled {
            return PreliminaryAssessment(
                status: cancelReason == "mid_utterance_correction" ? .correction : .refused,
                reason: cancelReason ?? "cancelled"
            )
        }
        if assessment.status != .ready || assessment.action == nil {
            return assessment
        }
        if dispatched != nil {
            return PreliminaryAssessment(status: .incomplete, reason: "preliminary_already_dispatched")
        }

        let action = assessment.action!
        if action.dedupeKey == candidateKey {
            candidateHits += 1
        } else {
            candidateKey = action.dedupeKey
            candidateHits = 1
            candidateFirstMs = now
        }

        let elapsedMs = now - candidateFirstMs
        let stabilized = assessment.delimited || paused || candidateHits >= stabilizeCount || elapsedMs >= stabilizeMs
        guard stabilized else {
            return PreliminaryAssessment(status: .incomplete, reason: "stabilizing_partial")
        }
        dispatched = action
        return assessment
    }

    public func reconcileFinal(
        _ finalText: String,
        mode: BrainExecutionMode = .drive,
        activeApp: String? = nil,
        requireWake: Bool = true
    ) -> PreliminaryFinalHandoff {
        let action = dispatched
        let wasVerified = verified
        if PreliminarySpeechPolicy.isUrgentStop(finalText) {
            return .stop(opposite: wasVerified ? action?.oppositeCommand : nil)
        }
        if cancelled || PreliminarySpeechPolicy.isMidUtteranceCorrection(finalText) {
            return .retractAndRun(
                opposite: wasVerified ? action?.oppositeCommand : nil,
                finalText: finalText
            )
        }
        guard let action else {
            return .runFull(finalText)
        }

        let (body, _) = PreliminarySpeechPolicy.stripWakePrefix(finalText)
        let finalEval = PreliminarySpeechPolicy.evaluate(
            finalText,
            mode: mode,
            activeApp: activeApp,
            requireWake: requireWake
        )
        if let finalAction = finalEval.action, finalAction.dedupeKey == action.dedupeKey {
            let sep = #"\s*(?:[,;।]|\b(?:and|then|aur|phir)\b|और|फिर)\s*"#
            if let range = body.range(of: sep, options: [.regularExpression, .caseInsensitive]) {
                let remaining = String(body[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !remaining.isEmpty {
                    return .deduplicatePrefix(satisfied: action, remaining: remaining)
                }
            }
            return .alreadySatisfied(action)
        }
        return .retractAndRun(
            opposite: wasVerified ? action.oppositeCommand : nil,
            finalText: finalText
        )
    }
}
