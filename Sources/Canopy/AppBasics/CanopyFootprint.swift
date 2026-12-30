import Foundation

/// Exact inventory of every file, setting, Keychain item, and macOS permission Canopy creates or uses.
/// Matches `docs/uninstall.md` and the current repository code.
struct CanopyFootprint: Equatable, Sendable {
    struct PathItem: Identifiable, Equatable, Sendable {
        let id: String
        let path: String
        let purpose: String
    }

    struct KeychainItem: Identifiable, Equatable, Sendable {
        let id: String
        let service: String
        let accounts: [String]
        let purpose: String
    }

    struct PermissionItem: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let settingsLocation: String
        let purpose: String
    }

    static let appBundles: [PathItem] = [
        PathItem(
            id: "app-canopy",
            path: "/Applications/Canopy.app",
            purpose: "Main Canopy application bundle (bundle ID dev.canopy.Canopy)."
        ),
        PathItem(
            id: "app-fieldnotes",
            path: "/Applications/FieldNotes.app",
            purpose: "Optional local test app bundle (bundle ID dev.canopy.FieldNotes) if installed."
        )
    ]

    static let filesAndFolders: [PathItem] = [
        PathItem(
            id: "conversations",
            path: "~/Library/Application Support/Canopy/Conversations/history.json",
            purpose: "Saved task and conversation history."
        ),
        PathItem(
            id: "run-history",
            path: "~/Library/Application Support/Canopy/RunHistory/receipts.json",
            purpose: "Saved run timings, unresolved effect records, and receipts.quarantine."
        ),
        PathItem(
            id: "history-recovery",
            path: "~/Library/Application Support/Canopy/RunHistory/Previous History/",
            purpose: "Old history kept after starting fresh. Delete history removes these copies."
        ),
        PathItem(
            id: "history-owner",
            path: "~/Library/Application Support/Canopy/RunHistory/.owner",
            purpose: "Prevents two copies of Canopy from changing history at the same time."
        ),
        PathItem(
            id: "history-marker",
            path: "~/Library/Application Support/Canopy/RunHistory/.lock",
            purpose: "Tracks an unfinished history clear."
        ),
        PathItem(
            id: "history-original",
            path: "~/Library/Application Support/Canopy/RunHistory/.clear-original",
            purpose: "Private copy used to restore history if clearing fails."
        ),
        PathItem(
            id: "writer",
            path: "~/Library/Application Support/Canopy/Writer/",
            purpose: "Action lock, receipts.json, comparison.key, and goals.sock."
        ),
        PathItem(
            id: "drafts",
            path: "~/Library/Application Support/Canopy/Drafts/",
            purpose: "Temporary TextEdit draft files (Draft-*.txt)."
        ),
        PathItem(
            id: "exports",
            path: "~/Library/Application Support/Canopy/Exports/",
            purpose: "Temporary PDF export files."
        ),
        PathItem(
            id: "routines",
            path: "~/Library/Application Support/Canopy/Routines/routines.json",
            purpose: "Saved routines."
        ),
        PathItem(
            id: "prompts",
            path: "~/Library/Application Support/Canopy/Prompts/prompts.json",
            purpose: "Saved prompt entries."
        ),
        PathItem(
            id: "speech-models",
            path: "~/Library/Application Support/Canopy/SpeechModels/",
            purpose: "Downloaded local Whisper model files (ggml-*.bin, .partial, .lock)."
        ),
        PathItem(
            id: "readiness",
            path: "~/Library/Application Support/Canopy/readiness.json",
            purpose: "Redacted app readiness snapshot (no prompts, paths, keys, or screen text)."
        ),
        PathItem(
            id: "local-route-measurements",
            path: "~/Library/Application Support/Canopy/local-route-measurements.json",
            purpose: "Local model timing measurements."
        ),
        PathItem(
            id: "logs",
            path: "~/Library/Logs/Canopy/brain.log",
            purpose: "Local helper process log file."
        ),
        PathItem(
            id: "preferences",
            path: "~/Library/Preferences/dev.canopy.Canopy.plist",
            purpose: "UserDefaults preferences file for Canopy."
        )
    ]

    static let settingsKeys: [String] = [
        "canopy.showPip",
        "canopy.saveHistory",
        "canopy.onboarding.v1",
        "canopy.preferences.v2",
        "canopy.setup.completed",
        "canopy.setup.draft.v1",
        "canopy.roleRoutesJSON",
        "canopy.inputPreferencesJSON",
        "canopy.providerChain",
        "canopy.preferredPlannerModel",
        "canopy.plannerFallback",
        "canopy.providerManagedPlannerModel",
        "canopy.savedRouteDigest",
        "canopy.integrationMode",
        "canopy.localOnly",
        "canopy.subscriptionAllowCloud",
        "canopy.maxSpendUSD",
        "canopy.driveConsent",
        "canopy.confirmations",
        "canopy.cursorSpeed",
        "canopy.autoStartBrain",
        "canopy.voice.selection.v1",
        "canopy.assistantGlobalShortcut",
        "canopy.holdToTalk",
        "canopy.pointerTolerance",
        "canopy.permissionSignatures",
        "canopy.claudeExternalAgentEnabled",
        "canopy.claudeSDKSelected",
        "canopy.pip.watchHints"
    ]

    static let keychainItems: [KeychainItem] = [
        KeychainItem(
            id: "api-keys",
            service: "com.canopy.brain.apikeys",
            accounts: [
                "OPENAI_API_KEY",
                "ANTHROPIC_API_KEY",
                "GEMINI_API_KEY",
                "OPENROUTER_API_KEY",
                "CANOPY_DEXTER_KEY"
            ],
            purpose: "Provider API keys saved in your login Keychain."
        ),
        KeychainItem(
            id: "app-notes",
            service: "com.canopy.app-notes",
            accounts: ["app-notes-v1"],
            purpose: "Optional notes about apps stored in your login Keychain."
        )
    ]

    static let macOSPermissions: [PermissionItem] = [
        PermissionItem(
            id: "accessibility",
            name: "Accessibility",
            settingsLocation: "System Settings > Privacy & Security > Accessibility (or System & App Protection Override on macOS 27.3+)",
            purpose: "Lets Pip read UI controls, click, and type in allowed apps."
        ),
        PermissionItem(
            id: "screen-recording",
            name: "Screen Recording",
            settingsLocation: "System Settings > Privacy & Security > Screen Recording",
            purpose: "Lets Pip capture the active window only when window sharing is turned on."
        ),
        PermissionItem(
            id: "microphone",
            name: "Microphone",
            settingsLocation: "System Settings > Privacy & Security > Microphone",
            purpose: "Records your voice only when you start voice input."
        ),
        PermissionItem(
            id: "speech-recognition",
            name: "Speech Recognition",
            settingsLocation: "System Settings > Privacy & Security > Speech Recognition",
            purpose: "Used when on-device Apple voice typing is chosen."
        ),
        PermissionItem(
            id: "input-monitoring",
            name: "Input Monitoring",
            settingsLocation: "System Settings > Privacy & Security > Input Monitoring",
            purpose: "Detects when you click, scroll, press a key, or press Escape twice to stop Pip."
        ),
        PermissionItem(
            id: "camera",
            name: "Camera",
            settingsLocation: "System Settings > Privacy & Security > Camera",
            purpose: "Declared in Info.plist and PermissionManager on main (not requested by Pip tasks)."
        ),
        PermissionItem(
            id: "login-items",
            name: "Open at login",
            settingsLocation: "System Settings > General > Login Items & Extensions",
            purpose: "Opens Canopy when you log in, if turned on by you."
        )
    ]
}
