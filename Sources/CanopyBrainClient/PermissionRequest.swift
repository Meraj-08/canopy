import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation
import Security

extension CanopyPermission {
    /// The page title in System Settings > Privacy & Security, which macOS has renamed twice.
    public var settingsName: String { settingsName(on: ProcessInfo.processInfo.operatingSystemVersion) }

    func settingsName(on macOS: OperatingSystemVersion) -> String {
        switch self {
        case .accessibility:
            (macOS.majorVersion, macOS.minorVersion) >= (27, 3) ? "System & App Protection Override" : rawValue
        case .screenRecording:
            macOS.majorVersion >= 15 ? "Screen & System Audio Recording" : rawValue
        case .microphone, .camera, .inputMonitoring:
            rawValue
        }
    }

    /// Where the user allows Canopy once macOS has been asked. The 27.3 page has no switches: an app that
    /// asked is either in the list or in the + menu, and macOS then shows its own review.
    public var allowStep: String { allowStep(on: ProcessInfo.processInfo.operatingSystemVersion) }

    func allowStep(on macOS: OperatingSystemVersion) -> String {
        let page = "Privacy & Security > \(settingsName(on: macOS))"
        guard self == .accessibility, settingsName(on: macOS) != rawValue else { return "In \(page), switch on Canopy." }
        return "In \(page), allow Canopy. If it is not listed, press + and pick Canopy under Recently Requested."
    }

    /// macOS may keep answering "no" to a running app after the switch is turned on.
    public var mayNeedReopen: Bool { self == .inputMonitoring || self == .screenRecording }
}

/// How much Canopy may control. Since macOS 27.3 the user can allow chosen apps only.
public enum AccessibilityReach: Sendable, Equatable {
    case none, chosenApps, allApps
}

extension PermissionManager {
    public static var accessibilityReach: AccessibilityReach {
        // True since macOS 27.3 even when only one app is allowed.
        guard AXIsProcessTrusted() else { return .none }
        guard let everyApp = everyAppOption else { return .allApps }
        return AXIsProcessTrustedWithOptions(everyApp as CFDictionary) ? .allApps : .chosenApps
    }

    /// The only place Canopy asks macOS for access. Call it from a button the user pressed: macOS shows
    /// its own dialog and offers Canopy on the matching page, and only the user can allow it there.
    @MainActor public static func ask(for permission: CanopyPermission) async {
        switch permission {
        case .accessibility:
            var options = everyAppOption ?? [:]
            options[constant("kAXTrustedCheckOptionPrompt") ?? "AXTrustedCheckOptionPrompt" as CFString] = kCFBooleanTrue
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        case .inputMonitoring: _ = CGRequestListenEventAccess()
        case .screenRecording: _ = CGRequestScreenCaptureAccess()
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .camera: _ = await AVCaptureDevice.requestAccess(for: .video)
        }
    }

    /// Looked up at run time so the app still builds with, and runs on, versions before 27.3.
    private static var everyAppOption: [CFString: CFTypeRef]? {
        guard let target = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
        return [target: all]
    }

    private static func constant(_ name: String) -> CFString? {
        let everyImage = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlsym(everyImage, name)?
            .assumingMemoryBound(to: Unmanaged<CFString>.self).pointee.takeUnretainedValue()
    }

    /// The signature rule macOS ties a grant to. An ad-hoc build gets a new one every time.
    public static func signatureRequirement() -> String? {
        var code: SecCode?
        var file: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopyDesignatedRequirement(file, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }
}

/// Remembers which signature last held each permission. If the signature has changed and the permission
/// is gone, macOS is still listing the older build, whose switch does nothing for this one.
public struct PermissionGrantHistory {
    public static let defaultsKey = "canopy.permissionSignatures"
    private let defaults: UserDefaults
    private let signature: String?

    public init(defaults: UserDefaults = .standard, signature: String? = PermissionManager.signatureRequirement()) {
        self.defaults = defaults
        self.signature = signature
    }

    private var recorded: [String: String] {
        defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }

    public func record(_ snapshot: PermissionSnapshot) {
        guard let signature else { return }
        var next = recorded
        for permission in CanopyPermission.allCases where snapshot.isGranted(permission) {
            next[permission.rawValue] = signature
        }
        if next != recorded { defaults.set(next, forKey: Self.defaultsKey) }
    }

    public func belongsToOlderBuild(_ permission: CanopyPermission, in snapshot: PermissionSnapshot) -> Bool {
        guard !snapshot.isGranted(permission), let signature, let old = recorded[permission.rawValue] else { return false }
        return old != signature
    }
}
