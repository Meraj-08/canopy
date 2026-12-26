import CoreGraphics
@preconcurrency import ApplicationServices

/// What macOS reports about windows. Reading these never captures a picture.
package struct WindowFacts {
    package enum DriverProvenance: String, Sendable {
        case unknown
        case screenCaptureKit = "screen-capture-kit"
        case injectedWindowFacts = "injected-window-facts"
    }

    package var driverProvenance: DriverProvenance = .injectedWindowFacts
    package var permitted: @MainActor () -> Bool
    package var focused: @MainActor (DesktopTarget, AXUIElement) -> WindowCaptureScope?
    package var listed: @MainActor (UInt32) -> [[String: Any]]?
    package var find: @MainActor (WindowCaptureScope) async throws -> (id: UInt32, display: DisplayGeometry?)?

    @MainActor package static let live = WindowFacts(
        driverProvenance: .screenCaptureKit,
        permitted: { CGPreflightScreenCaptureAccess() },
        focused: { WindowCaptureScope.focused(pid: $0.pid, bundle: $0.bundle, observedWindow: $1) },
        listed: { CGWindowListCopyWindowInfo(.optionIncludingWindow, $0) as? [[String: Any]] },
        find: { try await windowIdentity($0) }
    )

    // Keep SCWindow off the actor boundary on SDKs where it is not Sendable.
    private static func windowIdentity(_ scope: WindowCaptureScope) async throws -> (id: UInt32, display: DisplayGeometry?)? {
        try await LiveScreenCapturer.resolveWithDisplay(scope: scope, privacy: CapturePrivacyFilter())
            .map { ($0.window.windowID, $0.display) }
    }
}

/// Sharing names and text without pictures. The window passes the same checks as for a
/// picture, but nothing on it is captured.
extension WindowFrameStream {
    /// The first send can suspend while the window changes. Only a fresh check
    /// after it returns can release this query to the planner.
    @MainActor package static func sendVoiceText(
        stage: @MainActor () async throws -> Void,
        stillCurrent: @MainActor () -> Bool,
        confirm: @MainActor () async throws -> Void
    ) async throws -> Bool {
        try await stage()
        guard !Task.isCancelled, stillCurrent() else { return false }
        try await confirm()
        return true
    }

    /// Call before reading the window. Nil means its text must not be shared.
    package func verifyForText() async -> WindowCaptureScope? {
        let scope: WindowCaptureScope
        switch evaluateScope() {
        case .unchanged(let current):
            scope = current
        case .layoutChanged(let moved):
            // The same window somewhere else, as between two pictures.
            guard case .layoutRecovered = handleObservedLayoutChange(moved).status else { return nil }
            scope = moved
        case .invalid:
            return nil
        }
        let consent = consentRevision
        let source = generation
        guard let found = try? await windows.find(scope), !Task.isCancelled,
              consent == consentRevision, source == generation else { return nil }
        return pin(WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, windowID: found.id,
                                      bounds: scope.bounds, display: found.display ?? scope.display))
    }

    /// Call after reading the window, right before sending and again after it.
    package func allowsText(of elements: [AXElementSnapshot], from observed: DesktopTarget?,
                            scope: WindowCaptureScope?, verified: WindowCaptureScope) -> Bool {
        guard target == observed, let scope, !WindowCaptureScope.containsSecureControl(in: elements) else { return false }
        return scope.invalidationReason(comparedTo: verified) == nil && consentIsCurrent && currentScope == verified
    }
}
