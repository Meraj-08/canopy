import Foundation

enum NoticeConfirmationStatus: Equatable, Sendable {
    case confirmed
    case conditionalOnBundle
    case unconfirmed
}

struct ThirdPartyNotice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let role: String
    let licenseName: String
    let noticeText: String
    let sourceURL: URL?
    let status: NoticeConfirmationStatus
    let bundledInCurrentApp: Bool
}

struct UnconfirmedBundleItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let reason: String
}

struct HelpTopic: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let summary: String
    let details: [String]
}

struct HelpLink: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let url: URL
}

/// Typed content for Settings > General > About and Help, derived strictly from what Canopy
/// really bundles or adapts and listing anything that cannot be confirmed from the repository.
struct AboutAndHelpContent: Equatable, Sendable {
    let appName: String
    let version: String?
    let build: String?
    let sourceURL: URL
    let canopyLicenseNotice: String
    let fontsSummary: String
    let thirdPartyNotices: [ThirdPartyNotice]
    let unconfirmedItems: [UnconfirmedBundleItem]
    let helpTopics: [HelpTopic]
    let helpLinks: [HelpLink]

    var versionDisplay: String {
        switch (version, build) {
        case let (v?, b?) where !v.isEmpty && !b.isEmpty:
            "\(v) (\(b))"
        case let (v?, _) where !v.isEmpty:
            v
        default:
            "Not available outside the app bundle"
        }
    }

    static func current(bundle: Bundle = .main) -> AboutAndHelpContent {
        let info = bundle.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String
        let build = info["CFBundleVersion"] as? String

        let bundledFreefallLicense = Self.readResourceText(named: "Freefall-LICENSE", ext: "txt", in: bundle)
        let bundledWhisperLicense = Self.readResourceText(named: "whisper-license", ext: "txt", in: bundle)
        let hasWhisperHelper = bundle.executableURL.map {
            FileManager.default.isExecutableFile(
                atPath: $0.deletingLastPathComponent().appendingPathComponent("whisper-cli").path
            )
        } ?? false
        let hasStagedPython = bundle.resourceURL.map {
            FileManager.default.isExecutableFile(
                atPath: $0.appendingPathComponent("python/bin/python3").path
            )
        } ?? false
        let hasStagedBrain = bundle.resourceURL.map {
            FileManager.default.fileExists(
                atPath: $0.appendingPathComponent("brain/pyproject.toml").path
            )
        } ?? false

        var notices: [ThirdPartyNotice] = []
        var unconfirmed: [UnconfirmedBundleItem] = []

        // 1. Adapted code: Freefall onboarding (MIT) — Resources/Freefall-LICENSE.txt
        notices.append(
            ThirdPartyNotice(
                id: "freefall",
                name: "Freefall (adapted onboarding flow and layout)",
                role: "Adapted SwiftUI setup flow and illustrations (commit 8fc22dd)",
                licenseName: "MIT License",
                noticeText: bundledFreefallLicense ?? Self.fallbackFreefallNotice,
                sourceURL: URL(string: "https://github.com/walidboulanouar/freefall"),
                status: .confirmed,
                bundledInCurrentApp: bundledFreefallLicense != nil
            )
        )

        // 2. whisper.cpp (optional helper / downloaded models)
        notices.append(
            ThirdPartyNotice(
                id: "whisper-cpp",
                name: "whisper.cpp",
                role: "Optional on-device voice transcription helper (whisper-cli) and GGML models",
                licenseName: "MIT License",
                noticeText: bundledWhisperLicense ?? "whisper.cpp is MIT-licensed in Sources/CanopySpeech/WhisperBaseStore.swift (pinned model revision 5359861c739e955e79d9a303bcbc70fb988958b1). The whisper-cli binary is only bundled when built with a whisper helper directory.",
                sourceURL: URL(string: "https://github.com/ggerganov/whisper.cpp"),
                status: (hasWhisperHelper && bundledWhisperLicense != nil) ? .confirmed : .conditionalOnBundle,
                bundledInCurrentApp: hasWhisperHelper
            )
        )
        if !hasWhisperHelper || bundledWhisperLicense == nil {
            unconfirmed.append(
                UnconfirmedBundleItem(
                    id: "whisper-cpp-build",
                    name: "whisper.cpp binary version and notice text",
                    reason: "whisper-cli is staged from an external build directory at bundle time rather than checked into the repository, so its exact version, commit, and whisper-license.txt text depend on the packaged app."
                )
            )
        }

        // 3. Python runtime and packages (brain/pyproject.toml + staged runtime)
        notices.append(
            ThirdPartyNotice(
                id: "python-packages",
                name: "Python runtime and packages (httpx, websockets)",
                role: "Local helper runtime declared in brain/pyproject.toml (httpx >= 0.27.0, websockets >= 12.0)",
                licenseName: "Depends on staged build",
                noticeText: "Exact package versions, transitive dependencies, and license files come from the relocatable Python runtime and site-packages staged when building Canopy.app.",
                sourceURL: nil,
                status: .unconfirmed,
                bundledInCurrentApp: hasStagedPython || hasStagedBrain
            )
        )
        unconfirmed.append(
            UnconfirmedBundleItem(
                id: "python-runtime-licenses",
                name: "Bundled Python, httpx, websockets, and transitive package versions and licences",
                reason: "brain/pyproject.toml declares httpx>=0.27.0 and websockets>=12.0, but the Python interpreter and wheel files are supplied externally when packaging Canopy.app, so exact versions, transitive packages, and license texts cannot be confirmed from the repository alone."
            )
        )

        // 4. Hindi grammar file (Resources/hindi.gbnf)
        unconfirmed.append(
            UnconfirmedBundleItem(
                id: "hindi-gbnf",
                name: "Resources/hindi.gbnf",
                reason: "Bundled in Canopy.app/Contents/Resources/hindi.gbnf with no author or license header inside the file."
            )
        )

        // 5. Canopy's own license
        unconfirmed.append(
            UnconfirmedBundleItem(
                id: "canopy-license",
                name: "Canopy license",
                reason: "No repository LICENSE file has been chosen yet."
            )
        )

        return AboutAndHelpContent(
            appName: "Canopy",
            version: version,
            build: build,
            sourceURL: UpdateCheckService.repositoryWebURL,
            canopyLicenseNotice: "No license chosen yet.",
            fontsSummary: "No custom or third-party fonts are bundled. Canopy uses macOS system fonts.",
            thirdPartyNotices: notices,
            unconfirmedItems: unconfirmed,
            helpTopics: Self.defaultHelpTopics,
            helpLinks: Self.defaultHelpLinks
        )
    }

    private static func readResourceText(named name: String, ext: String, in bundle: Bundle) -> String? {
        guard let url = bundle.url(forResource: name, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let fallbackFreefallNotice = """
    Canopy onboarding adapts Freefall's setup flow, SwiftUI layout and illustrations (8fc22dd).

    MIT License — Copyright (c) 2026 Freefall contributors
    """

    static let defaultHelpTopics: [HelpTopic] = [
        HelpTopic(
            id: "modes",
            title: "Three ways Pip helps",
            summary: "Act does tasks in your apps, Guide shows where to click, and Watch keeps an eye on progress.",
            details: [
                "Act: Pip works in your Mac apps and always asks before sending, deleting, paying, using a password, or acting when unsure.",
                "Guide: Pip outlines controls and explains the next step without clicking or typing for you.",
                "Watch: Pip reads status text in one open window on your Mac for up to 10 minutes and tells you when it finishes or fails."
            ]
        ),
        HelpTopic(
            id: "stop",
            title: "Stop Pip at any time",
            summary: "Press Escape twice, click Stop, or move your mouse or press a key to take over.",
            details: [
                "Pressing Escape twice stops the active task immediately.",
                "Moving the mouse or pressing a key pauses or stops pointer and keyboard actions so you keep control."
            ]
        ),
        HelpTopic(
            id: "no-model",
            title: "What works without an AI model",
            summary: "Direct commands run on your Mac without connecting any online or local model.",
            details: [
                "You can open apps, arrange windows, scroll, and type exact words in English, Hindi, or Hinglish.",
                "Nothing is sent off your Mac for direct commands."
            ]
        ),
        HelpTopic(
            id: "permissions",
            title: "macOS permissions",
            summary: "Canopy uses Accessibility to read and use app controls, and Screen Recording only when you turn on window sharing.",
            details: [
                "Microphone and Speech Recognition are requested only after you choose voice typing.",
                "You can review or turn off any permission in System Settings > Privacy & Security."
            ]
        ),
        HelpTopic(
            id: "remove",
            title: "Removing your data or Canopy",
            summary: "Delete task history, app notes, and saved API keys separately in Settings > Privacy, or follow the uninstall guide to remove every file.",
            details: [
                "Deleting Canopy.app leaves your saved history, settings, and Keychain items in place until you remove them.",
                "See docs/uninstall.md for the full list of files, settings, Keychain entries, and macOS permissions."
            ]
        )
    ]

    static let defaultHelpLinks: [HelpLink] = [
        HelpLink(
            id: "source",
            title: "Source code on GitHub",
            url: URL(string: "https://github.com/Meraj-08/canopy")!
        ),
        HelpLink(
            id: "releases",
            title: "Releases",
            url: URL(string: "https://github.com/Meraj-08/canopy/releases")!
        ),
        HelpLink(
            id: "issues",
            title: "Report a problem",
            url: URL(string: "https://github.com/Meraj-08/canopy/issues")!
        )
    ]
}
