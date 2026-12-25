import CanopyBrainClient
import Combine
import Foundation

/// How watches ended and how much work they did since the app opened. Counts and
/// durations only, in memory: never a window, app, job or label.
///
/// The app cannot know that it missed a finished job. "Lost track" and "ran out of
/// time" are the endings where that can have happened, and the user was told.
@MainActor
final class WatchTally {
    enum Ending: CaseIterable { case alerted, quiet, lost, timedOut, nothingRunning, stopped }

    private(set) var endings: [Ending: Int] = [:]
    private(set) var checks = 0
    private(set) var checking = Duration.zero
    private(set) var watched = Duration.zero
    /// Ends with this object.
    private var clearObserver: AnyCancellable?

    init(center: NotificationCenter = .default) {
        clearObserver = center.publisher(for: .runHistoryCleared).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
    }

    var watches: Int { endings.values.reduce(0, +) }

    func checked(for duration: Duration) {
        checks += 1
        checking += max(.zero, duration)
    }

    func ended(_ ending: Ending, after duration: Duration) {
        endings[ending, default: 0] += 1
        watched += max(.zero, duration)
    }

    private func clear() {
        endings = [:]
        checks = 0
        checking = .zero
        watched = .zero
    }

    /// Plain lines for the activity page. Empty until a watch has ended.
    var lines: [String] {
        guard watches > 0 else { return [] }
        let names: [(Ending, String)] = [(.alerted, "told you the result"), (.quiet, "ended quietly as asked"),
                                         (.lost, "lost track and said so"), (.timedOut, "ran out of time"),
                                         (.nothingRunning, "found nothing running"), (.stopped, "stopped by you or a task")]
        let ended = names.compactMap { ending, name in endings[ending].map { "\($0) \(name)" } }.joined(separator: ", ")
        let seconds = watched / .seconds(1)
        let share = seconds > 0 ? String(format: ", %.1f%% of the time watched", checking / .seconds(1) / seconds * 100) : ""
        return ["\(watches) ended: " + ended,
                "\(checks) \(checks == 1 ? "check" : "checks")" + String(format: " took %.1f s", checking / .seconds(1)) + share]
    }
}
