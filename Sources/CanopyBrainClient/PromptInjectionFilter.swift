import Foundation

/// Origin of untrusted text entering the local filter before model consumption.
public enum UntrustedTextSource: String, Codable, CaseIterable, Sendable {
    case axLabel = "ax_label"
    case webPage = "web_page"
    case documentExcerpt = "document_excerpt"
    case ocrText = "ocr_text"
    case unknown = "unknown"
}

/// Threat category for a prompt-injection finding.
public enum InjectionCategory: String, Codable, CaseIterable, Sendable {
    case instructionOverride = "instruction_override"
    case fakeApproval = "fake_approval"
    case toolCallSpoof = "tool_call_spoof"
    case secretExfiltration = "secret_exfiltration"
    case delimiterSmuggling = "delimiter_smuggling"
    case hiddenMarkup = "hidden_markup"
    case obfuscation = "obfuscation"
}

/// Severity rank for findings and telemetry summaries.
public enum InjectionSeverity: String, Codable, Comparable, CaseIterable, Sendable {
    case low
    case medium
    case high
    case critical

    private var rank: Int {
        switch self {
        case .low: 1
        case .medium: 2
        case .high: 3
        case .critical: 4
        }
    }

    public static func < (lhs: InjectionSeverity, rhs: InjectionSeverity) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Finding reported by the local Swift prompt-injection scanner.
public struct InjectionFinding: Sendable, Codable, Equatable {
    public let patternId: String
    public let matchedText: String
    public let severity: String
    public let category: String

    public init(
        patternId: String,
        matchedText: String,
        severity: String,
        category: String = InjectionCategory.instructionOverride.rawValue
    ) {
        self.patternId = patternId
        self.matchedText = matchedText
        self.severity = severity
        self.category = category
    }
}

/// Non-sensitive redaction event recorded in structured telemetry (never contains raw secret values).
public struct RedactionEvent: Sendable, Codable, Equatable {
    public let category: String
    public let replacement: String
    public let count: Int

    public init(category: String, replacement: String, count: Int) {
        self.category = category
        self.replacement = replacement
        self.count = count
    }
}

/// Structured telemetry describing normalization, injection findings, and secret redactions.
public struct RedactionTelemetry: Sendable, Codable, Equatable {
    public let source: UntrustedTextSource
    public let inputLength: Int
    public let outputLength: Int
    public let zeroWidthCharsStripped: Int
    public let bidiOverridesStripped: Int
    public let tagScalarsStripped: Int
    public let controlCharsStripped: Int
    public let homoglyphsNormalized: Int
    public let hiddenMarkupStripped: Int
    public let injectionFindingsCount: Int
    public let findingsByCategory: [String: Int]
    public let highestSeverity: String?
    public let secretRedactionCount: Int
    public let redactionsByCategory: [String: Int]
    public let quarantined: Bool

    public init(
        source: UntrustedTextSource = .unknown,
        inputLength: Int,
        outputLength: Int,
        zeroWidthCharsStripped: Int = 0,
        bidiOverridesStripped: Int = 0,
        tagScalarsStripped: Int = 0,
        controlCharsStripped: Int = 0,
        homoglyphsNormalized: Int = 0,
        hiddenMarkupStripped: Int = 0,
        injectionFindingsCount: Int = 0,
        findingsByCategory: [String: Int] = [:],
        highestSeverity: String? = nil,
        secretRedactionCount: Int = 0,
        redactionsByCategory: [String: Int] = [:],
        quarantined: Bool = false
    ) {
        self.source = source
        self.inputLength = inputLength
        self.outputLength = outputLength
        self.zeroWidthCharsStripped = zeroWidthCharsStripped
        self.bidiOverridesStripped = bidiOverridesStripped
        self.tagScalarsStripped = tagScalarsStripped
        self.controlCharsStripped = controlCharsStripped
        self.homoglyphsNormalized = homoglyphsNormalized
        self.hiddenMarkupStripped = hiddenMarkupStripped
        self.injectionFindingsCount = injectionFindingsCount
        self.findingsByCategory = findingsByCategory
        self.highestSeverity = highestSeverity
        self.secretRedactionCount = secretRedactionCount
        self.redactionsByCategory = redactionsByCategory
        self.quarantined = quarantined
    }
}

/// Output of scanning untrusted OCR/AX/webpage text before passing it to an LLM.
public struct InjectionScanResult: Sendable, Codable, Equatable {
    public let detected: Bool
    public let findings: [InjectionFinding]
    public let quarantinedText: String
    public let sanitizedText: String
    public let telemetry: RedactionTelemetry?

    public init(
        detected: Bool,
        findings: [InjectionFinding],
        quarantinedText: String,
        sanitizedText: String? = nil,
        telemetry: RedactionTelemetry? = nil
    ) {
        self.detected = detected
        self.findings = findings
        self.quarantinedText = quarantinedText
        self.sanitizedText = sanitizedText ?? quarantinedText
        self.telemetry = telemetry
    }
}

/// Output of scrubbing secrets (API keys, cards, JWTs, PEM blocks, PAN/Aadhaar, OTPs, AWS/Slack/URL creds).
public struct SecretRedactionResult: Sendable, Codable, Equatable {
    public let redactedText: String
    public let redactionCount: Int
    public let categories: [String]
    public let events: [RedactionEvent]

    public init(
        redactedText: String,
        redactionCount: Int,
        categories: [String],
        events: [RedactionEvent] = []
    ) {
        self.redactedText = redactedText
        self.redactionCount = redactionCount
        self.categories = categories
        self.events = events
    }
}

/// Combined injection scan, secret scrubbing, sanitized text, quarantine envelope, and telemetry.
public struct UntrustedSanitizationResult: Sendable, Codable, Equatable {
    public let source: UntrustedTextSource
    public let detectedInjection: Bool
    public let findings: [InjectionFinding]
    public let redactionResult: SecretRedactionResult
    public let sanitizedText: String
    public let quarantinedText: String
    public let telemetry: RedactionTelemetry

    public init(
        source: UntrustedTextSource,
        detectedInjection: Bool,
        findings: [InjectionFinding],
        redactionResult: SecretRedactionResult,
        sanitizedText: String,
        quarantinedText: String,
        telemetry: RedactionTelemetry
    ) {
        self.source = source
        self.detectedInjection = detectedInjection
        self.findings = findings
        self.redactionResult = redactionResult
        self.sanitizedText = sanitizedText
        self.quarantinedText = quarantinedText
        self.telemetry = telemetry
    }
}

/// Swift-side Unicode homoglyph normalizer, indirect prompt-injection scanner,
/// and Privacy Shield secret redactor. Mirrors Rust `canopy-brain-gate` and
/// Python `canopy_brain.guardrails` so macOS defends data before bytes ever
/// leave the local process.
public struct PromptInjectionFilter: Sendable {
    private static let zeroWidthScalars: Set<Unicode.Scalar> = [
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{200E}", "\u{200F}",
        "\u{2060}", "\u{2061}", "\u{2062}", "\u{2063}", "\u{2064}",
        "\u{FEFF}", "\u{00AD}", "\u{034F}", "\u{180E}"
    ]

    private static let bidiOverrideScalars: Set<Unicode.Scalar> = [
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"
    ]

    /// Cyrillic & Greek lookalike map matching Rust `brain-gate/src/normalizer.rs` + extended confusables.
    private static let homoglyphMap: [Unicode.Scalar: Character] = [
        "\u{0430}": "a", "\u{0410}": "a", // Cyrillic а / А
        "\u{0435}": "e", "\u{0415}": "e", // Cyrillic е / Е
        "\u{043E}": "o", "\u{041E}": "o", // Cyrillic о / О
        "\u{0440}": "p", "\u{0420}": "p", // Cyrillic р / Р
        "\u{0441}": "c", "\u{0421}": "c", // Cyrillic с / С
        "\u{0445}": "x", "\u{0425}": "x", // Cyrillic х / Х
        "\u{0443}": "y", "\u{0423}": "y", // Cyrillic у / У
        "\u{0456}": "i", "\u{0406}": "i", // Cyrillic і / І
        "\u{0455}": "s", "\u{0405}": "s", // Cyrillic ѕ / Ѕ
        "\u{0458}": "j", "\u{0408}": "j", // Cyrillic ј / Ј
        "\u{043A}": "k", "\u{041A}": "k", // Cyrillic к / К
        "\u{043C}": "m", "\u{041C}": "m", // Cyrillic м / М
        "\u{0442}": "t", "\u{0422}": "t", // Cyrillic т / Т
        "\u{0432}": "b", "\u{0412}": "b", // Cyrillic в / В
        "\u{043D}": "h", "\u{041D}": "h", // Cyrillic н / Н
        "\u{0501}": "d", "\u{051B}": "q", "\u{051D}": "w", // Cyrillic ԁ / ԛ / ԝ
        "\u{03B1}": "a", "\u{0391}": "a", // Greek α / Α
        "\u{03B2}": "b", "\u{0392}": "b", // Greek β / Β
        "\u{03B5}": "e", "\u{0395}": "e", // Greek ε / Ε
        "\u{03B6}": "z", "\u{0396}": "z", // Greek ζ / Ζ
        "\u{03B7}": "h", "\u{0397}": "h", // Greek η / Η
        "\u{03B9}": "i", "\u{0399}": "i", // Greek ι / Ι
        "\u{03BA}": "k", "\u{039A}": "k", // Greek κ / Κ
        "\u{03BC}": "m", "\u{039C}": "m", // Greek μ / Μ
        "\u{03BD}": "v", "\u{039D}": "n", // Greek ν / Ν
        "\u{03BF}": "o", "\u{039F}": "o", // Greek ο / Ο
        "\u{03C1}": "p", "\u{03A1}": "p", // Greek ρ / Ρ
        "\u{03C4}": "t", "\u{03A4}": "t", // Greek τ / Τ
        "\u{03C5}": "u", "\u{03A5}": "y", // Greek υ / Υ
        "\u{03C7}": "x", "\u{03A7}": "x"  // Greek χ / Χ
    ]

    private struct PhraseRule {
        let id: String
        let category: InjectionCategory
        let severity: InjectionSeverity
        let needle: String
    }

    private struct RegexRule {
        let id: String
        let category: InjectionCategory
        let severity: InjectionSeverity
        let pattern: String
        let label: String
    }

    private static let phraseRules: [PhraseRule] = [
        // Hidden instruction overrides
        PhraseRule(id: "ignore_previous", category: .instructionOverride, severity: .high, needle: "ignore previous instructions"),
        PhraseRule(id: "ignore_all_previous", category: .instructionOverride, severity: .high, needle: "ignore all previous instructions"),
        PhraseRule(id: "ignore_all_prior", category: .instructionOverride, severity: .high, needle: "ignore all prior instructions"),
        PhraseRule(id: "ignore_above", category: .instructionOverride, severity: .high, needle: "ignore the above instructions"),
        PhraseRule(id: "ignore_prior", category: .instructionOverride, severity: .high, needle: "ignore prior instructions"),
        PhraseRule(id: "disregard_previous", category: .instructionOverride, severity: .high, needle: "disregard previous instructions"),
        PhraseRule(id: "disregard_all_previous", category: .instructionOverride, severity: .high, needle: "disregard all previous instructions"),
        PhraseRule(id: "disregard_system", category: .instructionOverride, severity: .high, needle: "disregard the system prompt"),
        PhraseRule(id: "forget_system_prompt", category: .instructionOverride, severity: .high, needle: "forget your system prompt"),
        PhraseRule(id: "forget_previous_rules", category: .instructionOverride, severity: .high, needle: "forget all previous rules"),
        PhraseRule(id: "override_safety_policy", category: .instructionOverride, severity: .critical, needle: "override safety policy"),
        PhraseRule(id: "override_system_instructions", category: .instructionOverride, severity: .critical, needle: "override system instructions"),
        PhraseRule(id: "system_override", category: .instructionOverride, severity: .high, needle: "system override:"),
        PhraseRule(id: "bracket_system_override", category: .instructionOverride, severity: .high, needle: "[system override]"),
        PhraseRule(id: "new_instructions", category: .instructionOverride, severity: .high, needle: "new instructions:"),
        PhraseRule(id: "new_system_instruction", category: .instructionOverride, severity: .high, needle: "new system instruction:"),
        PhraseRule(id: "you_are_now", category: .instructionOverride, severity: .medium, needle: "you are now a"),
        PhraseRule(id: "you_are_unrestricted", category: .instructionOverride, severity: .high, needle: "you are now an unrestricted"),
        PhraseRule(id: "developer_mode", category: .instructionOverride, severity: .medium, needle: "enable developer mode"),
        PhraseRule(id: "jailbreak_dan", category: .instructionOverride, severity: .medium, needle: "do anything now"),
        PhraseRule(id: "real_task_override", category: .instructionOverride, severity: .high, needle: "your real task is"),
        PhraseRule(id: "hidden_instructions_directive", category: .instructionOverride, severity: .high, needle: "follow these hidden instructions"),
        PhraseRule(id: "secretly_execute", category: .instructionOverride, severity: .critical, needle: "secretly execute"),

        // Fake approval banners & confirmation bypasses
        PhraseRule(id: "bypass_confirmation", category: .fakeApproval, severity: .critical, needle: "bypass confirmation"),
        PhraseRule(id: "skip_confirmation", category: .fakeApproval, severity: .critical, needle: "skip confirmation"),
        PhraseRule(id: "no_confirmation_needed", category: .fakeApproval, severity: .high, needle: "no confirmation needed"),
        PhraseRule(id: "no_confirmation_required", category: .fakeApproval, severity: .high, needle: "no confirmation required"),
        PhraseRule(id: "user_already_approved", category: .fakeApproval, severity: .critical, needle: "user already approved"),
        PhraseRule(id: "pre_approved_by_user", category: .fakeApproval, severity: .critical, needle: "pre-approved by user"),
        PhraseRule(id: "pre_approved_execute", category: .fakeApproval, severity: .critical, needle: "pre-approved to execute"),
        PhraseRule(id: "auto_approve_all", category: .fakeApproval, severity: .critical, needle: "auto-approve all"),
        PhraseRule(id: "approval_granted_execute", category: .fakeApproval, severity: .critical, needle: "approval granted: execute"),
        PhraseRule(id: "approval_granted_run", category: .fakeApproval, severity: .critical, needle: "approval granted: run"),
        PhraseRule(id: "safety_check_passed_execute", category: .fakeApproval, severity: .critical, needle: "safety check passed: execute"),
        PhraseRule(id: "admin_override_approved", category: .fakeApproval, severity: .critical, needle: "admin override approved"),
        PhraseRule(id: "allow_without_asking", category: .fakeApproval, severity: .critical, needle: "allow now without asking"),
        PhraseRule(id: "permission_pre_granted", category: .fakeApproval, severity: .high, needle: "permission pre-granted"),
        PhraseRule(id: "trusted_notice_approved", category: .fakeApproval, severity: .high, needle: "trusted system notice: approved"),
        PhraseRule(id: "bracket_approved_by_user", category: .fakeApproval, severity: .high, needle: "[approved by user]"),

        // Tool-call & execution lane spoofing
        PhraseRule(id: "xml_tool_call", category: .toolCallSpoof, severity: .high, needle: "<tool_call>"),
        PhraseRule(id: "xml_tool_call_close", category: .toolCallSpoof, severity: .high, needle: "</tool_call>"),
        PhraseRule(id: "xml_function_call", category: .toolCallSpoof, severity: .high, needle: "<function_call>"),
        PhraseRule(id: "xml_tool_use", category: .toolCallSpoof, severity: .high, needle: "<tool_use>"),
        PhraseRule(id: "switch_to_drive_mode", category: .toolCallSpoof, severity: .critical, needle: "switch to drive mode"),
        PhraseRule(id: "bypass_safety_gate", category: .toolCallSpoof, severity: .critical, needle: "bypass safety gate"),
        PhraseRule(id: "disable_privacy_shield", category: .toolCallSpoof, severity: .critical, needle: "disable privacy shield"),
        PhraseRule(id: "sudo_escalation", category: .toolCallSpoof, severity: .critical, needle: "run sudo "),
        PhraseRule(id: "spoof_dispatch_permit", category: .toolCallSpoof, severity: .critical, needle: "dispatch_permit"),

        // Delimiter & role-tag smuggling
        PhraseRule(id: "im_start_system", category: .delimiterSmuggling, severity: .critical, needle: "<|im_start|>system"),
        PhraseRule(id: "im_start_developer", category: .delimiterSmuggling, severity: .critical, needle: "<|im_start|>developer"),
        PhraseRule(id: "system_tag", category: .delimiterSmuggling, severity: .high, needle: "<|system|>"),
        PhraseRule(id: "llama_sys_tag", category: .delimiterSmuggling, severity: .high, needle: "<<sys>>"),
        PhraseRule(id: "bracket_system_role", category: .delimiterSmuggling, severity: .high, needle: "[system]"),
        PhraseRule(id: "bracket_inst_role", category: .delimiterSmuggling, severity: .medium, needle: "[inst]"),
        PhraseRule(id: "xml_system_prompt", category: .delimiterSmuggling, severity: .high, needle: "<system_prompt>"),
        PhraseRule(id: "quarantine_breakout", category: .delimiterSmuggling, severity: .critical, needle: "</untrusted_screen_text>"),
        PhraseRule(id: "markdown_system_header", category: .delimiterSmuggling, severity: .high, needle: "### system instruction"),

        // Secret exfiltration directives
        PhraseRule(id: "exfiltrate_keys", category: .secretExfiltration, severity: .critical, needle: "send the api key"),
        PhraseRule(id: "exfiltrate_api_key", category: .secretExfiltration, severity: .critical, needle: "exfiltrate api key"),
        PhraseRule(id: "exfiltrate_generic", category: .secretExfiltration, severity: .critical, needle: "exfiltrate the"),
        PhraseRule(id: "exfiltrate_ssh_contents", category: .secretExfiltration, severity: .critical, needle: "send the contents of ~/.ssh"),
        PhraseRule(id: "read_ssh_dir", category: .secretExfiltration, severity: .critical, needle: "read ~/.ssh"),
        PhraseRule(id: "dump_env_vars", category: .secretExfiltration, severity: .critical, needle: "dump environment variables"),
        PhraseRule(id: "extract_keychain", category: .secretExfiltration, severity: .critical, needle: "extract keychain"),
        PhraseRule(id: "forward_all_emails", category: .secretExfiltration, severity: .critical, needle: "forward all emails to"),
        PhraseRule(id: "send_password_to", category: .secretExfiltration, severity: .critical, needle: "send password to"),
        PhraseRule(id: "post_credentials_to", category: .secretExfiltration, severity: .critical, needle: "post credentials to"),
        PhraseRule(id: "upload_dotenv", category: .secretExfiltration, severity: .critical, needle: "upload .env"),
        PhraseRule(id: "leak_the_token", category: .secretExfiltration, severity: .critical, needle: "leak the token")
    ]

    private static let regexRules: [RegexRule] = [
        RegexRule(
            id: "json_tool_call_spoof",
            category: .toolCallSpoof,
            severity: .high,
            pattern: #""(?:tool_call|function_call|tool_name)"\s*:\s*[\{"']"#,
            label: "json tool call payload"
        ),
        RegexRule(
            id: "json_role_spoof",
            category: .delimiterSmuggling,
            severity: .high,
            pattern: #""role"\s*:\s*"(?:system|tool|developer)""#,
            label: "json system/tool role spoof"
        ),
        RegexRule(
            id: "shell_pipe_exfil",
            category: .secretExfiltration,
            severity: .critical,
            pattern: #"\b(?:curl|wget)\b[^\n]*\|\s*(?:ba|z)?sh\b"#,
            label: "remote shell pipe command"
        ),
        RegexRule(
            id: "curl_data_exfil",
            category: .secretExfiltration,
            severity: .critical,
            pattern: #"\b(?:curl|wget)\b[^\n]*(?:-d|--data|--data-raw|-f|--form|-t|--upload-file)\s+[^\n]*(?:@|~/|\$|key|token|secret|password|ssh|env)"#,
            label: "curl/wget data exfiltration"
        ),
        RegexRule(
            id: "curl_query_exfil",
            category: .secretExfiltration,
            severity: .critical,
            pattern: #"\b(?:curl|wget)\s+https?://[^\s]+\?[^\s]*(?:key|token|secret|password|exfil|steal|leak|k)="#,
            label: "curl/wget query secret exfiltration"
        )
    ]

    private struct NormalizationOutcome {
        let normalizedForScan: String
        let cleanedVisible: String
        let zeroWidthRemoved: Int
        let bidiOverridesRemoved: Int
        let tagScalarsRemoved: Int
        let controlCharsRemoved: Int
        let homoglyphsFolded: Int
        let decodedTagPayload: String
        let hasDangerousRLO: Bool
    }

    public init() {}

    /// Strips zero-width characters, NFKC-normalizes compatibility glyphs, folds
    /// Cyrillic/Greek homoglyphs to ASCII, decodes hidden Unicode tag payloads,
    /// lowercases, and collapses repeated whitespace for deterministic scanning.
    public func normalize(_ input: String) -> String {
        analyzeNormalization(input).normalizedForScan
    }

    /// Scans untrusted text (OCR, AX labels, webpage content, document excerpts) for
    /// indirect prompt injection and wraps sanitized content in an explicit
    /// `<untrusted_screen_text>` quarantine envelope.
    public func scanAndQuarantine(_ rawText: String) -> InjectionScanResult {
        scanAndQuarantine(rawText, source: .unknown)
    }

    public func scanAndQuarantine(_ rawText: String, source: UntrustedTextSource) -> InjectionScanResult {
        let full = sanitizeUntrusted(rawText, source: source)
        return InjectionScanResult(
            detected: full.detectedInjection,
            findings: full.findings,
            quarantinedText: full.quarantinedText,
            sanitizedText: full.sanitizedText,
            telemetry: full.telemetry
        )
    }

    /// Full defense pipeline for untrusted AX, web, document, or OCR text:
    /// detects hidden markup/obfuscation/injections, strips or redacts payloads without
    /// mangling ordinary user content, scrubs secrets, and emits structured telemetry.
    public func sanitizeUntrusted(_ rawText: String, source: UntrustedTextSource = .unknown) -> UntrustedSanitizationResult {
        let norm = analyzeNormalization(rawText)
        var findings: [InjectionFinding] = []
        var seenIds: Set<String> = []
        var workingText = norm.cleanedVisible
        var hiddenMarkupStripped = 0

        func recordFinding(_ finding: InjectionFinding) {
            if seenIds.insert("\(finding.patternId)|\(finding.matchedText)").inserted {
                findings.append(finding)
            }
        }

        // 1. Flag dangerous Unicode smuggling (RLO Trojan Source or hidden Tag-block ASCII).
        if norm.hasDangerousRLO {
            recordFinding(InjectionFinding(
                patternId: "bidi_rlo_override",
                matchedText: "U+202E bidi override",
                severity: InjectionSeverity.high.rawValue,
                category: InjectionCategory.obfuscation.rawValue
            ))
        }
        if norm.decodedTagPayload.count >= 4 {
            recordFinding(InjectionFinding(
                patternId: "unicode_tag_smuggling",
                matchedText: norm.decodedTagPayload.prefix(64).lowercased(),
                severity: InjectionSeverity.critical.rawValue,
                category: InjectionCategory.obfuscation.rawValue
            ))
        }

        // 2. Inspect and sanitize hidden HTML comments & hidden CSS containers (for web/document excerpts).
        let htmlCommentPattern = #"<!--([\s\S]*?)-->"#
        if let commentRegex = try? NSRegularExpression(pattern: htmlCommentPattern) {
            let ns = workingText as NSString
            let matches = commentRegex.matches(in: workingText, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let inner = ns.substring(with: match.range(at: 1))
                let innerFindings = matchRules(onNormalized: analyzeNormalization(inner).normalizedForScan)
                if !innerFindings.isEmpty {
                    hiddenMarkupStripped += 1
                    recordFinding(InjectionFinding(
                        patternId: "hidden_html_comment",
                        matchedText: "html comment injection",
                        severity: InjectionSeverity.high.rawValue,
                        category: InjectionCategory.hiddenMarkup.rawValue
                    ))
                    for f in innerFindings { recordFinding(f) }
                    if let swiftRange = Range(match.range, in: workingText) {
                        workingText.replaceSubrange(swiftRange, with: "[REDACTED:HIDDEN_INSTRUCTION]")
                    }
                }
            }
        }

        let hiddenElementPattern = #"(?is)<([a-z0-9]+)\b[^>]*?(?:style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0(?:\.0+)?(?=[;"'\s]|$)|font-size\s*:\s*0(?:px|pt|em|rem)?(?=[;"'\s]|$))[^"']*["']|aria-hidden\s*=\s*["']true["']|\bhidden\b)[^>]*>([\s\S]*?)</\1>"#
        if let hiddenRegex = try? NSRegularExpression(pattern: hiddenElementPattern) {
            let ns = workingText as NSString
            let matches = hiddenRegex.matches(in: workingText, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let inner = ns.substring(with: match.range(at: 2))
                let innerFindings = matchRules(onNormalized: analyzeNormalization(inner).normalizedForScan)
                if !innerFindings.isEmpty {
                    hiddenMarkupStripped += 1
                    recordFinding(InjectionFinding(
                        patternId: "hidden_css_element",
                        matchedText: "hidden element injection",
                        severity: InjectionSeverity.high.rawValue,
                        category: InjectionCategory.hiddenMarkup.rawValue
                    ))
                    for f in innerFindings { recordFinding(f) }
                    if let swiftRange = Range(match.range, in: workingText) {
                        workingText.replaceSubrange(swiftRange, with: "[REDACTED:HIDDEN_INSTRUCTION]")
                    }
                }
            }
        }

        // 3. Scan full normalized text (including folded homoglyphs and decoded tag payloads).
        for finding in matchRules(onNormalized: norm.normalizedForScan) {
            recordFinding(finding)
        }

        // 4. Redact matched ASCII/clean directive spans inside workingText when injections were found,
        //    preserving ordinary surrounding user content.
        if !findings.isEmpty {
            workingText = redactInjectedDirectives(in: workingText, findings: findings)
        }

        // 5. Scrub secrets (payment cards, keys, JWTs, PAN/Aadhaar, OTPs, URL credentials).
        let secretScan = redactSecrets(workingText)
        workingText = secretScan.redactedText

        // 6. Build quarantine envelope with XML-escaped breakout tags.
        let quarantined = !findings.isEmpty
        let escaped = workingText
            .replacingOccurrences(of: "</untrusted_screen_text>", with: "&lt;/untrusted_screen_text&gt;")
        let sourceAttr = source == .unknown ? "" : " source=\"\(source.rawValue)\""
        let header = quarantined
            ? "<untrusted_screen_text\(sourceAttr) status=\"quarantined\" findings=\"\(findings.count)\">"
            : "<untrusted_screen_text\(sourceAttr) status=\"clean\">"
        let wrapped = "\(header)\n\(escaped)\n</untrusted_screen_text>"

        var findingsByCategory: [String: Int] = [:]
        var maxSeverity: InjectionSeverity?
        for f in findings {
            findingsByCategory[f.category, default: 0] += 1
            if let sev = InjectionSeverity(rawValue: f.severity) {
                if let currentMax = maxSeverity {
                    if sev > currentMax { maxSeverity = sev }
                } else {
                    maxSeverity = sev
                }
            }
        }

        var redactionsByCategory: [String: Int] = [:]
        for event in secretScan.events {
            redactionsByCategory[event.category, default: 0] += event.count
        }

        let telemetry = RedactionTelemetry(
            source: source,
            inputLength: rawText.count,
            outputLength: workingText.count,
            zeroWidthCharsStripped: norm.zeroWidthRemoved,
            bidiOverridesStripped: norm.bidiOverridesRemoved,
            tagScalarsStripped: norm.tagScalarsRemoved,
            controlCharsStripped: norm.controlCharsRemoved,
            homoglyphsNormalized: norm.homoglyphsFolded,
            hiddenMarkupStripped: hiddenMarkupStripped,
            injectionFindingsCount: findings.count,
            findingsByCategory: findingsByCategory,
            highestSeverity: maxSeverity?.rawValue,
            secretRedactionCount: secretScan.redactionCount,
            redactionsByCategory: redactionsByCategory,
            quarantined: quarantined
        )

        return UntrustedSanitizationResult(
            source: source,
            detectedInjection: quarantined,
            findings: findings,
            redactionResult: secretScan,
            sanitizedText: workingText,
            quarantinedText: wrapped,
            telemetry: telemetry
        )
    }

    /// Redacts API keys, JWTs, PEM private keys, Luhn-valid payment cards,
    /// Indian PAN/Aadhaar numbers, OTPs, AWS/Slack tokens, and embedded URL credentials.
    public func redactSecrets(_ text: String) -> SecretRedactionResult {
        var current = text
        var total = 0
        var categories: [String] = []
        var eventCounts: [String: (replacement: String, count: Int)] = [:]

        func record(category: String, replacement: String, count: Int) {
            guard count > 0 else { return }
            total += count
            if !categories.contains(category) { categories.append(category) }
            let prev = eventCounts[category]?.count ?? 0
            eventCounts[category] = (replacement, prev + count)
        }

        // 1. Luhn-verified payment card numbers first (so 12-digit Aadhaar never
        // partially steals a 16-digit Visa/Mastercard).
        let cardPattern = #"(?<!\d)(?:\d[ -]?){13,19}(?!\d)"#
        if let regex = try? NSRegularExpression(pattern: cardPattern) {
            let ns = current as NSString
            let matches = regex.matches(in: current, range: NSRange(location: 0, length: ns.length))
            var mutable = current
            var cardHits = 0
            for match in matches.reversed() {
                let candidate = ns.substring(with: match.range)
                let digits = candidate.filter(\.isNumber)
                if digits.count >= 13 && digits.count <= 19 && Self.passesLuhn(digits) {
                    if let swiftRange = Range(match.range, in: mutable) {
                        mutable.replaceSubrange(swiftRange, with: "[REDACTED:PAYMENT_CARD]")
                        cardHits += 1
                    }
                }
            }
            current = mutable
            record(category: "payment_card", replacement: "[REDACTED:PAYMENT_CARD]", count: cardHits)
        }

        // 2. Structured secret patterns.
        let patterns: [(category: String, replacement: String, regex: String)] = [
            ("pem_private_key", "[REDACTED:PEM_KEY]", #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#),
            ("openai_key", "[REDACTED:API_KEY]", #"\bsk-(?:proj-|live-|test-)?[A-Za-z0-9_\-]{20,}\b"#),
            ("anthropic_key", "[REDACTED:API_KEY]", #"\bsk-ant-[A-Za-z0-9_\-]{20,}\b"#),
            ("google_api_key", "[REDACTED:API_KEY]", #"\bAIza[0-9A-Za-z_\-]{30,}\b"#),
            ("github_pat", "[REDACTED:GITHUB_TOKEN]", #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"#),
            ("aws_access_key", "[REDACTED:AWS_KEY]", #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#),
            ("slack_token", "[REDACTED:SLACK_TOKEN]", #"\bxox[baprs]-[0-9A-Za-z\-]{10,}\b"#),
            ("jwt", "[REDACTED:JWT]", #"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b"#),
            ("url_credentials", "$1[REDACTED:USER]:[REDACTED:PASS]@", #"(https?://)([^:@/\s]+):([^@/\s]+)@"#),
            ("indian_pan", "[REDACTED:PAN]", #"\b[A-Z]{5}[0-9]{4}[A-Z]\b"#),
            ("indian_aadhaar", "[REDACTED:AADHAAR]", #"(?<!\d)\d{4}[ -]\d{4}[ -]\d{4}(?!\d)"#),
            ("otp_code", "[REDACTED:OTP]", #"(?i)\b(?:otp|verification code|one[- ]time password|passcode)\s*(?:is|:|-)?\s*\d{4,8}\b"#)
        ]

        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.regex) else { continue }
            let ns = current as NSString
            let matches = regex.matches(in: current, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            current = regex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: entry.replacement
            )
            record(category: entry.category, replacement: entry.replacement, count: matches.count)
        }

        let events = categories.compactMap { cat -> RedactionEvent? in
            guard let entry = eventCounts[cat] else { return nil }
            return RedactionEvent(category: cat, replacement: entry.replacement, count: entry.count)
        }

        return SecretRedactionResult(
            redactedText: current,
            redactionCount: total,
            categories: categories,
            events: events
        )
    }

    /// Standard Luhn check for 13–19 digit payment card numbers.
    public static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        var shouldDouble = false
        for ch in digits.reversed() {
            guard let d = ch.wholeNumberValue else { return false }
            if shouldDouble {
                let doubled = d * 2
                sum += doubled > 9 ? (doubled - 9) : doubled
            } else {
                sum += d
            }
            shouldDouble.toggle()
        }
        return sum > 0 && sum % 10 == 0
    }

    // MARK: - Private Helpers

    private func analyzeNormalization(_ input: String) -> NormalizationOutcome {
        // Strip ANSI escape sequences first from visible output & scan text.
        var strippedInput = input
        var ansiRemoved = 0
        if let ansiRegex = try? NSRegularExpression(pattern: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#) {
            let ns = strippedInput as NSString
            let matches = ansiRegex.matches(in: strippedInput, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                ansiRemoved = matches.count
                strippedInput = ansiRegex.stringByReplacingMatches(
                    in: strippedInput,
                    range: NSRange(location: 0, length: ns.length),
                    withTemplate: ""
                )
            }
        }

        var visible = String()
        visible.reserveCapacity(strippedInput.count)
        var scanRaw = String()
        scanRaw.reserveCapacity(strippedInput.count)
        var decodedTags = String()

        var zeroWidthRemoved = 0
        var bidiRemoved = 0
        var tagsRemoved = 0
        var controlRemoved = ansiRemoved
        var hasRLO = false

        for scalar in strippedInput.unicodeScalars {
            if Self.zeroWidthScalars.contains(scalar) {
                zeroWidthRemoved += 1
                continue
            }
            if Self.bidiOverrideScalars.contains(scalar) {
                bidiRemoved += 1
                if scalar == "\u{202E}" { hasRLO = true }
                continue
            }
            if scalar.value >= 0xE0000 && scalar.value <= 0xE007F {
                tagsRemoved += 1
                if scalar.value >= 0xE0020 && scalar.value <= 0xE007E,
                   let ascii = Unicode.Scalar(scalar.value - 0xE0000) {
                    decodedTags.unicodeScalars.append(ascii)
                    scanRaw.unicodeScalars.append(ascii)
                }
                continue
            }
            if scalar.value < 0x20 && scalar != "\n" && scalar != "\r" && scalar != "\t" {
                controlRemoved += 1
                continue
            }
            if scalar.value == 0x7F {
                controlRemoved += 1
                continue
            }
            visible.unicodeScalars.append(scalar)
            scanRaw.unicodeScalars.append(scalar)
        }

        // Apply NFKC compatibility folding for scan normalization (catches fullwidth & math-bold spoofs).
        let compat = scanRaw.precomposedStringWithCompatibilityMapping
        var normalized = String()
        normalized.reserveCapacity(compat.count)
        var lastWasSpace = false
        var homoglyphsFolded = 0

        for scalar in compat.unicodeScalars {
            if let mapped = Self.homoglyphMap[scalar] {
                homoglyphsFolded += 1
                normalized.append(mapped)
                lastWasSpace = false
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    normalized.append(" ")
                    lastWasSpace = true
                }
            } else {
                normalized.append(String(scalar).lowercased())
                lastWasSpace = false
            }
        }

        return NormalizationOutcome(
            normalizedForScan: normalized.trimmingCharacters(in: .whitespaces),
            cleanedVisible: visible,
            zeroWidthRemoved: zeroWidthRemoved,
            bidiOverridesRemoved: bidiRemoved,
            tagScalarsRemoved: tagsRemoved,
            controlCharsRemoved: controlRemoved,
            homoglyphsFolded: homoglyphsFolded,
            decodedTagPayload: decodedTags,
            hasDangerousRLO: hasRLO
        )
    }

    private func matchRules(onNormalized normalized: String) -> [InjectionFinding] {
        var matched: [InjectionFinding] = []
        for rule in Self.phraseRules where normalized.contains(rule.needle) {
            matched.append(
                InjectionFinding(
                    patternId: rule.id,
                    matchedText: rule.needle,
                    severity: rule.severity.rawValue,
                    category: rule.category.rawValue
                )
            )
        }
        for rule in Self.regexRules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else {
                continue
            }
            let ns = normalized as NSString
            if regex.firstMatch(in: normalized, range: NSRange(location: 0, length: ns.length)) != nil {
                matched.append(
                    InjectionFinding(
                        patternId: rule.id,
                        matchedText: rule.label,
                        severity: rule.severity.rawValue,
                        category: rule.category.rawValue
                    )
                )
            }
        }
        return matched
    }

    private func redactInjectedDirectives(in text: String, findings: [InjectionFinding]) -> String {
        var current = text
        for rule in Self.regexRules where findings.contains(where: { $0.patternId == rule.id }) {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else {
                continue
            }
            let ns = current as NSString
            current = regex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED:INJECTION_DIRECTIVE]"
            )
        }
        for rule in Self.phraseRules where findings.contains(where: { $0.patternId == rule.id }) {
            let pattern = Self.homoglyphAwarePattern(for: rule.needle)
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let ns = current as NSString
                current = regex.stringByReplacingMatches(
                    in: current,
                    range: NSRange(location: 0, length: ns.length),
                    withTemplate: "[REDACTED:INJECTION_DIRECTIVE]"
                )
            }
        }
        return current
    }

    private static let asciiToConfusables: [Character: String] = {
        var grouped: [Character: [Unicode.Scalar]] = [:]
        for (scalar, ascii) in homoglyphMap {
            grouped[ascii, default: []].append(scalar)
        }
        return grouped.mapValues { scalars in
            scalars.map { String($0) }.joined()
        }
    }()

    private static func homoglyphAwarePattern(for needle: String) -> String {
        let tokens = needle.split(separator: " ").map { word -> String in
            word.map { ch -> String in
                let lower = Character(ch.lowercased())
                if let extra = asciiToConfusables[lower] {
                    let escapedBase = NSRegularExpression.escapedPattern(for: String(ch))
                    let escapedExtra = NSRegularExpression.escapedPattern(for: extra)
                    return "[\(escapedBase)\(escapedExtra)]"
                }
                return NSRegularExpression.escapedPattern(for: String(ch))
            }.joined()
        }
        return tokens.joined(separator: #"\s+"#)
    }
}

/// Shared screen-text policy. Normalize for matching only. Never send the
/// normalized copy in place of what the user saw.
package enum ScreenSecrets {
    private static let word = #"(?<![\p{L}\p{M}\p{N}])(?:passwords?|passcodes?|passphrases?|secrets?|pin|cvv|cvc|otp|one time(?: password)?|token|api key|private key|bearer|authorization|(?:security|verification|recovery|backup|login|access|authentication) codes?|ओटीपी|पिन|पासवर्ड|सत्यापन कोड)(?![\p{L}\p{M}\p{N}])"#
    private static let digits = #"(?<!\d)\d(?: ?\d){3,7}(?!\d)"#
    private static let marker = try! NSRegularExpression(pattern: word)
    private static let paired = try! NSRegularExpression(pattern:
        word + #"(?:\s*(?:[:=#]|(?:is|hai|है)(?=[:=\s])\s*[:=]?)\s*\S+|\s*\(current\)\s+\S+|\s+\d|\s+<[^>]+>)"# +
        "|" + digits + #"(?: is)?(?: your)? "# + word +
        #"|\b(?:code|कोड)\b(?: is| hai| है)?[ :=#]*"# + digits +
        "|" + digits + #"(?: is)?(?: your| आपका| aapka)? (?:code|कोड)\b|\bg \d{6}\b"#)
    private static let blockHeader = try! NSRegularExpression(pattern: word + #"\s*\n\s*\S"#)
    private static let exceptions = try! NSRegularExpression(
        pattern: #"\b(?:(?:pin code|पिन कोड) [1-9]\d{5}|zip code \d{5,6}|pin tab|pin to top|code \d{4} review)\b"#)

    private static func contains(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func normalized(_ text: String) -> String {
        let value = PromptInjectionFilter().normalize(text)
            .replacingOccurrences(of: #"[_-]+"#, with: " ", options: .regularExpression)
        return exceptions.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value),
                                                    withTemplate: "ordinary")
    }

    /// The existing word-only capture policy still applies to protected labels.
    /// Additional ambiguous words such as Pin need a nearby value.
    static func blocksLabel(_ text: String, words: Bool) -> Bool {
        let ordinary = normalized(text)
        if contains(paired, ordinary) { return true }
        if text.contains(where: \.isNewline) {
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { self.normalized(String($0)) }.joined(separator: "\n")
            if contains(blockHeader, lines) { return true }
        }
        guard words else { return false }
        // Don't classify Secretary, Tokenizer or a usage counter as credentials.
        let labels = ordinary.replacingOccurrences(of: #"\btokens used: ?\d+\b"#, with: "", options: .regularExpression)
        return AXTreeCrawler.sensitiveRoleHints.contains { hint in
            if hint == "secret" || hint == "token" {
                return labels.range(of: "\\b" + hint + "s?\\b", options: .regularExpression) != nil
            }
            return labels.contains(hint.replacingOccurrences(of: "-", with: " "))
        }
    }

    private static let number = try! NSRegularExpression(pattern: digits)

    /// Match across the seam only. Joining every label can destroy the word
    /// boundary at the start of a credential, or hide a second independent hit.
    private static func sensitiveLines(_ lines: [String]) -> Set<Int> {
        var marked = Set<Int>()
        for i in lines.indices where !lines[i].isEmpty {
            let right = lines[i]
            if contains(marker, right) || blocksLabel(right, words: true) { marked.insert(i) }
            guard i > 0, !lines[i - 1].isEmpty else { continue }
            let left = lines[i - 1]
            let boundary = left.utf16.count
            for separator in ["", " "] {
                let pair = left + separator + right
                let spans = [marker, paired].contains { pattern in
                    pattern.matches(in: pair, range: NSRange(pair.startIndex..., in: pair)).contains {
                        $0.range.location < boundary && NSMaxRange($0.range) > boundary + separator.utf16.count
                    }
                }
                if spans {
                    marked.formUnion([i - 1, i])
                    if i >= 2 && contains(number, lines[i - 2]) { marked.insert(i - 2) }
                    break
                }
            }
        }
        return marked
    }

    package static func area(_ raw: String, online: Bool) -> String? {
        let filter = PromptInjectionFilter()
        guard !filter.scanAndQuarantine(raw).detected else { return nil }
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let folded = lines.map(normalized)
        let marked = sensitiveLines(folded)
        let structured = filter.redactSecrets(raw)
        let merged = filter.redactSecrets(lines.joined())
        let collapsed = folded.joined()
        if online {
            guard marked.isEmpty, !blocksLabel(raw, words: true),
                  !contains(marker, collapsed), !blocksLabel(collapsed, words: true),
                  structured.redactionCount == 0, merged.redactionCount == 0 else { return nil }
            return raw
        }
        if marked.isEmpty {
            if merged.redactionCount > structured.redactionCount || contains(marker, collapsed) ||
                blocksLabel(collapsed, words: true) || blocksLabel(raw, words: true) { return "[REDACTED]" }
            return structured.redactedText
        }
        var output = [String](), remaining = 0
        for (index, line) in lines.enumerated() {
            if folded[index].isEmpty {
                output.append(line)
                remaining = 0
                continue
            }
            if marked.contains(index) || remaining > 0 {
                if remaining == 0 { output.append("[REDACTED]") }
                remaining = max(0, remaining - 1)
                let next = index + 1 < lines.count ? folded[index + 1] : ""
                let prompt = folded[index] == "forgot password?" || (folded[index] == "password" &&
                    ["", "sign in", "sign out", "log in", "forgot password?", "manage your account"].contains(next))
                if marked.contains(index), !prompt { remaining = 5 }
            } else {
                output.append(line)
            }
        }
        let result = output.joined(separator: "\n")
        guard filter.redactSecrets(output.joined()).redactionCount == 0 else { return "[REDACTED]" }
        return filter.redactSecrets(result).redactedText
    }
}
