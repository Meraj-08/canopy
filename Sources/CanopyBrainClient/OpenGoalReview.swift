import AppKit

/// Native draft preflight only. Never use an installed name as a command or a launch URL.
public enum OpenGoalReview: Sendable, Equatable {
    case unchanged
    case refused
    case lookup(String)

    // Legacy draft spellings and reserved identities only. Never a source of launch URLs.
    static let applications = [
        "mail": "com.apple.mail",
        "calculator": "com.apple.calculator", "textedit": "com.apple.TextEdit",
        "safari": "com.apple.Safari", "google chrome": "com.google.Chrome",
        "finder": "com.apple.finder", "notes": "com.apple.Notes",
        "preview": "com.apple.Preview", "calendar": "com.apple.iCal",
        "photos": "com.apple.Photos", "maps": "com.apple.Maps",
        "music": "com.apple.Music", "freeform": "com.apple.freeform",
        "photo booth": "com.apple.PhotoBooth", "adobe photoshop": "com.adobe.Photoshop",
        "chatgpt": "com.openai.chat", "codex": "com.openai.codex"
    ]

    private static let reviewedPreviewNames: Set<String> = ["aperçu", "vista previa"]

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
        guard !isPrivate, name.first?.isLetter == true || name.first?.isNumber == true,
              key != "localhost", key != "terminal",
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return .refused }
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
        guard Catalog.valid(name), !Catalog.excluded(name) else { return .refused }
        // Legacy translated drafts require another submission. New names must
        // reach the signed lookup unchanged, even when no model is connected.
        if reviewedPreviewNames.contains(key) { return .lookup(name) }
        return .unchanged
    }

    private static func safeName(_ name: String) -> Bool {
        !name.contains(" -") && name.unicodeScalars.allSatisfy {
            CharacterSet.letters.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                || CharacterSet.decimalDigits.contains($0) || " -".unicodeScalars.contains($0)
        }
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

extension OpenGoalReview {
    struct Installed: Equatable, Sendable {
        let url: URL
        let bundle: String
        let display: String
        let names: Set<String>

        /// A metadata match alone never authorizes a script or an external executable.
        var hasNativeExecutable: Bool {
            guard let app = Bundle(url: url), app.bundleIdentifier == bundle,
                  let executable = app.executableURL, executable.deletingLastPathComponent().path ==
                    url.appending(path: "Contents/MacOS").path,
                  executable.resolvingSymlinksInPath().path == executable.path,
                  (try? executable.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  FileManager.default.isExecutableFile(atPath: executable.path),
                  let handle = try? FileHandle(forReadingFrom: executable) else { return false }
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: 4) else { return false }
            // Mach-O 64-bit and universal (fat / fat64) headers.
            return [Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xca, 0xfe, 0xba, 0xbe]),
                    Data([0xca, 0xfe, 0xba, 0xbf])].contains(header)
        }
    }

    enum Match: Equatable, Sendable {
        var bundle: String? {
            guard case .unique(let app) = self else { return nil }
            return app.bundle
        }

        case unique(Installed)
        case ambiguous([String])
        case notFound
        case unavailable
    }

    /// Local only. An incomplete directory walk cannot establish uniqueness.
    struct Catalog: Sendable {
        private let roots: [URL]
        private var entries: [Installed]?
        static let folders = [URL(filePath: "/Applications"), URL(filePath: "/System/Applications"),
                              URL.homeDirectory.appending(path: "Applications")]

        init(roots: [URL] = folders) { self.roots = roots }

        private static let aliases = [
            "calc": "com.apple.calculator", "कैलकुलेटर": "com.apple.calculator",
            "टेक्स्ट एडिट": "com.apple.TextEdit", "टेक्स्टएडिट": "com.apple.TextEdit",
            "text edit": "com.apple.TextEdit", "सफारी": "com.apple.Safari",
            "chrome": "com.google.Chrome", "क्रोम": "com.google.Chrome",
            "फाइंडर": "com.apple.finder", "नोट्स": "com.apple.Notes", "photoshop": "com.adobe.Photoshop"
        ]

        private static func key(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }

        fileprivate static func valid(_ name: String) -> Bool {
            guard (1...512).contains(name.utf8.count), name.first?.isLetter == true || name.first?.isNumber == true,
                  !name.contains(" -"), !name.hasSuffix(" "), key(name) != "localhost",
                  !["installer", "install macos", "terminal"].contains(key(name)) else { return false }
            return name.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                    || " +-&()'’".unicodeScalars.contains($0)
            }
        }

        private static let qualifiers: Set<Substring> = [
            "not", "never", "don't", "dont", "if", "unless", "when", "after", "later", "wait",
            "mat", "nahi", "nahin", "na", "baad", "agar", "jab", "मत", "नहीं", "ना", "बाद", "अगर", "जब"
        ]

        // Same password-manager exclusions as the brain, checked independently
        // on the request, every identity of the matched app and the source.
        static func excluded(_ name: String) -> Bool {
            let value = key(name)
            return ["1password", "bitwarden", "keepassxc", "keychain access", "keychainaccess",
                    "passwords", "lastpass", "dashlane"].contains(where: value.contains)
        }

        mutating func lookup(_ requested: String, refresh: Bool = false) -> Match {
            guard !Self.excluded(requested) else { return .unavailable }
            let words = requested.lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            guard Self.valid(requested), !words.contains(where: Self.qualifiers.contains) else { return .notFound }
            if !refresh, let entries {
                let hit = Self.match(requested, in: entries)
                if hit != .notFound { return hit }
            }
            entries = scan()
            guard let entries else { return .unavailable }
            return Self.match(requested, in: entries)
        }

        private static func match(_ name: String, in entries: [Installed]) -> Match {
            let wanted = key(name)
            let alias = aliases.first { key($0.key) == wanted }?.value
            let matches = entries.filter { $0.names.contains(wanted) || $0.bundle == alias }
            guard let first = matches.first else { return .notFound }
            let copies = entries.filter { $0.bundle == first.bundle }
            if matches.count > 1 || copies.count > 1 {
                let options = matches.count > 1 ? matches : copies
                return .ambiguous(Array(options.map(\.display).sorted().prefix(5)))
            }
            // Never let a different app appropriate an absent instant alias.
            if let reserved = alias ?? applications[wanted], first.bundle != reserved { return .unavailable }
            return .unique(first)
        }

        private func scan() -> [Installed]? {
            let fm = FileManager.default
            var found = [Installed]()
            var visited = Set<String>()
            for root in roots {
                guard root.isFileURL, fm.fileExists(atPath: root.path) else { continue }
                guard Self.kind(root) == .typeDirectory else { continue }
                var pending = [root]
                while let folder = pending.popLast() {
                    guard !Task.isCancelled else { return nil }
                    guard visited.insert(folder.path).inserted else { continue }
                    guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys:
                        [.isSymbolicLinkKey, .isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])
                    else { return nil }
                    for url in urls {
                        guard !Task.isCancelled, let info = try? url.resourceValues(forKeys:
                            [.isSymbolicLinkKey, .isDirectoryKey, .isPackageKey]) else { return nil }
                        guard info.isDirectory == true, Self.kind(url) == .typeDirectory else { continue }
                        if url.pathExtension.lowercased() == "app" {
                            if let app = Self.inspect(url) { found.append(app) }
                        } else if info.isPackage != true && url.pathExtension.isEmpty {
                            pending.append(url)
                        }
                    }
                }
            }
            return found
        }

        private static func kind(_ url: URL) -> FileAttributeType? {
            try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        }

        private static func inspect(_ url: URL) -> Installed? {
            let plist = url.appending(path: "Contents/Info.plist")
            guard kind(plist.deletingLastPathComponent()) == .typeDirectory, kind(plist) == .typeRegular,
                  let data = try? Data(contentsOf: plist), data.count <= 4_194_304,
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  info["CFBundlePackageType"] as? String == "APPL",
                  let bundle = info["CFBundleIdentifier"] as? String,
                  bundle.utf8.count <= 255,
                  bundle.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
                  !ActionRisk.protected(bundle),
                  !ActionRisk.terminalBundles.contains(bundle.lowercased()),
                  !["com.apple.installer", "com.apple.scripteditor2", "com.apple.diskimagemounter",
                    "dev.canopy.canopy"].contains(bundle.lowercased()),
                  !excluded(bundle) else { return nil }
            let executable = info["CFBundleExecutable"] as? String ?? ""
            guard !["applet", "droplet", "installer"].contains(executable.lowercased()),
                  !executable.contains("/"), !executable.contains("..") else { return nil }
            let filename = url.deletingPathExtension().lastPathComponent
            let finder = FileManager.default.displayName(atPath: url.path)
            let display = finder.lowercased().hasSuffix(".app") ? String(finder.dropLast(4)) : finder
            let names = [display, filename, info["CFBundleDisplayName"] as? String,
                         info["CFBundleName"] as? String].compactMap { $0 }
            guard valid(display), !names.contains(where: excluded), !names.contains(where: {
                key($0).range(of: #"\binstaller\b|^install macos\b"#, options: .regularExpression) != nil
            }) else { return nil }
            let result = Installed(url: url, bundle: bundle, display: display, names: Set(names.filter(valid).map(key)))
            guard executable.isEmpty || result.hasNativeExecutable else { return nil }
            return result
        }
    }
}
