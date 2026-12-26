import AppKit
import CanopyBrainClient
import CanopySpeech
import Foundation

/// Conversation-local hints. No labels, document text, coordinates or grants.
struct AppExperience {
    struct Route: Identifiable {
        let id = UUID()
        let target: DesktopTarget
        var capabilities: Set<String>
    }

    var hints = AppHints()
    private(set) var routes: [Route] = []
    private var recovery: [(bundle: String, remaining: Int)] = []

    mutating func verified(_ kind: String, in target: DesktopTarget) {
        guard target.window != nil else { return }
        let capability: String
        switch kind {
        case "move_window", "maximize": capability = "Arrange"
        case "ax_press", "click", "ax_invoke": capability = "Controls"
        case "ax_set", "type": capability = "Edit"
        case "scroll": capability = "Scroll"
        default: return
        }
        let bundle = target.bundle
        var known = routes.first { $0.target.bundle == bundle }?.capabilities ?? []
        known.insert(capability)
        routes.removeAll { $0.target.bundle == bundle }
        routes.insert(Route(target: target, capabilities: known), at: 0)
        if routes.count > 8 { routes.removeLast() }
        if let index = recovery.firstIndex(where: { $0.bundle == bundle }) {
            recovery[index].remaining -= 1
            if recovery[index].remaining == 0 { recovery.remove(at: index) }
        }
    }

    mutating func takeover(in bundle: String) {
        hints.forget(bundle: bundle)
        recovery.removeAll { $0.bundle == bundle }
        recovery.append((bundle, 3))
        if recovery.count > 8 { recovery.removeFirst() }
    }

    func pace(for bundle: String, selected: CursorSpeedPreset) -> CursorSpeedPreset {
        guard recovery.contains(where: { $0.bundle == bundle }) else { return selected }
        return selected == .quick ? .standard : .calm
    }
}

extension LiveSessionController {
    var canSwitchWorkspaceMode: Bool {
        !liveEnabled && !external && !workspaceRecording && !reviewedVoice.isActive &&
            pendingApproval == nil && correctionPhase == .idle && lesson == nil && !nativeActionPending
    }

    var backgroundDestinations: [AppExperience.Route] {
        guard activeMode == .background, chosenMode == .act, canRecord, !external,
              !conversations.isPrivate, voiceDraftReview.stage == .idle, !draft.reviewingVoice,
              !draft.claudeExternalAgent, !workspaceRecording,
              pausedTask == nil, reviewedWatchSubmission == nil, !correctionControlAvailable(draft.text)
        else { return [] }
        return appExperience.routes
    }

    func paceForTarget(_ target: DesktopTarget?) -> CursorSpeedPreset {
        let selected = preferences.effective.actionPace
        guard let target, !external, !conversations.isPrivate else { return selected }
        return appExperience.pace(for: target.bundle, selected: selected)
    }
}

extension DesktopTarget {
    /// Refresh AX identity without activating an application or reading its content.
    @MainActor static func backgroundWindow(pid: pid_t) -> DesktopTarget? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              let bundle = app.bundleIdentifier, AXIsProcessTrusted() else { return nil }
        let root = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(root, 0.2) == .success else { return nil }
        for key in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(root, key as CFString, &value)
            if status == .noValue || status == .attributeUnsupported { continue }
            guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return DesktopTarget(pid: pid, bundle: bundle, window: (value as! AXUIElement))
        }
        return nil
    }
}
