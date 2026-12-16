import Foundation

public enum Mode: String, CaseIterable, Sendable {
    case guide = "Guide", preview = "Preview", assist = "Foreground Assist"
}

public enum Outcome: String, Sendable {
    case guided, previewed, verified, blocked, ambiguous, stale, cancelled, incomplete, unknown, busy
}

public struct Receipt: Sendable {
    public let outcome: Outcome
    public let message: String
}

public actor Coordinator {
    private var active: DispatchPermit?
    private let journal: Journal?
    private let timeout: Duration

    public init(journal: Journal? = nil, timeout: Duration = .seconds(2)) {
        self.journal = journal
        self.timeout = timeout
    }

    public func stop() { active?.cancel() }

    public func run(command: String, mode: Mode, driver: any WindowDriver,
                    permit: DispatchPermit = DispatchPermit(),
                    highlight: @Sendable (Target) async -> Void = { _ in }) async -> Receipt {
        guard active == nil else { return Receipt(outcome: .busy, message: "Another request is running.") }
        active = permit
        defer { active = nil; permit.cancel() }
        let id = UUID()
        var pending = false
        func end(_ outcome: Outcome, _ message: String) -> Receipt {
            if pending {
                do { try journal?.finish(id, outcome) }
                catch { return Receipt(outcome: .unknown, message: "Journal unavailable. Inspect Field Notes before retrying.") }
            }
            return Receipt(outcome: outcome, message: message)
        }
        let cancelled = Receipt(outcome: .cancelled, message: "Stopped before dispatch.")
        guard !permit.isCancelled else { return cancelled }
        let words = command.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() }
        guard words.count == 2, words[0] == "open", ["atlas","birch","harbor"].contains(words[1])
        else { return end(.blocked, "Try Open Atlas, Open Birch or Open Harbor.") }
        do {
            let initial = try driver.observe()
            let matches = initial.targets.filter { $0.title.lowercased() == words[1] }
            guard matches.count <= 1 else { return end(.ambiguous, "Several notes match. Resolve the duplicate before continuing.") }
            guard let target = matches.first, target.id == "note." + words[1],
                  initial.targets.filter({ $0.id == target.id }).count == 1,
                  !target.frame.isEmpty, !target.frame.isInfinite else {
                return end(.blocked, "No unique supported control found.")
            }
            guard !permit.isCancelled else { return cancelled }
            await highlight(target)
            guard !permit.isCancelled else { return cancelled }
            guard try driver.observe() == initial else { return end(.stale, "Window or target changed. Run again.") }
            switch mode {
            case .guide: return end(.guided, "Select \(target.title) in Field Notes.")
            case .preview: return end(.previewed, "Would press \(target.id) and check the selected title and ID.")
            case .assist: break
            }
            func matchesSelection(_ state: Snapshot) -> Bool {
                state.selectedID == target.id && state.selectedTitle == target.title
            }
            if matchesSelection(initial) { return end(.verified, "Already open · \(target.title) · \(target.id)") }
            guard !permit.isCancelled else { return cancelled }
            try journal?.intent(id)
            pending = true
            try driver.press(target, in: initial, permit: permit)
            guard permit.dispatched else { return end(.blocked, "The driver did not dispatch the action.") }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            repeat {
                guard !permit.isCancelled else { return end(.unknown, "Stopped after dispatch. Inspect the note.") }
                let current = try driver.observe()
                guard current.window == initial.window else { return end(.unknown, "Window changed after dispatch.") }
                if matchesSelection(current) {
                    return end(.verified, "Opened \(current.selectedTitle) · \(current.selectedID)")
                }
                if ContinuousClock.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(60))
            } while true
            return end(.incomplete, "Could not verify the selected title and ID. No retry.")
        } catch {
            if permit.dispatched { return end(.unknown, "Action may have happened. Inspect Field Notes.") }
            if permit.isCancelled { return end(.cancelled, cancelled.message) }
            return end(.blocked, error.localizedDescription)
        }
    }
}
