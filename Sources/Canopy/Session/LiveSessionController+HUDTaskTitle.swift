extension LiveSessionController {
    var hudTaskTitle: HUDTaskTitle? {
        // Use only the admitted turn in the current conversation. There's no title to retain
        // when the turn disappears, and in Private mode we don't classify the goal at all.
        guard !conversations.isPrivate, let currentTurn, currentTurn.entryID == activeEntryID,
              let activeRequest else { return nil }
        switch taskState {
        case .looking, .working, .asking: return HUDTaskTitle.classify(activeRequest)
        case .idle, .ended: return nil
        }
    }
}
