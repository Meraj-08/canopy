import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Native blank document evidence")
struct DocumentBlanknessTests {
    private let task = UUID()
    private let scope = UUID()
    private var deadline: ContinuousClock.Instant { .now + .seconds(30) }

    private func scan(session: String = "session", taskID: UUID? = nil, revision: UInt64 = 3,
                      creation: String = "create", scopeID: UUID? = nil, window: UInt32 = 72,
                      binding: UUID = UUID(), generation: UInt64 = 5, ref: Int = 7) -> DocumentBlankness.Scan {
        .init(origin: .init(sessionID: session, localTaskID: taskID ?? task, revision: revision,
                            creationID: creation, scopeID: scopeID ?? scope, windowID: window),
              binding: binding, generation: generation, fieldRef: ref)
    }

    @Test func approvalRequiresTheSameFreshlyResolvedWindow() {
        let origin = scan().origin
        func window(_ id: UInt32 = 72, pid: pid_t = 12, x: CGFloat = 0) -> WindowCaptureScope {
            .init(pid: pid, bundle: "com.apple.TextEdit", windowID: id,
                  bounds: CGRect(x: x, y: 0, width: 500, height: 400))
        }
        func matches(_ resolved: WindowCaptureScope, scopeID: UUID? = nil,
                     taskID: UUID? = nil, revision: UInt64? = 3) -> Bool {
            origin.matchesReview(prior: window(), resolved: resolved, scope: scopeID ?? scope,
                                 task: taskID ?? task, revision: revision)
        }
        // CG identity may first become available after creation.
        #expect(DocumentBlankness.restoredScope(prior: window(), resolved: window()) == window())
        #expect(DocumentBlankness.restoredScope(prior: window(), resolved: nil) == nil)
        #expect(DocumentBlankness.restoredScope(prior: window(), resolved: window(73)) == nil)
        #expect(DocumentBlankness.restoredScope(prior: window(), resolved: window(x: 1)) == nil)
        #expect(matches(window()))
        #expect(!matches(window(0)))
        #expect(!matches(window(73)))
        #expect(!matches(window(pid: 13)))
        #expect(!matches(window(x: 1)))
        #expect(!matches(window(), scopeID: UUID()))
        #expect(!matches(window(), taskID: UUID()))
        #expect(!matches(window(), revision: nil))
    }

    @Test func cleanRefusalRetainsOnlyThePreDispatchEditor() throws {
        var edit: (window: Int, field: Int)? = (11, 22)
        let original = try #require(edit)
        let before = scan(generation: 4)
        edit = nil // .text retires the edit binding before settlement
        var slot = DocumentBlankness.Pending(editor: original, before: before,
            taskID: "task", commandID: "edit", expires: deadline,
            result: .refused("A readable, ordinary text field is required", refresh: true))
        let pending = try #require(DocumentBlankness.Pending.take(&slot))
        #expect(DocumentBlankness.Pending.take(&slot) == nil)
        #expect(edit == nil)
        let evidence = pending.refusal.checked(in: scan()) {
            pending.editor.window == 11 && pending.editor.field == 22
        }
        #expect(evidence?.refusal.before == before)
        #expect(pending.refusal.checked(in: scan()) { pending.editor.field == 23 } == nil)
    }

    @Test func refusalStopsMatchingAtExactExpiry() throws {
        let end = deadline
        let refusal = try #require(DocumentBlankness.Refusal(before: scan(), taskID: "task", commandID: "edit",
                                                            expires: end, result: .pictureChanged))
        #expect(refusal.matches(sessionID: "session", commandID: "edit", now: end - .nanoseconds(1)))
        #expect(!refusal.matches(sessionID: "session", commandID: "edit", now: end))
        #expect(!refusal.matches(sessionID: "session", commandID: "edit", now: end + .nanoseconds(1)))
    }

    @Test func freshRefIsBoundToTheNativeEditor() throws {
        let before = scan(generation: 4, ref: 2)
        let refusal = try #require(DocumentBlankness.Refusal(before: before, taskID: "task", commandID: "edit",
                                                            expires: deadline, result: .pictureChanged))
        #expect(refusal.matches(sessionID: "session", commandID: "edit"))
        #expect(!refusal.matches(sessionID: "other", commandID: "edit"))
        #expect(!refusal.matches(sessionID: "session", commandID: "other"))
        #expect(!refusal.matches(sessionID: nil, commandID: nil))
        let after = scan()
        let evidence = try #require(refusal.checked(in: after, sameEditorIsBlank: { true }))
        #expect(evidence.refusal.commandID == "edit")
        #expect(evidence.fresh == after)
        #expect(refusal.checked(in: scan(ref: 2), sameEditorIsBlank: { false }) == nil)
    }

    @Test func rejectStaleOrDifferentTargetsBeforeReadingEditor() throws {
        let before = scan(generation: 4)
        let refusal = try #require(DocumentBlankness.Refusal(before: before, taskID: "task", commandID: "edit",
                                                            expires: deadline, result: .pictureChanged))
        var reads = 0
        for other in [scan(session: "other"), scan(taskID: UUID()), scan(revision: 4),
                      scan(creation: "second"), scan(scopeID: UUID()), scan(window: 73),
                      scan(binding: before.binding), scan(generation: 4), scan(generation: 3)] {
            let result = refusal.checked(in: other) {
                reads += 1
                return true
            }
            #expect(result == nil)
        }
        #expect(reads == 0)
    }

    @Test func wireRequiresExactCurrentCommandAndObservation() throws {
        let refusal = try #require(DocumentBlankness.Refusal(before: scan(generation: 4), taskID: "task",
                                                            commandID: "edit", expires: deadline, result: .pictureChanged))
        let proof = try #require(refusal.checked(in: scan(), sameEditorIsBlank: { true }))
        func wire(session: String? = "session", command: String? = "edit", revision: UInt64 = 3,
                  window: UInt32? = 72, generation: UInt64 = 5, held: Bool = false,
                  status: String = "complete", ref: Int = 7, duplicate: Bool = false,
                  scopeID: UUID? = nil, layer: String? = nil) -> [String: Any]? {
            let editor = AXElementSnapshot(ref: ref, role: "AXTextArea", label: "private",
                                           frame: [0, 0, 80, 80], focused: true)
            let observation = DesktopObservation(bundleID: "com.apple.TextEdit",
                                                 elements: duplicate ? [editor, editor] : [editor],
                                                 scopeID: scopeID ?? scope, scanStatus: status, layer: layer)
            return proof.wire(sessionID: session, after: command, revision: revision, observation: observation,
                              binding: .init(captureGeneration: generation, windowID: window, isHeld: held))
        }
        let payload = try #require(wire())
        #expect(Set(payload.keys) == ["task_id", "creation_cmd_id", "rejected_cmd_id", "scope_id",
                                      "window_id", "capture_generation", "field_ref", "observation_binding"])
        #expect(payload["task_id"] as? String == "task")
        #expect(payload["observation_binding"] as? String == proof.fresh.binding.uuidString)
        #expect(JSONSerialization.isValidJSONObject(payload))
        for mismatch in [wire(session: nil), wire(command: nil), wire(command: "another"),
                         wire(revision: 4), wire(window: nil), wire(window: 73), wire(generation: 6),
                         wire(held: true), wire(status: "truncated"), wire(ref: 8), wire(duplicate: true),
                         wire(scopeID: UUID()), wire(layer: "sheet")] {
            #expect(mismatch == nil)
        }
    }

    @Test func cleanRefusalWireOmitsApprovalAndIncludesPartialChange() {
        let data = DesktopResult.pictureChanged.wire(id: "review-example")
        #expect(data["cmd_id"] as? String == "review-example")
        #expect(data["dispatch_certainty"] as? String == "not_sent")
        #expect(data["retryable"] as? Bool == true)
        #expect(data["ok"] as? Bool == false)
        #expect(data["verified"] as? Bool == false)
        #expect(data["partial_change"] as? Bool == false)
        #expect(data["evidence"] as? String == "")
        #expect(data["approved"] == nil)
        #expect(data["change_observed"] == nil)
    }

    @Test func onlyCleanRefreshRefusalCanRequestEvidence() {
        #expect(DocumentBlankness.Refusal(before: scan(), taskID: "", commandID: "edit", expires: deadline, result: .pictureChanged) == nil)
        #expect(DocumentBlankness.Refusal(before: scan(), taskID: "task", commandID: "edit",
                                          expires: .now, result: .pictureChanged) == nil)
        var approved = DesktopResult.pictureChanged
        approved.approved = true
        let invalid: [DesktopResult] = [
            approved,
            .refused("cancelled"), .failure("unknown", retryable: true), .dispatched("sent", changed: false),
            .success("done"), .inspection("verified"),
            .init(ok: false, verified: true, message: "", evidence: "", retryable: true, dispatchCertainty: .notSent),
            .init(ok: false, verified: false, message: "", evidence: "changed", retryable: true, dispatchCertainty: .notSent),
            .init(ok: false, verified: false, message: "", evidence: "", retryable: true,
                  partialChange: true, dispatchCertainty: .notSent),
            .init(ok: false, verified: false, message: "", evidence: "", retryable: true,
                  dispatchCertainty: .notSent, changeObserved: true)
        ]
        for result in invalid {
            #expect(DocumentBlankness.Refusal(before: scan(), taskID: "task", commandID: "edit", expires: deadline, result: result) == nil)
        }
        for before in [scan(window: 0), scan(creation: ""), scan(session: ""), scan(creation: "edit")] {
            #expect(DocumentBlankness.Refusal(before: before, taskID: "task", commandID: "edit", expires: deadline, result: .pictureChanged) == nil)
        }
    }
}
