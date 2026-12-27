import CanopyBrainClient
import Foundation

extension LiveSessionController {
    /// A new request drops the paused task and starts with an open read gate
    /// unless the request already captured content, such as a selected paragraph.
    /// Resume, with or without a correction, and a lesson handed over to Drive
    /// are still the same task. A blocked request never gets here, so it cannot
    /// clear the gate of a task that is still paused.
    func enterTask(resuming: Bool, lessonHandoff: Bool = false, alreadyRead: Bool = false) {
        pendingSpokenPoints = nil
        draft.voiceHints.stage(nil, pendingReview: false)
        executor?.resetSpokenTurn()
        if resuming {
            drivePause.beginResume()
            return
        }
        drivePause.stop()
        if !lessonHandoff { readGate.beginTask(alreadyRead: alreadyRead) }
    }
}
