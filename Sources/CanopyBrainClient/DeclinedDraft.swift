import Foundation

/// One general Drive card, scoped to executeServerAction. The card callback
/// records metadata only. No text, permit, edit lease or serializable handle.
@MainActor
package final class DeclinedDraft<Handle: Equatable> {
    private struct Review {
        let id, turn: UUID
        let command, proof: String
        let declinedHash: Int
        let scan: DocumentBlankness.Scan
        let expires: ContinuousClock.Instant
        let permitExpiry: Double?
        let display: UInt32?
    }
    private enum State {
        case waiting
        case declined(Review)
        case unsent(Review, Handle, Handle)
        case spent
    }
    private var state = State.waiting

    package init() {}

    package func invalidate() { state = .spent }

    func decline(review: UUID, turn: UUID, action: DesktopAction, displayed: String?,
                 scan: DocumentBlankness.Scan?, now: ContinuousClock.Instant = .now) {
        guard case .waiting = state, let scan, let displayed, !displayed.isEmpty,
              action.args.expect == "new_document", action.args.review == "required",
              let proof = action.actionProof, !proof.isEmpty, !action.args.hasRepeat,
              !action.id.isEmpty, action.id != scan.origin.creationID,
              !scan.origin.creationID.isEmpty, !scan.origin.sessionID.isEmpty,
              scan.origin.windowID > 0, scan.fieldRef > 0,
              (action.kind == "type" && action.element == nil && action.args.value == nil &&
               action.args.text?.utf8.elementsEqual(displayed.utf8) == true) ||
              (action.kind == "ax_set" && action.element == scan.fieldRef && action.args.text == nil &&
               action.args.value?.utf8.elementsEqual(displayed.utf8) == true)
        else { return invalidate() }
        if let task = scan.origin.draftTaskID {
            guard let permit = action.permit, permit.cmdID == action.id,
                  permit.sessionID == scan.origin.sessionID, permit.targetApp == "com.apple.TextEdit",
                  permit.windowID == scan.origin.windowID, permit.captureGeneration == scan.generation,
                  action.referenceOwner.map({ $0.task_id == task }) ?? true else { return invalidate() }
        }
        state = .declined(Review(id: review, turn: turn, command: action.id, proof: proof,
                                 declinedHash: displayed.hashValue, scan: scan,
                                 expires: now + .seconds(10), permitExpiry: action.permit?.expiresAt,
                                 display: action.permit?.displayID))
    }

    var reviewedOrigin: DocumentBlankness.Origin? {
        guard case .declined(let card) = state else { return nil }
        return card.scan.origin
    }

    func settle(review: UUID, turn: UUID, action: DesktopAction, result: DesktopResult,
                scan: DocumentBlankness.Scan?, window: Handle, field: Handle,
                now: ContinuousClock.Instant = .now) {
        guard case .declined(let card) = state, card.id == review, card.turn == turn,
              card.command == action.id, card.proof == action.actionProof, card.scan == scan, now < card.expires,
              result.isCleanUnsentResult else { return invalidate() }
        state = .unsent(card, window, field)
    }

    func compare(turn: UUID, session: String, command: String, window currentWindow: Handle?, field currentField: Handle?,
                 now: ContinuousClock.Instant = .now,
                 matched: (DraftReview) -> Void = { _ in },
                 read: (DocumentBlankness.Origin) -> DocumentBlankness.Scan?) -> Bool {
        guard case let .unsent(card, window, field) = state else {
            invalidate()
            return false
        }
        invalidate()
        let before = card.scan
        guard turn == card.turn, session == before.origin.sessionID, command == card.command,
              window == currentWindow, field == currentField, now < card.expires,
              let fresh = read(before.origin) else { return false }
        guard fresh.origin == before.origin, fresh.binding != before.binding,
              fresh.generation > before.generation, fresh.generation - before.generation == 1,
              fresh.fieldRef > 0, .now < card.expires else { return false }
        if let expiry = card.permitExpiry, let display = card.display, let task = before.origin.draftTaskID {
            matched(DraftReview(id: card.id, turn: turn, task: task, command: command,
                                declinedHash: card.declinedHash, fresh: fresh, display: display,
                                expires: card.expires, permitExpiry: expiry))
        }
        return true
    }
}
