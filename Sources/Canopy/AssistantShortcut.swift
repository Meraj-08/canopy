import AppKit
import Carbon
import Combine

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

@MainActor
final class AssistantShortcutController: NSObject, ObservableObject {
    private static let defaultsKey = "canopy.assistantGlobalShortcut"
    private static let hotKeyID = EventHotKeyID(signature: 0x436E7079, id: 1)

    @Published private(set) var preferred: AssistantShortcut
    @Published private(set) var active: AssistantShortcut?
    @Published private(set) var status = ""

    private let toggle: () -> Void
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    init(toggle: @escaping () -> Void) {
        preferred = UserDefaults.standard.string(forKey: Self.defaultsKey)
            .flatMap(AssistantShortcut.init(rawValue:)) ?? .controlSpace
        self.toggle = toggle
    }

    func start() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr else { return OSStatus(eventNotHandledErr) }
            let signature = identifier.signature
            let id = identifier.id
            let controller = Unmanaged<AssistantShortcutController>.fromOpaque(context)
            return MainActor.assumeIsolated {
                guard signature == AssistantShortcutController.hotKeyID.signature,
                      id == AssistantShortcutController.hotKeyID.id else {
                    return OSStatus(eventNotHandledErr)
                }
                controller.takeUnretainedValue().toggle()
                return noErr
            }
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        refresh()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(inputSourcesChanged(_:)),
            name: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    func select(_ shortcut: AssistantShortcut) {
        preferred = shortcut
        UserDefaults.standard.set(shortcut.rawValue, forKey: Self.defaultsKey)
        refresh()
    }

    func stop() {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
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

    private func refresh() {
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
