import CoreGraphics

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
