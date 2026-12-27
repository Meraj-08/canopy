import CanopyBrainClient
import CanopyCore
import Foundation
import SwiftUI
import NaturalLanguage

enum PipWatchNotification: Equatable, Sendable {
    case completionOrFailure, failureOnly
    case named(String)

    var namedText: String? {
        if case .named(let text) = self { return text }
        return nil
    }

    func reviewMessage(hasWindow: Bool, language: PipWatchLanguage) -> String {
        guard namedText != nil else {
            return hasWindow ? "Review the job and choose Start watching." :
                "Focus the intended app and open the Watch picker to review the job."
        }
        return hasWindow
            ? language.choose("Review the window and exact text, then choose Start watching.",
                              "विंडो और सटीक टेक्स्ट देखें, फिर निगरानी शुरू करें।",
                              "Window aur exact text check karein, phir Start watching chunein.")
            : language.choose("Which window should I watch? Focus the window you want.",
                              "कौन-सी विंडो देखूँ? उसे सामने लाएँ।",
                              "Kaunsi window dekhun? Apni window saamne laayein.")
    }
}

enum PipWatchLanguage: Equatable, Sendable {
    case english, hindi, hinglish

    func choose(_ english: String, _ hindi: String, _ hinglish: String) -> String {
        switch self {
        case .english: english
        case .hindi: hindi
        case .hinglish: hinglish
        }
    }
}

enum PipWatchKind: String, CaseIterable, Sendable {
    case export = "Export", download = "Download", build = "Build", upload = "Upload", render = "Render"

    enum Signal: Hashable, Sendable { case running, completed, failed }

    // Whole native labels only. Never interpret a log, document, command or percentage as success.
    func signal(_ label: String) -> Signal? {
        guard let text = normalizedLabel(label) else { return nil }
        let noun = rawValue.lowercased()
        let verb = noun + "ing"
        if text == verb || text == noun + " in progress" || reportsStart(label) || runningPercent(label) != nil {
            return .running
        }
        if ["complete", "completed", "finished", "succeeded"].contains(where: { text == noun + " " + $0 }) {
            return .completed
        }
        return text == noun + " failed" || reportsFullDisk(label) ? .failed : nil
    }

    func reportsFullDisk(_ label: String) -> Bool {
        guard self == .export, let text = normalizedLabel(label) else { return false }
        return ["export failed: disk full", "export failed: not enough disk space"].contains(text)
    }

    // Only these complete auxiliary-verb constructions qualify for optional analysis.
    // The tagger cannot supply the job, choose the outcome or parse arbitrary text.
    enum Verb: String, CaseIterable, Sendable {
        case completed, finished, succeeded, failed

        var expected: Signal { self == .failed ? .failed : .completed }
        var lemma: String {
            switch self {
            case .completed: "complete"
            case .finished: "finish"
            case .succeeded: "succeed"
            case .failed: "fail"
            }
        }

        func check() -> Bool {
            let tagger = NLTagger(tagSchemes: [.lemma])
            let phrase = "It has " + rawValue
            tagger.string = phrase
            tagger.setLanguage(.english, range: phrase.startIndex..<phrase.endIndex)
            let (tag, _) = tagger.tag(at: phrase.index(before: phrase.endIndex), unit: .word, scheme: .lemma)
            return tag?.rawValue == lemma
        }
    }

    func extendedVerb(_ label: String) -> Verb? {
        guard let text = normalizedLabel(label) else { return nil }
        return Verb.allCases.first { text == rawValue.lowercased() + " has " + $0.rawValue }
    }

    private func normalizedLabel(_ label: String) -> String? {
        guard label.utf8.count <= 96 else { return nil }
        var text = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["...", "…", "."] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
            break
        }
        return text
    }

    func reportsStart(_ label: String) -> Bool {
        normalizedLabel(label) == rawValue.lowercased() + " started"
    }

    func runningPercent(_ label: String) -> Int? {
        let prefix = rawValue.lowercased() + "ing "
        guard let text = normalizedLabel(label), text.hasPrefix(prefix), text.hasSuffix("%") else { return nil }
        let digits = text.dropFirst(prefix.count).dropLast()
        guard let number = Int(digits), (0...100).contains(number), String(number) == digits else { return nil }
        return number
    }

    func result(_ signal: Signal, hints: Bool, language: PipWatchLanguage = .english, diskFull: Bool = false) -> String {
        if language != .english {
            let noun = switch self {
            case .export: "एक्सपोर्ट"
            case .download: "डाउनलोड"
            case .build: "बिल्ड"
            case .upload: "अपलोड"
            case .render: "रेंडर"
            }
            let hindi = signal == .failed ? "\(noun) विफल हुआ।" : "\(noun) पूरा हुआ।"
            let hinglish = signal == .failed ? "fail ho gaya." : "poora ho gaya."
            return language.choose("", "विंडो की स्थिति के अनुसार \(hindi)",
                                   "Window ke status ke mutabik \(rawValue.lowercased()) \(hinglish)")
        }
        let status = signal == .failed ? "failure" : "completion"
        let message = "The window reports \(rawValue.lowercased()) \(status)."
        guard hints else { return message }
        if signal == .failed { return failureMessage(diskFull: diskFull) }
        return finishedHeadline
    }
}

@MainActor
final class PipWatchController: ObservableObject {
    enum Phase: Equatable {
        case closed, choosing(String), establishing(PipWatchKind), watching(PipWatchKind)
        case ended(String), notice(String)
    }

    @Published private(set) var phase: Phase = .closed
    @Published private(set) var selectedKind = PipWatchKind.export
    @Published private(set) var notification = PipWatchNotification.completionOrFailure
    @Published private(set) var limit = WatchLimit.tenMinutes
    private var language = PipWatchLanguage.english
    private var candidate: WatchWindowCandidate?
    private var startedAt: ContinuousClock.Instant?
    private var outcome: WatchPhase?
    @Published private(set) var progress: Int?
    private var target: DesktopTarget?
    private var application: NSRunningApplication?
    private var eligible: PipWatchSession.Eligible?
    private var task: Task<Void, Never>?
    private var removeObserver: PipWatchFocus.Callback?
    private let observeEvents: PipWatchEvents.Install?
    private var removeEvents: PipWatchFocus.Callback?
    private var sleeper: Task<Void, Never>?
    private var pendingChange = false
    @Published private(set) var assistsWithVerbs = false
    private let verifyVerb: (PipWatchKind.Verb) -> Bool

    func allowVerbCheck(_ enabled: Bool) {
        guard case .choosingWindow = screen?.phase, notification.namedText == nil else { return }
        assistsWithVerbs = enabled
    }

    private var generation = UUID()
    private let now: () -> ContinuousClock.Instant
    private let wait: (@MainActor () async throws -> Void)?
    typealias Read = @MainActor (DesktopTarget, PipWatchKind) async -> PipWatchReading?
    private let read: Read?
    private let observeFocus: PipWatchFocus.Install?
    private let bind: PipWatchSession.Bind

    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         wait: (@MainActor () async throws -> Void)? = nil,
         observeFocus: PipWatchFocus.Install? = nil,
         observeEvents: PipWatchEvents.Install? = nil,
         verifyVerb: @escaping (PipWatchKind.Verb) -> Bool = { $0.check() },
         bind: @escaping PipWatchSession.Bind = PipWatchSession.bind,
         tally: WatchTally? = nil,
         read: Read? = nil) {
        self.verifyVerb = verifyVerb
        self.tally = tally ?? WatchTally()
        self.now = now
        self.wait = wait
        self.observeFocus = observeFocus
        self.observeEvents = observeEvents
        self.bind = bind
        self.read = read
    }

    deinit {
        task?.cancel()
        sleeper?.cancel()
        if let removeEvents { Task { @MainActor in removeEvents() } }
        if let removeObserver { Task { @MainActor in removeObserver() } }
    }

    let tally: WatchTally

    private func close(as next: Phase, result: WatchPhase? = nil) {
        if let startedAt {
            let ending: WatchTally.Ending = switch (next, result) {
            case (_, .finished), (_, .failed): .alerted
            case (_, .timedOut): .timedOut
            case (_, .nothingRunning): .nothingRunning
            case (.ended, _): .quiet
            case (.notice, _): .lost
            default: .stopped
            }
            tally.ended(ending, after: now() - startedAt)
        }
        outcome = result
        startedAt = nil
        if next == .closed { candidate = nil }
        generation = UUID()
        assistsWithVerbs = false
        task?.cancel()
        task = nil
        sleeper?.cancel()
        sleeper = nil
        pendingChange = false
        removeEvents?()
        removeEvents = nil
        let remove = removeObserver
        removeObserver = nil
        remove?()
        target = nil
        application = nil
        eligible = nil
        phase = next
    }

    func dismiss() { close(as: .closed) }

    func cancelPicker() {
        if case .choosing = phase { dismiss() }
    }

    func beforeCommand(_ kind: String, destination: DesktopTarget?) {
        guard kind != "inspect", kind != "verify", let target else { return }
        if destination == nil || destination?.pid == target.pid { unavailable() }
    }

    @discardableResult
    func startBackground(hints: Bool, current: @MainActor () -> DesktopTarget?,
                         allowed: @escaping PipWatchSession.Eligible) -> Task<Void, Never>? {
        guard let target, current() == target else {
            if notification.namedText != nil { prepare(nil, notification: notification, language: language) }
            else { unavailable() }
            return nil
        }
        return start(selectedKind, hints: hints) { allowed() ? target : nil }
    }

    func prepare(_ candidate: DesktopTarget?, kind: PipWatchKind = .export,
                 notification: PipWatchNotification = .completionOrFailure,
                 language: PipWatchLanguage = .english) {
        dismiss()
        limit = .tenMinutes
        selectedKind = kind
        self.notification = notification
        self.language = language
        guard let candidate, candidate.window != nil else {
            if notification.namedText != nil {
                phase = .notice(language.choose(
                    "Which window should I watch? Focus it, then choose Check focused window.",
                    "कौन-सी विंडो देखूँ? उसे सामने लाएँ, फिर चुनी हुई विंडो की जाँच करें।",
                    "Kaunsi window dekhun? Use saamne laayen, phir focused window check karein."
                ))
                return
            }
            phase = .notice(language.choose(
                "Focus an accessible app window. Watch is unavailable in Private mode or during a task.",
                "किसी सुलभ ऐप विंडो को सामने लाएँ। निजी मोड या किसी कार्य के दौरान निगरानी उपलब्ध नहीं है।",
                "Ek accessible app window saamne laayen. Private mode ya task ke dauraan Watch available nahi hai."
            ))
            return
        }
        application = NSRunningApplication(processIdentifier: candidate.pid)
        self.candidate = WatchWindowCandidate(appName: application?.localizedName ?? "the selected app")
        target = candidate
        eligible = bind(candidate)
        phase = .choosing(candidate.bundle)
    }

    func select(_ kind: PipWatchKind) {
        guard case .choosingWindow = screen?.phase, notification.namedText == nil else { return }
        selectedKind = kind
    }

    @discardableResult
    func start(_ kind: PipWatchKind, hints: Bool,
               current: @escaping @MainActor () -> DesktopTarget?) -> Task<Void, Never>? {
        guard case .choosing = phase, let target else { return nil }
        guard current() == target else { dismiss(); return nil }
        guard let stillEligible = eligible, stillEligible() else { unavailable(); return nil }
        let token = generation
        let stop: PipWatchEvents.Stop = { [weak self] reason in
            guard let self, self.generation == token else { return }
            self.unavailable(reason)
        }
        let observation = if let observeFocus {
            observeFocus(target.pid) { stop(.unavailable) }
        } else {
            PipWatchSession.install(pid: target.pid, stopped: stop)
        }
        guard let remove = observation else { unavailable(); return nil }
        guard generation == token else { remove(); return nil }
        removeObserver = remove
        selectedKind = kind
        let start = now()
        startedAt = start
        progress = nil
        let limit = self.limit
        let end = start + .seconds(limit.seconds)
        phase = .establishing(kind)
        guard generation == token else { return nil }
        let namedText = notification.namedText
        let read = self.read
        task = Task { [weak self, wait, read, now, tally] in
            @MainActor func check() async -> Result<PipWatchReading?, PipWatchStop> {
                let began = now()
                defer { tally.checked(for: now() - began) }
                if let read { return .success(await read(target, kind)) }
                guard let window = target.window else { return .failure(.unavailable) }
                do {
                    return .success(try await PipWatchSampling.shared.sample(
                        pid: target.pid, window: .init(window), kind: kind, namedText: namedText, until: end
                    ))
                } catch { return .failure(error) }
            }
            var delay = 2
            var anchor: PipWatchReading?
            var previousStart: ContinuousClock.Instant?
            while let started = self?.beginRead(token: token, end: end, previous: previousStart,
                                               target: target, current: current, stillEligible: stillEligible) {
                let sample = await check()
                @MainActor func validated(_ sample: Result<PipWatchReading?, PipWatchStop>) -> PipWatchReading? {
                    guard let self, checkScope(token: token, target: target, current: current,
                                               stillEligible: stillEligible) else { return nil }
                    let observed = now()
                    guard checkDeadline(observed, end: end) else { return nil }
                    if case .failure(let reason) = sample {
                        unavailable(reason)
                        return nil
                    }
                    guard observed - started < .seconds(2), case .success(let reading?) = sample,
                          reading.continues(anchor) else {
                        unavailable()
                        return nil
                    }
                    return reading
                }
                guard var reading = validated(sample) else { return }
                if anchor == nil, wait == nil, namedText != nil {
                    self?.subscribe(token: token, pid: target.pid, handle: reading.handle)
                    guard self?.generation == token else { return }
                }
                if reading.signal != .running, anchor != nil || namedText != nil {
                    // A scan can outlive the label it read. Confirm even when AX
                    // notifications are unsupported, within the original deadline.
                    self?.pendingChange = false
                    let confirmation = await check()
                    guard let latest = validated(confirmation) else { return }
                    let sameStatus = if namedText != nil {
                        reading.namedMatch != nil && latest.namedMatch == reading.namedMatch &&
                            latest.signal == .completed && latest.continues(reading)
                    } else {
                        latest.signal == reading.signal || (limit == .tenMinutes && latest.signal == .failed)
                    }
                    guard self?.pendingChange == false, sameStatus
                    else {
                        self?.unavailable()
                        return
                    }
                    let confirmedFullDisk = reading.diskFull && latest.diskFull
                    reading = latest
                    reading.diskFull = confirmedFullDisk
                }
                guard let next = self?.accept(reading, anchor: anchor, kind: kind, token: token,
                                              started: started, end: end, hints: hints, target: target,
                                              current: current, stillEligible: stillEligible) else { return }
                previousStart = started
                guard self?.generation == token else { return }
                if anchor == nil, wait == nil, namedText == nil {
                    self?.subscribe(token: token, pid: target.pid, handle: next.handle)
                    guard self?.generation == token else { return }
                }
                delay = Self.nextDelay(after: delay, moved: anchor == nil || anchor?.percent != next.percent)
                anchor = next
                do {
                    if let wait { try await wait() }
                    else {
                        let timer = self?.schedule(delay: delay, end: end)
                        await timer?.value
                        guard self?.generation == token else { return }
                        self?.sleeper = nil
                        if self?.pendingChange == true {
                            self?.pendingChange = false
                            // Coalesce noisy AX changes without spawning work per event.
                            // Extended sessions permit at most one poll per two seconds,
                            // plus one immediate terminal confirmation.
                            let debounce = ContinuousClock.now + .milliseconds(250)
                            let earliest = limit == .tenMinutes ? debounce : max(debounce, started + .seconds(2))
                            try await Task.sleep(until: min(end, earliest), clock: .continuous)
                            guard self?.generation == token else { return }
                            self?.pendingChange = false
                        }
                    }
                } catch {
                    if self?.generation == token { self?.dismiss() }
                    return
                }
            }
        }
        return task
    }

    /// Seconds until the next check. A job that shows no change is checked less often.
    static func nextDelay(after delay: Int, moved: Bool) -> Int { moved ? 2 : min(delay * 2, 5) }

    private func subscribe(token: UUID, pid: pid_t, handle: PipWatchHandle) {
        let wake: PipWatchFocus.Callback = { [weak self] in
            guard let self, generation == token else { return }
            pendingChange = true
            sleeper?.cancel()
        }
        let revoke: PipWatchEvents.Stop = { [weak self] reason in
            guard self?.generation == token else { return }
            self?.unavailable(reason)
        }
        let remove = if let observeEvents {
            observeEvents(pid, handle, wake) { revoke(.windowClosed) }
        } else {
            PipWatchEvents.install(pid: pid, handle: handle, wake: wake, revoke: revoke)
        }
        guard generation == token else { remove?(); return }
        removeEvents = remove
    }

    private func schedule(delay: Int, end: ContinuousClock.Instant) -> Task<Void, Never>? {
        guard !pendingChange else { return nil }
        let deadline = min(ContinuousClock.now + .seconds(delay), end)
        sleeper = Task { do { try await Task.sleep(until: deadline, clock: .continuous) } catch {} }
        return sleeper
    }

    private func unavailable(_ reason: PipWatchStop = .unavailable) {
        if notification.namedText != nil {
            let observedReason: PipWatchStop = reason == .unavailable && application?.isTerminated == true
                ? .appQuit : reason
            let message = switch observedReason {
            case .windowClosed: language.choose("Watch stopped. The selected window closed.",
                                                "निगरानी बंद हुई। चुनी हुई विंडो बंद हो गई।",
                                                "Watch band ho gaya. Chuni hui window band ho gayi.")
            case .windowMinimized: language.choose("Watch stopped. The selected window was minimized.",
                                                   "निगरानी बंद हुई। चुनी हुई विंडो छोटी कर दी गई।",
                                                   "Watch band ho gaya. Chuni hui window minimize ho gayi.")
            case .appQuit: language.choose("Watch stopped. The selected app quit.",
                                           "निगरानी बंद हुई। चुना हुआ ऐप बंद हो गया।",
                                           "Watch band ho gaya. Chuni hui app band ho gayi.")
            case .ambiguousText: language.choose("Pip couldn’t confirm one matching label. Which exact text should I watch?",
                                                  "एक मेल खाता लेबल तय नहीं हो सका। कौन-सा सटीक टेक्स्ट देखूँ?",
                                                  "Ek matching label confirm nahi hua. Kaunsa exact text dekhun?")
            case .unavailable: language.choose("Watch stopped. Pip lost access to the selected window or label.",
                                               "निगरानी बंद हुई। चुनी हुई विंडो या लेबल अब सुलभ नहीं है।",
                                               "Watch band ho gaya. Chuni hui window ya label ab accessible nahi hai.")
            }
            close(as: .notice(message))
            return
        }
        close(as: .notice(language.choose(
            "Watch stopped. Pip lost track of the selected job or window.",
            "निगरानी बंद हुई। चुने गए काम या विंडो की स्थिति की पुष्टि नहीं हो सकी।",
            "Watch band ho gaya. Pip selected job ya window ko track nahi kar saka."
        )))
    }

    private func checkScope(token: UUID, target: DesktopTarget,
                            current: @MainActor () -> DesktopTarget?,
                            stillEligible: PipWatchSession.Eligible) -> Bool {
        guard generation == token else { return false }
        guard !Task.isCancelled else { dismiss(); return false }
        guard current() == target else { dismiss(); return false }
        guard stillEligible() else { unavailable(); return false }
        return generation == token
    }

    private func checkDeadline(_ instant: ContinuousClock.Instant, end: ContinuousClock.Instant) -> Bool {
        guard instant < end else {
            close(as: .notice(language.choose(
                "Watch ended after \(limit.title).", "निगरानी \(limit.rawValue) मिनट बाद समाप्त हुई।",
                "Watch \(limit.rawValue) minute baad khatam ho gaya."
            )), result: candidate.map { .timedOut(kind: selectedKind, window: $0, elapsedSeconds: limit.seconds) })
            return false
        }
        return true
    }

    private func beginRead(token: UUID, end: ContinuousClock.Instant, previous: ContinuousClock.Instant?,
                           target: DesktopTarget, current: @MainActor () -> DesktopTarget?,
                           stillEligible: PipWatchSession.Eligible) -> ContinuousClock.Instant? {
        guard checkScope(token: token, target: target, current: current, stillEligible: stillEligible) else { return nil }
        let started = now()
        guard checkDeadline(started, end: end) else { return nil }
        if let previous, started - previous >= .seconds(8) {
            unavailable()
            return nil
        }
        return started
    }

    private func accept(_ reading: PipWatchReading, anchor: PipWatchReading?, kind: PipWatchKind,
                        token: UUID, started: ContinuousClock.Instant, end: ContinuousClock.Instant, hints: Bool,
                        target: DesktopTarget, current: @MainActor () -> DesktopTarget?,
                        stillEligible: PipWatchSession.Eligible) -> PipWatchReading? {
        if reading.signal == .running {
            let reported = reading.displayedPercent
            if progress != reported { progress = reported }
            if anchor == nil { phase = .watching(kind) }
            var next = reading
            next.percent = reported ?? anchor?.displayedPercent
            next.fraction = next.fraction ?? anchor?.fraction
            return next
        }
        if let text = notification.namedText, var window = candidate {
            window.windowTitle = reading.windowTitle
            let place = window.windowTitle.map { "“\($0)” (\(window.appName))" } ?? window.appName
            let time = Date.now.formatted(date: .abbreviated, time: .standard)
            let message = anchor == nil
                ? language.choose("\(place) already showed “\(text)” when Watch started at \(time).",
                                  "निगरानी शुरू हुई तो \(place) में “\(text)” पहले से दिख रहा था (\(time))।",
                                  "Watch shuru hua tab \(place) mein “\(text)” pehle se dikh raha tha (\(time)).")
                : language.choose("\(place) showed “\(text)” at \(time).",
                                  "\(place) में “\(text)” दिखा (\(time))।",
                                  "\(place) mein “\(text)” dikha (\(time)).")
            close(as: .notice(message), result: .finished(.init(kind: kind, window: window, headline: message)))
            return nil
        }
        guard anchor != nil else {
            close(as: .notice(language.choose(
                "Pip found no running \(kind.rawValue.lowercased()). Start Watch while the job is in progress.",
                "कोई काम जारी नहीं मिला। काम शुरू होने के बाद निगरानी चालू करें।",
                "Koi running job nahi mila. Jab job chal raha ho tab Watch start karein."
            )), result: candidate.map { .nothingRunning(kind: selectedKind, window: $0) })
            return nil
        }
        if let verb = reading.verb {
            guard assistsWithVerbs, verb.expected == reading.signal else { unavailable(); return nil }
            assistsWithVerbs = false // reserve the sole call before invoking the on-device tagger
            guard generation == token else { return nil }
            let confirmed = verifyVerb(verb)
            guard checkScope(token: token, target: target, current: current, stillEligible: stillEligible),
                  checkDeadline(now(), end: end) else { return nil }
            guard confirmed, !pendingChange, now() - started < .seconds(2) else { unavailable(); return nil }
        }
        if notification == .failureOnly && reading.signal == .completed {
            close(as: .ended(language.choose("Watch ended.", "निगरानी समाप्त हुई।", "Watch khatam ho gaya.")))
        } else {
            let message = kind.result(reading.signal, hints: hints, language: language, diskFull: reading.diskFull)
            let result = candidate.map { window -> WatchPhase in
                let outcome = WatchOutcome(kind: selectedKind, window: window, elapsedSeconds: elapsed,
                                           headline: message)
                return reading.signal == .failed ? .failed(outcome) : .finished(outcome)
            }
            close(as: .notice(message), result: result)
        }
        return nil
    }
}

extension PipWatchController {
    private var elapsed: Int {
        guard let startedAt else { return 0 }
        return min(limit.seconds, max(0, Int((now() - startedAt).components.seconds)))
    }

    var screen: WatchScreenState? {
        let failureOnly = notification == .failureOnly
        let display: WatchPhase
        var localizedNotice: String?
        switch phase {
        case .closed, .ended: return nil
        case .choosing: display = .choosingWindow(candidate)
        case .establishing:
            guard let candidate else { return nil }
            display = .checking(kind: selectedKind, window: candidate, failureOnly: failureOnly)
        case .watching:
            guard let candidate else { return nil }
            display = .watching(.init(kind: selectedKind, window: candidate, percent: progress,
                                      elapsedSeconds: elapsed, limitSeconds: limit.seconds, failureOnly: failureOnly))
        case .notice(let message):
            if language != .english || notification.namedText != nil { localizedNotice = message }
            if let outcome { display = outcome }
            else if let candidate { display = .lost(kind: selectedKind, window: candidate) }
            else { display = .choosingWindow(nil) }
        }
        return .init(phase: display, selectedKind: selectedKind, limit: limit,
                     failureOnly: failureOnly, localizedNotice: localizedNotice)
    }

    func receive(_ action: WatchAction, hints: Bool, current: @MainActor () -> DesktopTarget?,
                 allowed: @escaping PipWatchSession.Eligible) {
        switch action {
        case .selectKind(let kind):
            select(kind)
        case .selectLimit(let choice):
            guard case .choosing = phase else { return }
            limit = choice
        case .setFailureOnly(let enabled):
            guard case .choosingWindow = screen?.phase, notification.namedText == nil else { return }
            notification = enabled ? .failureOnly : .completionOrFailure
        case .startWatching:
            guard case .choosing = phase else { return }
            startBackground(hints: hints, current: current, allowed: allowed)
        case .refreshWindow:
            if case .choosing = phase, notification.namedText != nil {
                prepare(current(), notification: notification, language: language)
                return
            }
            guard case .choosingWindow(nil) = screen?.phase else { return }
            let checkLabels = assistsWithVerbs
            prepare(current(), kind: selectedKind, notification: notification, language: language)
            allowVerbCheck(checkLabels)
        case .watchAgain:
            guard case .notice = phase else { return }
            prepare(current(), kind: selectedKind, notification: notification, language: language)
        case .stopWatching, .dismiss: dismiss()
        }
    }
}

struct PipWatchPanel: View {
    let current: @MainActor () -> DesktopTarget?
    let allowed: PipWatchSession.Eligible
    @ObservedObject var watch: PipWatchController
    @AppStorage("canopy.pip.watchHints") private var hints = false

    var body: some View {
        if let state = watch.screen {
            if let text = watch.notification.namedText {
                namedCard(state, text: text)
            } else if state.needsElapsedTimer {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let currentState = watch.screen { card(currentState) }
                }
            } else {
                card(state)
            }
        }
    }

    private func namedCard(_ state: WatchScreenState, text: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Watch for “\(text)”").font(.canopyCallout)
            switch state.phase {
            case .choosingWindow(let window):
                if let window {
                    Text("Look for this exact label in the selected window in \(window.appName).").font(.canopyCaption)
                    Picker("Watch for up to", selection: Binding(
                        get: { watch.limit }, set: { send(.selectLimit($0)) }
                    )) {
                        ForEach(WatchLimit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text("Pip reads this window on this Mac only. Keep it open.").font(.canopyCaption)
                } else if let message = state.localizedNotice {
                    Text(message).font(.canopyCallout)
                }
                if window != nil {
                    Button("Check focused window") { send(.refreshWindow) }.buttonStyle(.link)
                }
                HStack {
                    if window != nil { Button("Start watching") { send(.startWatching) } }
                    else { Button("Check focused window") { send(.refreshWindow) } }
                    Button("Cancel") { send(.dismiss) }
                }
            case .checking, .watching:
                Text(watch.phase == .establishing(state.selectedKind) ? "Checking the selected window…" :
                        "Watching the window in \(state.appName ?? "the selected app").").font(.canopyCaption)
                Button("Stop watching") { send(.stopWatching) }
            default:
                if let message = state.localizedNotice { Text(message).font(.canopyCallout) }
                HStack {
                    Button("Watch again") { send(.watchAgain) }
                    Button("Dismiss") { send(.dismiss) }
                }
            }
        }
        .padding(Theme.Space.l)
        .frame(width: Theme.Size.panelWidth, alignment: .leading)
        .canopyPanelSurface(shadow: true)
    }

    private func send(_ action: WatchAction) {
        watch.receive(action, hints: hints, current: current, allowed: allowed)
    }

    private func card(_ state: WatchScreenState) -> some View {
        WatchPanelCard(state: state, verbCheck: Binding(
            get: { watch.assistsWithVerbs }, set: { watch.allowVerbCheck($0) }
        ), hints: $hints, send: send)
    }
}
