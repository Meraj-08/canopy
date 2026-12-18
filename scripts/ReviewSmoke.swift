import AppKit
import ApplicationServices

/// Interactive test. The only allowed mutation is literal text in a new, empty local draft.
@MainActor
enum ReviewSmoke {
    private enum Failure: Error {
        case wrongTarget, unexpectedCommand, noApproval, unverified, disconnected
    }

    /// Standalone lifecycle check. This cannot approve or execute any desktop action.
    static func checkPanel() async {
        let message = #"""
        {"type":"confirm.request","session":"test","data":{
          "review_id":"0123456789abcdef0123456789abcdef","task_id":"test",
          "mode":"background","target_app":"Test only","editor_ref":1,
          "editor_role":"AXTextArea","editor_label":"Panel lifecycle test",
          "command":{"cmd_id":"review-0123456789abcdef0123456789abcdef",
                     "kind":"type","args":{"text":"Display check only. No input needed."}}
        }}
        """#
        guard case .review(let review) = BrainServerEvent.parse(jsonString: message) else { exit(1) }
        let panel = EditReviewPanel()
        panel.present(review) { _ in }
        try? await Task.sleep(for: .seconds(2))
        guard NSApp.windows.contains(where: { $0 is NSPanel && $0.isVisible }) else { exit(1) }
        panel.dismiss()
        print("PASS: review panel stayed open and was dismissed without dispatch")
    }

    static func run(client: BrainConnection, token: String, draft: Draft) async throws {
        let bundle = "com.apple.TextEdit"
        let expected = "send email"
        let executor = DesktopActionExecutor(ownerToken: token, requiredPID: draft.editor.processIdentifier,
                                             requiredDocument: draft.file)
        // TextEdit can expose the blank value before focus, selection and layout settle.
        // Retry only observation, never the request or mutation.
        func readyDraft() async throws -> DesktopObservation {
            var previous: AXElementSnapshot?
            for _ in 0..<30 {
                try Task.checkCancellation()
                if let text = draft.text, !text.isEmpty { throw Failure.wrongTarget }
                if let observation = executor.observe(bundleID: bundle),
                   let field = observation.focusedEditor, field.role == kAXTextAreaRole,
                   draft.text == "", draft.selection == NSRange(location: 0, length: 0) {
                    if previous == field { return observation }
                    previous = field
                } else {
                    previous = nil
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.wrongTarget
        }

        let panel = EditReviewPanel()
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sessionID) = await events.next() else { throw Failure.disconnected }
        let observed = try await readyDraft()
        try await client.sendAXElements(observed.elements, activeApp: bundle)
        try await client.sendTextRequest("type " + expected)
        guard case .taskStarted(.background, let target, let turn?) = await events.next(), target == bundle,
              case .review(let request) = await events.next(),
              request.editorRef == observed.focusedEditor?.ref,
              request.command.kind == "type", request.text == expected,
              request.mode == .background, request.targetApp == bundle,
              draft.text == "", executor.beginReview(request, mode: .background)
        else { throw Failure.unexpectedCommand }

        defer { panel.dismiss() }
        let decision = await withCheckedContinuation { continuation in
            panel.present(request) { continuation.resume(returning: $0) }
        }
        let approval = decision == true && draft.text == "" ? executor.approveReview(request, mode: .background) : nil
        try await client.replyToReview(request, approval: approval)
        guard approval != nil else { throw Failure.noApproval }
        guard case .execute(let action) = await events.next(),
              request.matches(action, mode: .background, bundle: bundle),
              action.permit?.targetApp == bundle, draft.text == "" else { throw Failure.unexpectedCommand }
        let result = await executor.execute(action, sessionID: sessionID, mode: .background)
        guard result.verified, result.ok, draft.text == expected, let after = executor.observe(bundleID: bundle)
        else { throw Failure.unverified }
        try await client.sendAXElements(after.elements, activeApp: bundle, after: action.id)
        try await client.sendActionResult(id: action.id, result: result)
        guard case .taskUpdated("completed", _, turn) = await events.next(),
              case .budgetUpdate = await events.next(),
              case .taskSettled(turn) = await events.next(),
              case .taskReady(turn) = await events.next(), draft.text == expected
        else { throw Failure.unverified }
        print("PASS: TextEdit approved edit")
    }
}
