import CanopyEngine
import Foundation

/// Cost evidence for exactly one finished task, keyed by that task's run ID.
/// Session-wide or cumulative spend must never be turned into one of these.
struct TaskCostEvidence: Equatable {
    let runID: UUID
    let microUSD: Int
    let basis: CostBasis
}

extension Notification.Name {
    /// Posted after run history was cleared, so receipts still waiting to be saved are dropped.
    static let runHistoryCleared = Notification.Name("CanopyRunHistoryCleared")
}

enum ActivitySave: Equatable {
    case saved, duplicate, pending, failed
}

/// Writes one safe receipt per finished task. Receipts hold counts, timing, outcome,
/// a model identifier and a cost verdict, never prompts, screen contents or task text.
///
/// When another process briefly holds the archive lock, the receipt waits in a small
/// in-order queue and is retried without blocking. Any other error is permanent and is not retried.
@MainActor
final class ActivityRecorder {
    static let saveProblemText = "Canopy could not save the record of a recent task. The task itself was not affected."

    private enum Write { case saved, duplicate, busy, failed }

    private let archive: ReceiptArchive
    private let delays: [Duration]
    private let clock: () -> Date
    private var queue = [RunReceipt]()
    private var attempts = 0
    private var retry: Task<Void, Never>?
    private var clearObserver: NSObjectProtocol?

    /// Set once a receipt could not be saved; cleared by the next successful save.
    private(set) var saveProblem: String?
    /// Called when a waiting receipt is saved, dropped or given up on.
    var onChange: (() -> Void)?

    init(archive: ReceiptArchive = ReceiptArchive(),
         retryDelays: [Duration] = [.milliseconds(50), .milliseconds(100), .milliseconds(200),
                                    .milliseconds(400), .milliseconds(800)],
         center: NotificationCenter = .default,
         clock: @escaping () -> Date = { Date() }) {
        self.archive = archive
        self.clock = clock
        self.delays = retryDelays
        clearObserver = center.addObserver(
            forName: .runHistoryCleared, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropWaiting() }
        }
    }

    /// Cost stays unknown until task-specific evidence arrives through `attach`.
    @discardableResult
    func record(_ run: Run, route: RouteMetadata? = nil) -> Bool {
        submit(RunReceipt(run), route: route) == .saved
    }

    @discardableResult
    func record(_ receipt: RunReceipt, route: RouteMetadata? = nil) -> Bool {
        submit(receipt, route: route) == .saved
    }

    /// A task already stored or waiting is left alone, so a repeated finish event after a
    /// restart cannot duplicate it or erase a cost attached earlier.
    func submit(_ receipt: RunReceipt, route: RouteMetadata? = nil) -> ActivitySave {
        let item = RunReceipt(
            version: receipt.version, id: receipt.id, phase: receipt.phase,
            actions: receipt.actions, observations: receipt.observations, timeline: receipt.timeline,
            issue: receipt.issue, dispatchCertainty: receipt.dispatchCertainty,
            effectID: receipt.effectID, attemptID: receipt.attemptID,
            observationID: receipt.observationID, comparison: receipt.comparison,
            route: route ?? receipt.route, timing: receipt.timing,
            cost: CostMetadata(microUSD: 0, estimated: false, basis: .unknown), reason: receipt.reason,
            recordedAt: receipt.recordedAt ?? clock())
        if queue.contains(where: { $0.id == item.id }) { return .duplicate }
        // Behind a waiting receipt, keep order instead of writing around it.
        guard queue.isEmpty else {
            queue.append(item.sanitized())
            return .pending
        }
        switch write(item) {
        case .saved: return .saved
        case .duplicate: return .duplicate
        case .failed: fail(); return .failed
        case .busy:
            queue = [item.sanitized()]
            attempts = 0
            scheduleRetry()
            return .pending
        }
    }

    private func write(_ item: RunReceipt) -> Write {
        do {
            if try archive.list().contains(where: { $0.id == item.id }) { return .duplicate }
            try archive.append(item)
            saveProblem = nil
            return .saved
        } catch ReceiptArchive.Failure.busy {
            return .busy
        } catch {
            return .failed
        }
    }

    private func fail() {
        saveProblem = Self.saveProblemText
        onChange?()
    }

    private func scheduleRetry() {
        guard attempts < delays.count else {
            queue.removeAll()
            fail()
            return
        }
        let delay = delays[attempts]
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.drain()
        }
    }

    private func drain() {
        var changed = false
        while let next = queue.first {
            let result = write(next)
            if result == .busy { break }
            queue.removeFirst()
            changed = true
            if result == .failed { saveProblem = Self.saveProblemText }
        }
        if queue.isEmpty {
            retry = nil
            attempts = 0
            if changed { onChange?() }
        } else {
            attempts += 1
            if changed { onChange?() }
            scheduleRetry()
        }
    }

    private func dropWaiting() {
        retry?.cancel()
        retry = nil
        queue.removeAll()
        attempts = 0
    }

    /// Adds a cost that arrived after the task finished. It only touches the receipt with
    /// the same run ID, and only while that receipt's cost is still unknown.
    @discardableResult
    func attach(_ evidence: TaskCostEvidence) -> Bool {
        guard evidence.microUSD >= 0, evidence.basis != .unknown,
              evidence.basis.carriesAmount || evidence.microUSD == 0,
              let stored = try? archive.list(),
              let old = stored.first(where: { $0.id == evidence.runID }),
              Self.costIsUnknown(old) else { return false }
        let item = RunReceipt(
            version: old.version, id: old.id, phase: old.phase, actions: old.actions,
            observations: old.observations, timeline: old.timeline, issue: old.issue,
            dispatchCertainty: old.dispatchCertainty, effectID: old.effectID,
            attemptID: old.attemptID, observationID: old.observationID, comparison: old.comparison,
            route: old.route, timing: old.timing,
            cost: CostMetadata(microUSD: evidence.microUSD, estimated: evidence.basis == .estimate,
                               basis: evidence.basis),
            reason: old.reason, recordedAt: old.recordedAt)
        // One in-place write: on any failure the archive and its order are unchanged.
        return (try? archive.replace(item, only: Self.costIsUnknown)) != nil
    }

    private nonisolated static func costIsUnknown(_ receipt: RunReceipt) -> Bool {
        receipt.cost == nil || receipt.cost?.basis == .unknown
    }
}
