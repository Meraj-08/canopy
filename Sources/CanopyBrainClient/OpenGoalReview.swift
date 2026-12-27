import AppKit

/// Native draft preflight only. Never use an installed name as a command or a launch URL.
public enum OpenGoalReview: Sendable, Equatable {
    case unchanged
    case refused
    case lookup(String)

    static let applications = [
        "calculator": "com.apple.calculator", "textedit": "com.apple.TextEdit",
        "safari": "com.apple.Safari", "google chrome": "com.google.Chrome",
        "brave browser": "com.brave.Browser", "microsoft edge": "com.microsoft.edgemac",
        "firefox": "org.mozilla.firefox",
        "mail": "com.apple.mail", "finder": "com.apple.finder", "notes": "com.apple.Notes",
        "preview": "com.apple.Preview", "calendar": "com.apple.iCal",
        "photos": "com.apple.Photos", "maps": "com.apple.Maps",
        "music": "com.apple.Music", "freeform": "com.apple.freeform",
        "photo booth": "com.apple.PhotoBooth", "adobe photoshop": "com.adobe.Photoshop",
        "chatgpt": "com.openai.chat", "codex": "com.openai.codex"
    ]

    // Preserve existing instant aliases even if a bundle claims the same translation.
    private static let instantAliases: Set<String> = [
        "calc", "कैलकुलेटर", "टेक्स्ट एडिट", "टेक्स्टएडिट", "text edit", "सफारी",
        "chrome", "क्रोम", "फाइंडर", "नोट्स", "photoshop"
    ]

    public static func check(_ text: String, isPrivate: Bool) -> Self {
        let words = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard words.first?.lowercased() == "open" else { return .unchanged }
        guard words.count == 2 else { return .refused }
        var name = words[1].trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = name.last, ".!?,।".contains(last) { name.removeLast() }
        let quoted = name.hasPrefix("\"") && name.hasSuffix("\"") && name.count >= 2
        if quoted { name = String(name.dropFirst().dropLast()) }
        let key = name.lowercased()
        // The native permit covers applications only. There is no reviewed web
        // or mail destination, including in preview. Do not fall back to a planner.
        guard !isPrivate,
              key != "localhost", key != "terminal",
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return .refused }
        // A Smart Mailbox name may itself be quoted. Recognize only the
        // complete Mail request before applying the installed-app name rules.
        if !quoted && isSmartMailbox(key) { return .unchanged }
        guard name.first?.isLetter == true else { return .refused }
        if let bundle = applications.values.first(where: { $0.lowercased() == key }) {
            return .lookup(bundle)
        }
        if instantAliases.contains(key) {
            return quoted ? .refused : .unchanged
        }
        if !quoted {
            if applications[key] != nil && key != "adobe photoshop" { return .unchanged }
            // Mask dictated literals before checking clause boundaries. Only
            // the validation copy changes, never the submitted goal or lookup.
            let masked = key.replacingOccurrences(
                of: #" (type|insert|enter|write|append|replace|fill|edit|लिखो|likho) +("[^"]*"|“[^”]*”|‘[^’]*’|'[^']*')"#,
                with: " $1 literal", options: .regularExpression)
            let clauses = masked.replacingOccurrences(of: #"[.,!?।] +"#, with: " ", options: .regularExpression)
            // "Open a new blank document" is a document goal in goal_check,
            // even when no application is named in its first clause.
            let document = clauses.range(
                of: #"^(me )?(an? )?((new|blank|empty|untitled|fresh) )+(textedit |text )?(document|doc|file|draft)\b"#,
                options: .regularExpression) != nil
            if document || applications.keys.contains(where: { clauses.hasPrefix($0 + " ") })
                || instantAliases.contains(where: { clauses.hasPrefix($0 + " ") }) {
                return safeName(clauses) ? .unchanged : .refused
            }
        }
        return name.utf8.count <= 512 && safeName(name) ? .lookup(name) : .refused
    }

    private static func isSmartMailbox(_ key: String) -> Bool {
        guard let match = key.wholeMatch(of: #/(?:the )?(.{1,98}) smart mailbox(?: in (?:apple )?mail)?/#)
        else { return false }
        let name = match.1
        if name.wholeMatch(of: #/[a-z][a-z0-9-]{0,95}/#) != nil { return true }
        guard let first = name.first, let last = name.last,
              ["\"\"", "''", "“”", "‘’"].contains(String([first, last])) else { return false }
        let literal = name.dropFirst().dropLast()
        return literal.wholeMatch(of: #/[\p{L}\p{N}][\p{L}\p{N} _-]{0,95}/#) != nil
    }

    private static func safeName(_ name: String) -> Bool {
        !name.contains(" -") && name.unicodeScalars.allSatisfy {
            CharacterSet.letters.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                || CharacterSet.decimalDigits.contains($0) || " -".unicodeScalars.contains($0)
        }
    }

    static func uniqueApplication(for bundle: String) -> URL? {
        let urls = Set(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundle))
        guard urls.count == 1, let url = urls.first, url.isFileURL else { return nil }
        return url
    }

    /// Read only bundles already in the launch allowlist. Never pick the first
    /// of several installations, even if only one has a particular translation.
    public static func resolve(_ name: String) async -> String? {
        var candidates = [Application]()
        for id in applications.values {
            guard !Task.isCancelled else { return nil }
            for url in Set(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)) {
                if let app = Application(url: url, expected: id) { candidates.append(app) }
            }
        }
        return resolve(name, among: candidates)
    }

    struct Application: Sendable {
        let bundle: String
        let filename: String
        let names: Set<String>
        let translations: Set<String>

        init?(url: URL, expected: String) {
            guard url.isFileURL, url.pathExtension.lowercased() == "app",
                  let app = Bundle(url: url), app.bundleIdentifier == expected else { return nil }
            bundle = expected
            filename = url.deletingPathExtension().lastPathComponent.lowercased()
            names = Self.names(in: app.infoDictionary)
            var localized = Self.names(in: app.localizedInfoDictionary)
            for language in app.localizations {
                guard let file = app.url(forResource: "InfoPlist", withExtension: "strings",
                                         subdirectory: nil, localization: language),
                      let data = try? Data(contentsOf: file),
                      let values = try? PropertyListSerialization.propertyList(from: data, format: nil)
                        as? [String: Any] else { continue }
                localized.formUnion(Self.names(in: values))
            }
            translations = localized
        }

        private static func names(in values: [String: Any]?) -> Set<String> {
            Set(["CFBundleDisplayName", "CFBundleName"].compactMap { (values?[$0] as? String)?.lowercased() })
        }
    }

    static func resolve(_ name: String, among apps: [Application]) -> String? {
        let key = name.lowercased()
        let reserved = applications[key] ?? applications.values.first { $0.lowercased() == key }
        let matches = [
            apps.filter { $0.bundle == reserved },
            apps.filter { $0.filename == key },
            apps.filter { $0.names.contains(key) },
            apps.filter { $0.translations.contains(key) }
        ]
        guard let best = matches.first(where: { !$0.isEmpty }), best.count == 1,
              let id = best.first?.bundle, reserved == nil || id == reserved,
              apps.filter({ $0.bundle == id }).count == 1,
              let canonical = applications.first(where: { $0.value == id })?.key else { return nil }
        // The instant router spells Adobe Photoshop's shortcut "photoshop".
        return "open " + (canonical == "adobe photoshop" ? "photoshop" : canonical)
    }
}
