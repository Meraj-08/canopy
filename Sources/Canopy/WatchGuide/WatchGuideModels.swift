import CanopyBrainClient
import CanopyCore
import Foundation

// MARK: - Watch Screen State & Actions

/// What kind of long-running job Pip can watch locally in a window (SPEC 3.6).
typealias WatchKind = PipWatchKind

/// A new picker always starts at ten minutes. No indefinite or persisted grants.
enum WatchLimit: Int, CaseIterable, Sendable {
    case tenMinutes = 10, oneHour = 60, fourHours = 240, eightHours = 480

    var seconds: Int { rawValue * 60 }
    var title: String {
        switch self {
        case .tenMinutes: "10 minutes"
        case .oneHour: "1 hour"
        case .fourHours, .eightHours: "\(rawValue / 60) hours"
        }
    }
}

enum WatchWords {
    static let keepOpen = "Keep the window open and don’t minimize it. If another job starts in the same window, Pip may not notice."
    static let closerLook = "Look closer once if the status is unclear"
    static let closerHelp = "Pip checks one changed status on this Mac, such as “Upload has finished”."
    static let nextStep = "Suggest what to do next"
    static let localReading = "Pip reads this window on this Mac only"
}

extension PipWatchKind: Identifiable {
    var id: String { rawValue }
    var title: String { rawValue }
    var noun: String { rawValue.lowercased() }

    var symbol: String {
        switch self {
        case .export: "square.and.arrow.up"
        case .download: "arrow.down.circle"
        case .upload: "arrow.up.circle"
        case .render: "film"
        case .build: "hammer"
        }
    }

    var finishedHeadline: String {
        switch self {
        case .export, .download, .render:
            "The window says the \(noun) finished. Open the file to check it."
        case .upload:
            "The window says the upload finished. Check the destination."
        case .build:
            "The window says the build finished. Check the build output."
        }
    }

    var failedHeadline: String { failureMessage(diskFull: false) }

    func failureMessage(diskFull: Bool) -> String {
        switch self {
        case .export where diskFull:
            "The window says the export failed. Check the space on your disk."
        case .export, .download, .render:
            "The window says the \(noun) failed. Check the message there."
        case .upload:
            "The window says the upload failed. Check your connection and destination."
        case .build:
            "The window says the build failed. Check the build log."
        }
    }
}

/// Display-only identity of the window being watched. Never holds raw bundle IDs or PIDs.
struct WatchWindowCandidate: Equatable, Sendable {
    var appName: String
    var windowTitle: String?

    init(appName: String, windowTitle: String? = nil) {
        self.appName = appName
        self.windowTitle = windowTitle
    }
}

/// Live local status read from the watched window (SPEC 3.6).
struct WatchProgress: Equatable, Sendable {
    var kind: WatchKind
    var window: WatchWindowCandidate
    /// Status text reported by the window itself, e.g. "Building CanopyTests (142 of 208 files)".
    var statusText: String?
    /// Percentage reported by the window (0...100), or nil when none is shown.
    var percent: Int?
    var elapsedSeconds: Int
    var limitSeconds: Int
    var failureOnly: Bool

    init(kind: WatchKind, window: WatchWindowCandidate, statusText: String? = nil,
         percent: Int? = nil, elapsedSeconds: Int = 0, limitSeconds: Int = WatchLimit.tenMinutes.seconds,
         failureOnly: Bool = false) {
        self.kind = kind
        self.window = window
        self.statusText = statusText
        self.percent = percent.map { min(100, max(0, $0)) }
        self.elapsedSeconds = max(0, elapsedSeconds)
        self.limitSeconds = max(1, limitSeconds)
        self.failureOnly = failureOnly
    }
}

/// Terminal details reported from the watched window.
struct WatchOutcome: Equatable, Sendable {
    var kind: WatchKind
    var window: WatchWindowCandidate
    /// Exact status detail reported by the window, when available.
    var detail: String?
    var headline: String?
    var elapsedSeconds: Int?

    init(kind: WatchKind, window: WatchWindowCandidate, detail: String? = nil, elapsedSeconds: Int? = nil,
         headline: String? = nil) {
        self.kind = kind
        self.window = window
        self.detail = detail
        self.headline = headline
        self.elapsedSeconds = elapsedSeconds.map { max(0, $0) }
    }
}

/// Every Watch state from SPEC 3.6.
enum WatchPhase: Equatable, Sendable {
    /// Choosing a window; nil means no focusable window is currently selected.
    case choosingWindow(WatchWindowCandidate?)
    /// Checking whether the selected job is running in the window.
    case checking(kind: WatchKind, window: WatchWindowCandidate, failureOnly: Bool)
    /// Actively reading local status from the window.
    case watching(WatchProgress)
    /// Window reports the job finished.
    case finished(WatchOutcome)
    /// Window reports the job failed.
    case failed(WatchOutcome)
    /// Pip lost track of the window and stopped watching.
    case lost(kind: WatchKind, window: WatchWindowCandidate)
    /// The selected time limit elapsed.
    case timedOut(kind: WatchKind, window: WatchWindowCandidate, elapsedSeconds: Int)
    /// No matching job is running in the window.
    case nothingRunning(kind: WatchKind, window: WatchWindowCandidate)
}

/// Complete view model for the Watch panel.
struct WatchScreenState: Equatable, Sendable {
    var phase: WatchPhase
    var selectedKind: WatchKind
    var limit: WatchLimit
    var failureOnly: Bool
    /// Shown once on the first Watch if macOS notifications have not been decided yet.
    var notificationNote: String?
    var localizedNotice: String?

    var needsElapsedTimer: Bool {
        if case .watching = phase { return true }
        return false
    }

    init(phase: WatchPhase, selectedKind: WatchKind = .export, limit: WatchLimit = .tenMinutes,
         failureOnly: Bool = false, notificationNote: String? = nil, localizedNotice: String? = nil) {
        self.phase = phase
        self.selectedKind = selectedKind
        self.limit = limit
        self.failureOnly = failureOnly
        self.notificationNote = notificationNote
        self.localizedNotice = localizedNotice
    }

    var pipExpression: MascotExpression {
        switch phase {
        case .choosingWindow: .idle
        case .checking, .watching: .watching
        case .finished: .done
        case .failed, .lost, .nothingRunning: .blocked
        case .timedOut: .stopped
        }
    }

    var appName: String? {
        switch phase {
        case .choosingWindow(let window): window?.appName
        case .checking(_, let window, _): window.appName
        case .watching(let progress): progress.window.appName
        case .finished(let outcome), .failed(let outcome): outcome.window.appName
        case .lost(_, let window), .timedOut(_, let window, _), .nothingRunning(_, let window):
            window.appName
        }
    }
}

/// Every user action Watch views can emit.
/// Rule S17: Watch never clicks, types, or opens any file or app.
enum WatchAction: Equatable, Sendable {
    case selectKind(WatchKind)
    case selectLimit(WatchLimit)
    case setFailureOnly(Bool)
    case startWatching
    case refreshWindow
    case stopWatching
    case watchAgain
    case dismiss
}

// MARK: - Guide Screen State & Actions

/// How the active Guide step stands (SPEC 3.5 & 3.9).
enum GuideStepStatus: Equatable, Sendable {
    /// Pip outlines the control and watches for the user to complete the step.
    case pointing
    /// Pip cannot automatically detect completion of this step.
    case waitingForUserConfirmation
    /// The target control is not visible on screen.
    case controlNotVisible(windowName: String)
    /// The user asked for live voice guiding (or had it on before); SPEC 3.9 refusal.
    case liveVoiceUnavailable
    /// Guide finished all steps.
    case completed(summary: String?)
    /// Guide was stopped by the user.
    case stopped
}

/// One control outlined on screen in Guide mode.
struct GuideOutlineTarget: Equatable, Sendable {
    var rect: CGRect
    /// Short action label next to the outline, e.g. "Click File".
    var label: String
    var stepNumber: Int?

    init(rect: CGRect, label: String, stepNumber: Int? = nil) {
        self.rect = rect
        self.label = label
        self.stepNumber = stepNumber
    }
}

/// Lifecycle of the optional online written hint (SPEC 3.5).
enum GuideWrittenHintPhase: Equatable, Sendable {
    case collapsed
    case composing(question: String, secretBlocked: Bool = false)
    case sending(question: String)
    case answered(question: String, answer: String)
    case unavailable(message: String)
}

/// State for the optional online written hint inside Guide.
/// Hidden when `isAvailable` is false ("Keep everything on this Mac" is on,
/// never set, or no key is connected).
struct GuideWrittenHintState: Equatable, Sendable {
    var isAvailable: Bool
    var company: String
    var modelName: String
    var phase: GuideWrittenHintPhase

    init(isAvailable: Bool = false, company: String = "Google",
         modelName: String = "Gemini 3.5 Flash-Lite", phase: GuideWrittenHintPhase = .collapsed) {
        self.isAvailable = isAvailable
        self.company = company
        self.modelName = modelName
        self.phase = phase
    }

    /// Computes availability from the local-only preference and key presence.
    /// When `localOnly` was never set (`nil`), keeping everything on this Mac is treated as on.
    init(localOnly: Bool?, hasKey: Bool, company: String = "Google",
         modelName: String = "Gemini 3.5 Flash-Lite", phase: GuideWrittenHintPhase = .collapsed) {
        self.isAvailable = !(localOnly ?? true) && hasKey
        self.company = company
        self.modelName = modelName
        self.phase = phase
    }

    var disclosureText: String {
        "Only this question goes to \(company). No microphone, screen, files or history. This may cost up to $0.25."
    }

    static func canSend(_ question: String) -> Bool {
        WrittenHint.validQuestion(question) && RequestGuard.allows(question)
    }
}

/// Complete view model for the Guide panel.
struct GuideStepState: Equatable, Sendable {
    var appName: String
    var windowTitle: String?
    /// Current step index (1-based) when reported; nil when unknown.
    var stepNumber: Int?
    /// Total steps ONLY when truly known (design-notes.md #6).
    var totalSteps: Int?
    var instruction: String
    var status: GuideStepStatus
    var outline: GuideOutlineTarget?
    var writtenHint: GuideWrittenHintState?

    init(appName: String, windowTitle: String? = nil, stepNumber: Int? = nil, totalSteps: Int? = nil,
         instruction: String, status: GuideStepStatus = .pointing,
         outline: GuideOutlineTarget? = nil, writtenHint: GuideWrittenHintState? = nil) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.stepNumber = stepNumber
        self.totalSteps = totalSteps
        self.instruction = instruction
        self.status = status
        self.outline = outline
        self.writtenHint = writtenHint
    }

    var pipExpression: MascotExpression {
        switch status {
        case .pointing, .waitingForUserConfirmation: .guiding
        case .controlNotVisible, .liveVoiceUnavailable: .blocked
        case .completed: .done
        case .stopped: .stopped
        }
    }

    var stepTitle: String {
        guard let stepNumber else { return instruction }
        if let totalSteps, totalSteps >= stepNumber {
            return "Step \(stepNumber) of \(totalSteps) · \(instruction)"
        }
        return "Step \(stepNumber) · \(instruction)"
    }
}

/// Every user action Guide views can emit.
/// Rule S17: Guide never clicks, types, or opens anything; no callback leads to input.
/// Live voice guiding is off and has no button or start action.
enum GuideAction: Equatable, Sendable {
    case nextStep
    case showAgain
    case done
    case acknowledgeLiveVoiceUnavailable
    case openHint
    case updateHintQuestion(String)
    case sendHint(String)
    case cancelHint
    case closeHint
}

// MARK: - Time Formatting

enum WatchGuideFormatting {
    static func clock(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        if minutes >= 60 { return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds) }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func duration(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        if minutes >= 60 {
            let remainder = clamped % 3600
            return "\(minutes / 60)h" + (remainder == 0 ? "" : " " + duration(remainder))
        }
        if minutes == 0 { return "\(seconds)s" }
        if seconds == 0 { return "\(minutes)m" }
        return "\(minutes)m \(seconds)s"
    }
}
