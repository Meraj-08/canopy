import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation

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
}

extension PermissionManager {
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
}
