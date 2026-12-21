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
        panel.present(review, deadline: .now + .seconds(30)) { _ in }
        try? await Task.sleep(for: .seconds(2))
        guard NSApp.windows.contains(where: { $0 is NSPanel && $0.isVisible }) else { exit(1) }
        panel.dismiss()
        print("PASS: review panel stayed open and was dismissed without dispatch")
    }

    static func run(client: BrainConnection, token: String, draft: Draft) async throws {
        let bundle = "com.apple.TextEdit"
        let expected = "send email"
        let executor = DesktopActionExecutor(ownerToken: token, requiredPID: draft.editor.processIdentifier,
                                             requiredDocument: draft.file, authority: client.authority)
        // TextEdit can expose the blank value before focus, selection and layout settle.
        // Retry only observation, never the request or mutation.
        func readyDraft() async throws -> (DesktopObservation, Draft.Sample) {
            var probe = AXBlankDraftProbe<AXUIElement>()
            for _ in 0..<30 {
                try Task.checkCancellation()
                let observation = executor.observe(bundleID: bundle)
                let sample = draft.sample
                if let sample, !sample.text.isEmpty { throw Failure.wrongTarget }
                if probe.observe(observation, window: sample?.window, field: sample?.field,
                                 text: sample?.text, selection: sample?.selection,
                                 writable: sample.flatMap {
                                     $0.field.insertionAttribute(bundle: bundle, text: $0.text,
                                         selection: $0.selection, allowBlankValue: true)
                                 } != nil,
                                 owns: executor.ownsFocusedEditor),
                   let observation, let sample { return (observation, sample) }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.wrongTarget
        }

        let panel = EditReviewPanel()
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sessionID) = await events.next() else { throw Failure.disconnected }
        let (observed, original) = try await readyDraft()
        func matches(_ text: String) -> Bool {
            guard let sample = draft.sample, sample.field == original.field,
                  sample.window == original.window, sample.text.utf8.elementsEqual(text.utf8) else { return false }
            return !text.isEmpty || sample.selection == original.selection
        }
        let goal = "type " + expected
        let grant = try ExecutionBroker.local(goal)
        var completed = false
        defer { ExecutionBroker.shared?.finish(grant, stopped: !completed) }
        try await client.sendAXElements(observed.elements, activeApp: bundle,
                                        binding: executor.currentCaptureBinding, observation: observed)
        try await client.sendTextRequest(goal)
        guard case .taskStarted(.background, let target) = await events.next(), target == bundle,
              case .review(let request) = await events.next(),
              request.editorRef == observed.focusedEditor?.ref,
              request.command.kind == "type", request.text == expected,
              request.mode == .background, request.targetApp == bundle,
              matches(""), let authority = client.authority, let revision = authority.activeRevision
        else { throw Failure.unexpectedCommand }
        let deadline = ContinuousClock.now + .seconds(30)
        guard executor.beginReview(request, mode: .background, deadline: deadline)
        else { throw Failure.unexpectedCommand }

        defer { panel.dismiss() }
        let decision = await withCheckedContinuation { continuation in
            panel.present(request, deadline: deadline) { continuation.resume(returning: $0) }
        }
        let approval = decision == true && matches("") ? executor.approveReview(request, mode: .background) : nil
        try await client.replyToReview(request, approval: approval,
                                       binding: approval == nil ? nil : executor.currentCaptureBinding,
                                       revision: revision, deadline: deadline)
        guard approval != nil else { throw Failure.noApproval }
        guard case .execute(let action) = await events.next(),
              request.matches(action, mode: .background, bundle: bundle),
              action.permit?.targetApp == bundle, matches("") else { throw Failure.unexpectedCommand }
        let result = await executor.execute(action, sessionID: sessionID, mode: .background, grant: grant)
        guard result.verified, result.ok, matches(expected), let after = executor.observe(bundleID: bundle),
              after.focusedEditor?.ref == request.editorRef,
              executor.ownsFocusedEditor(original.field, in: original.window, ref: request.editorRef)
        else { throw Failure.unverified }
        try await client.sendAXElements(after.elements, activeApp: bundle, after: action.id,
                                        binding: executor.currentCaptureBinding, observation: after)
        try await client.sendActionResult(id: action.id, result: result)
        guard case .taskUpdated("completed", _) = await events.next()?.lifecycleEvent, matches(expected)
        else { throw Failure.unverified }
        completed = true
        print("PASS: TextEdit approved edit")
    }
}
