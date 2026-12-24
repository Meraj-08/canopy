import Foundation
import ServiceManagement

/// Real macOS login-item status for Canopy.
enum OpenAtLoginStatus: Equatable, Sendable {
    /// Canopy is registered to open when the user logs in.
    case enabled
    /// macOS requires the user to allow Canopy in System Settings > General > Login Items.
    case requiresApproval
    /// Canopy is not registered to open at login (default).
    case off
    /// Login-item management is unavailable (for example when running unbundled from a test or build folder).
    case unavailable

    var isOn: Bool {
        self == .enabled || self == .requiresApproval
    }

    var summary: String {
        switch self {
        case .enabled:
            "Canopy opens when you log in."
        case .requiresApproval:
            "Waiting for your approval in System Settings > General > Login Items."
        case .off:
            "Off."
        case .unavailable:
            "Available in the installed Canopy app."
        }
    }
}

/// Abstracts `SMAppService.mainApp` so unit tests never register or unregister the host app.
protocol LoginItemControlling: Sendable {
    func currentStatus() -> OpenAtLoginStatus
    func register() throws
    func unregister() throws
    func openLoginItemsSettings()
}

struct SystemLoginItemController: LoginItemControlling {
    func currentStatus() -> OpenAtLoginStatus {
        Self.mapStatus(SMAppService.mainApp.status)
    }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func mapStatus(_ status: SMAppService.Status) -> OpenAtLoginStatus {
        switch status {
        case .enabled:
            .enabled
        case .requiresApproval:
            .requiresApproval
        case .notRegistered:
            .off
        case .notFound:
            .unavailable
        @unknown default:
            .unavailable
        }
    }
}

/// Manages "Open Canopy when I log in" using macOS `SMAppService`.
///
/// Off by default. Initialization and `refresh()` only read the current macOS state
/// and never register or modify login items. Changes occur only when `setEnabled(_:)`
/// is called from an explicit user action.
@MainActor
final class OpenAtLoginService: ObservableObject {
    @Published private(set) var status: OpenAtLoginStatus
    @Published private(set) var errorMessage: String?

    private let controller: any LoginItemControlling

    init(controller: any LoginItemControlling = SystemLoginItemController()) {
        self.controller = controller
        self.status = controller.currentStatus()
    }

    /// Reads the real macOS state without changing registration.
    func refresh() {
        status = controller.currentStatus()
    }

    /// Call only in response to an explicit user click or toggle.
    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        let previous = controller.currentStatus()
        guard previous != .unavailable else {
            status = .unavailable
            errorMessage = "Open Canopy from Applications to change login settings. Nothing was changed."
            return
        }

        do {
            if enabled {
                try controller.register()
            } else {
                try controller.unregister()
            }
            status = controller.currentStatus()
        } catch {
            status = controller.currentStatus()
            if enabled && status == .requiresApproval {
                errorMessage = "Allow Canopy in System Settings > General > Login Items to finish turning this on."
            } else {
                errorMessage = enabled
                    ? "Couldn’t turn on Open at login. Nothing was changed. Try again in System Settings > General > Login Items."
                    : "Couldn’t turn off Open at login. Try removing Canopy in System Settings > General > Login Items."
            }
        }
    }

    func openSystemSettings() {
        controller.openLoginItemsSettings()
    }
}
