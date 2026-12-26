import AppKit
import CanopyBrainClient
import Foundation

/// Conversation-only. There is deliberately no representation for arguments,
/// evidence, text, targets, consent or permissions.
struct AppHints {
    struct Scope: Equatable {
        let bundle: String
        let build: String
        let launch: Date

        @MainActor static func current(_ target: DesktopTarget) -> Self? {
            guard target.window != nil, let app = NSRunningApplication(processIdentifier: target.pid),
                  !app.isTerminated, app.bundleIdentifier == target.bundle,
                  let launch = app.launchDate, let url = app.bundleURL,
                  let info = Bundle(url: url), info.bundleIdentifier == target.bundle,
                  let build = info.infoDictionary?["CFBundleVersion"] as? String,
                  (1...64).contains(build.utf8.count),
                  build.range(of: #"^[0-9][A-Za-z0-9.]*$"#, options: .regularExpression) != nil else { return nil }
            return Self(bundle: target.bundle, build: build, launch: launch)
        }
    }

    struct Entry {
        let scope: Scope
        let operation: AppOperationHint
        let expiry: ContinuousClock.Instant
    }

    private(set) var entries: [Entry] = []
    var enabled = false {
        didSet { if !enabled { clear() } }
    }

    mutating func clear() { entries.removeAll() }

    mutating func forget(bundle: String) { entries.removeAll { $0.scope.bundle == bundle } }

    mutating func record(_ kind: String, result: DesktopResult, in scope: Scope,
                         now: ContinuousClock.Instant = .now) {
        guard enabled, let operation = AppOperationHint(rawValue: kind) else { return }
        entries.removeAll {
            $0.expiry <= now || ($0.scope.bundle == scope.bundle && ($0.scope != scope || $0.operation == operation))
        }
        guard result.ok, result.verified, !result.partialChange, result.dispatchCertainty == .observedEffect else { return }
        entries.insert(Entry(scope: scope, operation: operation, expiry: now + .seconds(1800)), at: 0)
        if entries.count > 24 { entries.removeLast() }
    }

    func matching(_ scope: Scope, now: ContinuousClock.Instant = .now) -> [AppOperationHint] {
        guard enabled else { return [] }
        return entries.filter { $0.scope == scope && $0.expiry > now }.map(\.operation)
    }
}

extension LiveSessionController {
    func hintScope(for target: DesktopTarget?, executor: DesktopActionExecutor) -> AppHints.Scope? {
        guard appExperience.hints.enabled, plannerLocalOnly, !preferences.unreadable,
              !external, !conversations.isPrivate, !progressPrivate, !liveEnabled,
              !executor.hasSensitiveContent, !executor.captureHeld, !executor.scopeRevoked,
              lesson == nil, activeMode == .drive, let target, target == boundTarget,
              executor.observedTarget == target else { return nil }
        return AppHints.Scope.current(target)
    }
}
