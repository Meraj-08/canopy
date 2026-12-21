import Foundation

/// Created only after the native setter succeeds. There is deliberately no
/// setter, replacement text or permission to execute in the receipt.
@MainActor
package final class InterruptedEdit {
    package struct Receipt: Sendable {
        package let command: String
        package let observation: DesktopObservation
        package let binding: CaptureGrantBinding
        let editorRef: Int
        var wire: [String: Any] {
            var data: [String: Any] = ["cmd_id": command, "editor_ref": editorRef,
                                       "target_app": observation.bundleID, "scope_id": observation.scopeID.uuidString,
                                       "verified": true]
            if let window = binding.windowID { data["window_id"] = window }
            return data
        }
    }

    private let command: String
    private let session: String
    private let revision: UInt64
    private let app: String
    private let scope: UUID
    private let window: UInt32?
    private let editor: AXElementSnapshot
    private let read: () -> (DesktopObservation, CaptureGrantBinding)?
    private var sealedWriter: LiveExecutionAuthority?
    private let expires = ContinuousClock.now + .seconds(3)

    init?(action: DesktopAction, revision: UInt64, scope: UUID, editor: AXElementSnapshot,
          read: @escaping () -> (DesktopObservation, CaptureGrantBinding)?) {
        guard let permit = action.permit, permit.cmdID == action.id,
              !editor.secure, editor.enabled, editor.ambiguous != true, editor.value == nil else { return nil }
        guard (action.kind == "type" && editor.focused) ||
              (action.kind == "ax_set" && action.element == editor.ref) else { return nil }
        self.command = action.id
        self.session = permit.sessionID
        self.app = permit.targetApp
        self.window = permit.windowID
        self.scope = scope
        self.editor = editor
        self.revision = revision
        self.read = read
    }

    private func proof() -> Receipt? {
        guard !Task.isCancelled, .now < expires, let (snapshot, binding) = read(),
              snapshot.bundleID == app, snapshot.scopeID == scope, snapshot.layer == nil,
              snapshot.scanStatus == "complete", snapshot.elements == [editor],
              binding.isActionable, binding.windowID == window, .now < expires else { return nil }
        // No frames, editor values, sibling controls or action arguments.
        let identity = CaptureGrantBinding(captureGeneration: binding.captureGeneration, windowID: window)
        return Receipt(command: command, observation: snapshot, binding: identity, editorRef: editor.ref)
    }

    package func receipt(command: String, session: String, authority: LiveExecutionAuthority) -> Receipt? {
        guard sealedWriter == nil, command == self.command, session == self.session,
              authority.sealInterruptedEdit(revision: revision) else { return nil }
        guard let receipt = proof() else { return nil }
        sealedWriter = authority
        return receipt
    }

    /// A receipt verifies one edit only. It cannot resume the task or its writer.
    package func confirm(_ echo: Data, session: String) -> String? {
        guard let writer = sealedWriter else { return nil }
        sealedWriter = nil
        guard self.session == session, let fresh = proof(),
              let expected = try? JSONSerialization.data(withJSONObject: fresh.wire, options: .sortedKeys),
              echo == expected, writer.confirmInterruptedEdit(revision: revision) else { return nil }
        return command
    }
}
