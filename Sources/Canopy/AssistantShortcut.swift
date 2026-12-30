import CanopyBrainClient
import AppKit
import Carbon
import Combine
import CanopySpeech

enum AssistantShortcut: String, CaseIterable {
    case controlSpace, controlOptionSpace, controlShiftSpace, disabled

    var title: String {
        switch self {
        case .controlSpace: "Control–Space"
        case .controlOptionSpace: "Control–Option–Space"
        case .controlShiftSpace: "Control–Shift–Space"
        case .disabled: "Off"
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .controlSpace: UInt32(controlKey)
        case .controlOptionSpace: UInt32(controlKey | optionKey)
        case .controlShiftSpace: UInt32(controlKey | shiftKey)
        case .disabled: 0
        }
    }

    var systemModifiers: UInt {
        switch self {
        case .controlSpace: NSEvent.ModifierFlags.control.rawValue
        case .controlOptionSpace: NSEvent.ModifierFlags([.control, .option]).rawValue
        case .controlShiftSpace: NSEvent.ModifierFlags([.control, .shift]).rawValue
        case .disabled: 0
        }
    }

    var candidates: [Self] {
        self == .disabled ? [] : [self] + Self.allCases.filter { $0 != self && $0 != .disabled }
    }

    func conflicts(with preferences: [String: Any], multipleInputSources: Bool = false) -> Bool {
        if multipleInputSources {
            // macOS can use the standard input-source bindings before they are
            // written to the symbolic hotkey preferences.
            if self == .controlSpace, preferences["60"] == nil { return true }
            if self == .controlOptionSpace, preferences["61"] == nil { return true }
        }
        let relevantModifiers = NSEvent.ModifierFlags([.control, .option, .shift, .command]).rawValue
        return preferences.values.contains { value in
            guard let entry = value as? [String: Any], entry["enabled"] as? Bool == true,
                  let binding = entry["value"] as? [String: Any],
                  let parameters = binding["parameters"] as? [Int], parameters.count >= 3,
                  parameters[1] == kVK_Space, parameters[2] >= 0 else { return false }
            return UInt(parameters[2]) & relevantModifiers == systemModifiers
        }
    }
}

struct ShortcutGesture {
    enum Phase { case idle, tap, waiting, holding, consumed }
    private(set) var phase = Phase.idle
    private var started = ContinuousClock.now
    private var eligible = false

    mutating func down(enabled: Bool, available: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        guard phase == .idle else { return false }
        started = now
        phase = enabled ? .waiting : .tap
        eligible = available
        return true
    }

    mutating func begin(available: Bool) -> Bool {
        guard phase == .waiting else { return false }
        phase = eligible && available ? .holding : .consumed
        return phase == .holding
    }

    func expired(now: ContinuousClock.Instant = .now) -> Bool {
        phase != .tap && now - started >= .seconds(30)
    }

    // A timeout stops audio once, but only key-up ends repeat suppression.
    mutating func poll(chordDown: Bool, busy: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        guard chordDown else { return release() == .holding }
        guard phase == .holding, busy || expired(now: now) else { return false }
        cancel()
        return true
    }

    mutating func release() -> Phase {
        defer { phase = .idle }
        return phase
    }

    mutating func cancel() {
        if phase != .idle { phase = .consumed }
    }
}

@MainActor
extension GoalDraft {
    func reviewShortcut(_ transcript: String, take: VoiceTake? = nil) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            load(transcript, voiceDerived: true)
        } else {
            pendingTranscript = transcript
        }
        voiceHints.stage(take.flatMap { VoiceHint(transcript, take: $0) }, pendingReview: pendingTranscript != nil)
    }
}

@MainActor
final class AssistantShortcutController: NSObject, ObservableObject {
    private static let defaultsKey = "canopy.assistantGlobalShortcut"
    private static let hotKeyID = EventHotKeyID(signature: 0x436E7079, id: 1)

    @Published private(set) var preferred: AssistantShortcut
    @Published private(set) var active: AssistantShortcut?
    @Published private(set) var status = ""

    private static let holdKey = "canopy.holdToTalk"
    @Published private(set) var holdEnabled: Bool
    private let defaults: UserDefaults
    private let assistant: AssistantPanelController
    private let session: LiveSessionController
    private var gesture = ShortcutGesture()
    private var token: UUID?
    private var watchdog: Task<Void, Never>?
    private var escapeMonitor: Any?
    private var visibility: AnyCancellable?
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    init(assistant: AssistantPanelController, session: LiveSessionController, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferred = defaults.string(forKey: Self.defaultsKey)
            .flatMap(AssistantShortcut.init(rawValue:)) ?? .controlSpace
        holdEnabled = defaults.bool(forKey: Self.holdKey)
        self.assistant = assistant
        self.session = session
    }

    func setHoldEnabled(_ enabled: Bool) {
        revoke()
        holdEnabled = enabled
        defaults.set(enabled, forKey: Self.holdKey)
    }

    private var available: Bool {
        assistant.isVisible && session.canRecord && session.pendingApproval == nil
    }

    private var chordDown: Bool {
        guard let active else { return false }
        let flags = CGEventSource.flagsState(.combinedSessionState).rawValue
        let required = UInt64(active.systemModifiers)
        return CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Space))
            && flags & required == required
    }

    private func pressed() {
        guard gesture.down(enabled: holdEnabled, available: available), holdEnabled else { return }
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if self.gesture.begin(available: self.available && self.chordDown && !self.gesture.expired()) {
                self.assistant.showExpanded()
                self.session.workspaceRecording = false
                self.token = self.session.reviewedVoice.beginShortcut(stillHeld: { [weak self] in
                    guard let self else { return false }
                    return self.gesture.phase == .holding && self.chordDown && !self.gesture.expired()
                        && self.assistant.isVisible && !self.session.isRunning && !self.session.liveEnabled
                }) { [weak self] text in
                    guard let self, self.available, self.holdEnabled else { return }
                    self.session.draft.reviewShortcut(text, take: self.session.reviewedVoice.deliveringTake)
                    self.assistant.showExpanded()
                }
            }
            while !Task.isCancelled && self.gesture.phase != .idle {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                let down = self.chordDown
                if !down {
                    // Give Carbon a turn to deliver the normal release.
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                let busy = self.session.isRunning || self.session.liveEnabled
                if self.gesture.poll(chordDown: down, busy: busy) { self.cancelHold() }
            }
        }
    }

    private func released() {
        watchdog?.cancel()
        watchdog = nil
        if gesture.phase == .holding && (gesture.expired() || session.isRunning || session.liveEnabled) {
            cancelHold()
        }
        switch gesture.release() {
        case .tap, .waiting:
            if assistant.isVisible { assistant.hide() } else { assistant.activate() }
        case .holding:
            if let token { session.reviewedVoice.endShortcut(token, review: true) }
        default: break
        }
    }

    private func cancelHold() {
        gesture.cancel()
        if let token { session.reviewedVoice.endShortcut(token, review: false) }
        token = nil
    }

    private func revoke() {
        watchdog?.cancel()
        watchdog = nil
        cancelHold()
        gesture = ShortcutGesture()
    }

    func start() {
        visibility = assistant.$isVisible.sink { [weak self] visible in
            if !visible { self?.cancelHold() }
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == kVK_Escape { self?.cancelHold() }
            return event
        }
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let signature = identifier.signature
            let id = identifier.id
            let controller = Unmanaged<AssistantShortcutController>.fromOpaque(context)
            return MainActor.assumeIsolated {
                guard signature == AssistantShortcutController.hotKeyID.signature,
                      id == AssistantShortcutController.hotKeyID.id else {
                    return OSStatus(eventNotHandledErr)
                }
                let shortcut = controller.takeUnretainedValue()
                if pressed { shortcut.pressed() } else { shortcut.released() }
                return noErr
            }
        }, 2, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        refresh()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(inputSourcesChanged(_:)),
            name: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    func select(_ shortcut: AssistantShortcut) {
        preferred = shortcut
        defaults.set(shortcut.rawValue, forKey: Self.defaultsKey)
        refresh()
    }

    func stop() {
        visibility = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        revoke()
        unregisterHotKey()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    @objc private func applicationActivated(_ notification: Notification) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              application.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return }
        refresh()
    }

    @objc private func inputSourcesChanged(_ notification: Notification) {
        refresh()
    }

    static func refreshBinding(previous: AssistantShortcut?, register: () -> AssistantShortcut?,
                               revoke: () -> Void) {
        let current = register()
        if current == nil || current != previous { revoke() }
    }

    private func refresh() {
        Self.refreshBinding(previous: active, register: {
            updateRegistration()
            return active
        }, revoke: revoke)
    }

    private func updateRegistration() {
        unregisterHotKey()
        active = nil
        guard preferred != .disabled else {
            status = "Global shortcut is off"
            return
        }
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        let preferences = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain)
            as? [String: Any] ?? [:]
        let inputSourceFilter = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ] as [String: Any]
        let sources = TISCreateInputSourceList(inputSourceFilter as CFDictionary, false)?.takeRetainedValue()
        let multipleInputSources = sources.map { CFArrayGetCount($0) > 1 } ?? false
        if handler != nil {
            for candidate in preferred.candidates
                where !candidate.conflicts(with: preferences, multipleInputSources: multipleInputSources) {
                let result = RegisterEventHotKey(UInt32(kVK_Space), candidate.modifiers, Self.hotKeyID,
                    GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
                if result == noErr, hotKey != nil {
                    active = candidate
                    break
                }
            }
        }
        if active == preferred {
            status = "Global shortcut: \(preferred.title)"
        } else if let active {
            status = "\(preferred.title) unavailable. Using \(active.title)."
        } else {
            status = "\(preferred.title) unavailable. Open Assistant from the Dock or menu bar."
        }
    }

    private func unregisterHotKey() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}

extension AssistantShortcutController {
    var readiness: CanopyShortcutReadiness {
        let state: String
        if preferred == .disabled {
            state = "disabled"
        } else if active == preferred {
            state = "active"
        } else if active != nil {
            state = "fallback"
        } else if handler == nil {
            state = "unknown"
        } else {
            state = "unavailable"
        }
        return CanopyShortcutReadiness(
            preferred: preferred.rawValue,
            active: active?.rawValue,
            status: state
        )
    }
}

/// Local evidence for GoalDraft at submitDraft(). Never serialize or authorize
/// from it. Re-identify against the authorized frame, or ask to point again.
struct VoiceHint {
    enum Timing: Equatable {
        case unavailable
        case segments(origin: TimeInterval, [VoiceSegment])
    }

    let recording: UUID
    let revision: UUID
    let cues: [PointingReference]
    let timing: Timing
    let points: [VoicePointer]?
    let expires = ContinuousClock.now + .seconds(30)

    init?(_ text: String, take: VoiceTake) {
        let transfer = ParagraphIntent(text) == .new
        func mentions(_ phrase: String) -> [PointingReference] {
            guard transfer else { return PointingReference.cues(in: phrase) }
            // These demonstratives are specific to the transfer grammar.
            return phrase.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).flatMap { word in
                ["इस", "is", "ye"].contains(String(word)) ? [PointingReference.thisOne] :
                    PointingReference.cues(in: String(word))
            }
        }
        let cues = mentions(text)
        guard !cues.isEmpty else { return nil }
        self.cues = cues
        recording = take.id
        revision = take.revision
        let matches = take.segments.flatMap { segment in
            mentions(segment.text).map { ($0, segment) }
        }
        guard take.text == text, let origin = take.origin, origin.isFinite, matches.map({ $0.0 }) == cues,
              matches.allSatisfy({ $0.1.start >= 0 && $0.1.end > $0.1.start && $0.1.end <= 30 }) else {
            timing = .unavailable
            points = nil
            return
        }
        let segments = matches.map { $0.1 }
        timing = .segments(origin: origin, segments)
        let resolved = segments.compactMap { take.pointer(during: $0) }
        guard resolved.count == cues.count,
              cues.count == 1 || (cues.count == 2 && cues[0] != .moveItHere && cues[1] == .moveItHere
                && segments[0].end <= segments[1].start && resolved[0] != resolved[1]) else {
            points = nil
            return
        }
        points = resolved
    }
}

/// Read synchronously during submitDraft, before clearSubmittedDraft resets the editor.
@MainActor
final class VoiceHintStore {
    var staged: VoiceHint?
    var pending: VoiceHint?
    private var expiry: Task<Void, Never>?

    func current(at now: ContinuousClock.Instant = .now) -> VoiceHint? {
        if let staged, staged.expires <= now { self.staged = nil }
        if let pending, pending.expires <= now { self.pending = nil }
        return staged
    }

    func stage(_ hint: VoiceHint?, pendingReview: Bool) {
        staged = pendingReview ? nil : hint
        pending = pendingReview ? hint : nil
        expiry?.cancel()
        guard let deadline = hint?.expires else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            _ = self?.current()
        }
    }
}
