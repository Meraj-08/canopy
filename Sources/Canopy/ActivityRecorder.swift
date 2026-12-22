import CanopyEngine
import Foundation

/// Cost evidence for exactly one finished task, keyed by that task's run ID.
/// Session-wide or cumulative spend must never be turned into one of these.
struct TaskCostEvidence: Equatable {
    let runID: UUID
    let microUSD: Int
    let basis: CostBasis
}

/// Writes one safe receipt per finished task. Receipts hold counts, timing, outcome,
/// a model identifier and a cost verdict, never prompts, screen contents or task text.
@MainActor
final class ActivityRecorder {
    private let archive: ReceiptArchive

    init(archive: ReceiptArchive = ReceiptArchive()) {
        self.archive = archive
    }

    /// Cost stays unknown until task-specific evidence arrives through `attach`.
    @discardableResult
    func record(_ run: Run, route: RouteMetadata? = nil) -> Bool {
        record(RunReceipt(run), route: route)
    }

    /// A task already on disk is left alone, so a repeated finish event after a
    /// restart cannot duplicate it or erase a cost attached earlier.
    @discardableResult
    func record(_ receipt: RunReceipt, route: RouteMetadata? = nil) -> Bool {
        guard let stored = try? archive.list(), !stored.contains(where: { $0.id == receipt.id }) else { return false }
        let item = RunReceipt(
            version: receipt.version, id: receipt.id, phase: receipt.phase,
            actions: receipt.actions, observations: receipt.observations, timeline: receipt.timeline,
            issue: receipt.issue, dispatchCertainty: receipt.dispatchCertainty,
            route: route ?? receipt.route, timing: receipt.timing,
            cost: CostMetadata(microUSD: 0, estimated: false, basis: .unknown), reason: receipt.reason)
        return (try? archive.append(item)) != nil
    }

    /// Adds a cost that arrived after the task finished. It only touches the receipt with
    /// the same run ID, and only while that receipt's cost is still unknown.
    @discardableResult
    func attach(_ evidence: TaskCostEvidence) -> Bool {
        guard evidence.microUSD >= 0, evidence.basis != .unknown,
              evidence.basis.carriesAmount || evidence.microUSD == 0,
              let stored = try? archive.list(),
              let position = stored.firstIndex(where: { $0.id == evidence.runID }),
              case let old = stored[position],
              old.cost == nil || old.cost?.basis == .unknown else { return false }
        let item = RunReceipt(
            version: old.version, id: old.id, phase: old.phase, actions: old.actions,
            observations: old.observations, timeline: old.timeline, issue: old.issue,
            dispatchCertainty: old.dispatchCertainty, effectID: old.effectID,
            attemptID: old.attemptID, observationID: old.observationID, comparison: old.comparison,
            route: old.route, timing: old.timing,
            cost: CostMetadata(microUSD: evidence.microUSD, estimated: evidence.basis == .estimate,
                               basis: evidence.basis),
            reason: old.reason)
        guard (try? archive.append(item)) != nil else { return false }
        // Appending moves a receipt to the front, so put the newer ones back above it.
        for newer in stored[..<position].reversed() { try? archive.append(newer) }
        return true
    }
}
