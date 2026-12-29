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

        let bundledNotices = Self.readResourceText(named: "ThirdPartyNotices", ext: "txt", in: bundle)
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

        // 1. Freefall is the sole entry in ThirdPartyNotices.txt.
        notices.append(
            ThirdPartyNotice(
                id: "freefall",
                name: "Freefall",
                role: "Earlier onboarding flow, SwiftUI layout and illustrations (commit 8fc22dd)",
                licenseName: "MIT License",
                noticeText: bundledNotices ?? Self.fallbackFreefallNotice,
                sourceURL: URL(string: "https://github.com/walidboulanouar/freefall/tree/8fc22dd"),
                status: .confirmed,
                bundledInCurrentApp: bundledNotices != nil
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
                    name: "whisper.cpp helper version and notice text",
                    reason: "The optional voice transcription helper is added when the app is packaged, so its exact version and license notice depend on the packaged app."
                )
            )
        }

        // 3. Python runtime and packages (declared in brain/pyproject.toml)
        notices.append(
            ThirdPartyNotice(
                id: "python-packages",
                name: "Python and packages (httpx, websockets)",
                role: "Local helper runtime",
                licenseName: "Depends on packaged app",
                noticeText: "Exact package versions, supporting packages, and license notices depend on the Python files included in the packaged app.",
                sourceURL: nil,
                status: .unconfirmed,
                bundledInCurrentApp: hasStagedPython || hasStagedBrain
            )
        )
        unconfirmed.append(
            UnconfirmedBundleItem(
                id: "python-runtime-licenses",
                name: "Python, httpx, websockets, and supporting package versions and licences",
                reason: "Canopy uses Python with httpx and websockets, but exact versions, supporting packages, and license notices are not fixed in the source files and depend on the packaged app."
            )
        )

        // 4. Hindi grammar file (Resources/hindi.gbnf)
        unconfirmed.append(
            UnconfirmedBundleItem(
                id: "hindi-gbnf",
                name: "Hindi voice word list",
                reason: "Included in the packaged app with no author or license notice inside the file."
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

    // Keep the complete notice readable in unbundled builds and damaged bundles.
    private static let fallbackFreefallNotice = """
    Freefall
    https://github.com/walidboulanouar/freefall/tree/8fc22dd

    An earlier version of Canopy’s onboarding adapted Freefall’s setup flow,
    SwiftUI layout and illustrations.

    MIT License

    Copyright (c) 2026 Freefall contributors

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
    """

    static let defaultHelpTopics: [HelpTopic] = [
        HelpTopic(
            id: "modes",
            title: "Three ways Pip helps",
            summary: "Act does tasks in your apps, Guide shows where to click, and Watch keeps an eye on progress.",
            details: [
                "Act: Pip works in your Mac apps and always asks before sending, deleting, paying, using a password, or acting when unsure.",
                "Guide: Pip outlines controls and explains the next step without clicking or typing for you.",
                "Watch: Pip reads status text in one open window on your Mac for up to 10 minutes by default (choose 1, 4 or 8 hours before starting) and tells you when it finishes or fails."
            ]
        ),
        HelpTopic(
            id: "stop",
            title: "Stop Pip at any time",
            summary: "Press Escape twice, click Stop, or use the app Pip is working in.",
            details: [
                "Pressing Escape twice stops the active task immediately.",
                "Click, scroll or type in the app Pip is using to take over. You can keep working in other apps.",
                "Some steps need the app in front. Pip tells you and waits for you to pause. During such a step, any click, scroll, key or big pointer move takes over."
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
            summary: "Delete task history, app notes, and saved API keys separately in Settings > Memory & History.",
            details: [
                "Deleting Canopy.app leaves your saved history, settings, and Keychain items in place until you remove them.",
                "Use Settings > Memory & History to delete saved history, notes, or API keys separately."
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
