import CoreGraphics

package enum ConversationBubbleTargetSource: Equatable {
    case overlay(CGRect)
    case passive
    case none

    package init(overlayFrame: CGRect?, hasBoundTarget: Bool) {
        if let overlayFrame {
            self = .overlay(overlayFrame)
        } else {
            self = hasBoundTarget ? .passive : .none
        }
    }

    package var tracksPassively: Bool { self == .passive }

    package func frame(primaryTop: CGFloat?, readAXFrame: () -> CGRect?) -> CGRect? {
        switch self {
        case .overlay(let frame): frame
        case .passive: ConversationBubblePlacement.appKitTargetFrame(readAXFrame(), primaryTop: primaryTop)
        case .none: nil
        }
    }
}

@MainActor
package enum ConversationBubbleTargetTracking {
    /// The compact HUD owns this task, so hiding, expanding or dismissing it
    /// cancels the passive check. Even nil is meaningful when a target leaves.
    package static func watch(
        read: () -> CGRect?,
        changed: () -> Void,
        wait: @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(400)) }
    ) async {
        guard !Task.isCancelled else { return }
        var previous = read()
        changed()
        while !Task.isCancelled {
            do { try await wait() } catch { return }
            guard !Task.isCancelled else { return }
            let next = read()
            if next != previous {
                previous = next
                changed()
            }
        }
    }
}
