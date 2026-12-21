import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct AXDesktopEffectTests {
    private let zero = NSRange(location: 0, length: 0)
    private let app = "com.apple.TextEdit"

    @Test func blankDraftRequiresReadableValueOrExplicitZeroEvidence() {
        // A String-only cast misses both an attributed empty value and AXNoValue.
        let attributed = NSAttributedString(string: "")
        #expect(AXEditorEvidence.text(status: .success, value: attributed, characterCount: nil, selection: zero) == "")
        #expect(AXEditorEvidence.text(status: .noValue, value: nil, characterCount: 0, selection: zero) == "")
        #expect(AXEditorEvidence.text(status: .success, value: " ", characterCount: 0, selection: zero) == " ")
        for status in [AXError.cannotComplete, .invalidUIElement, .attributeUnsupported, .success] {
            #expect(AXEditorEvidence.text(status: status, value: nil, characterCount: 0, selection: zero) == nil)
        }
        for count: NSNumber? in [nil, 1, -1, NSNumber(value: false)] {
            #expect(AXEditorEvidence.text(status: .noValue, value: nil, characterCount: count, selection: zero) == nil)
        }
        for selection: NSRange? in [nil, .init(location: 1, length: 0), .init(location: 0, length: 1)] {
            #expect(AXEditorEvidence.text(status: .noValue, value: nil, characterCount: 0, selection: selection) == nil)
        }
    }

    @Test func textEditCanInsertIntoAnEmptyValueWhenSelectedTextIsReadOnly() {
        func attribute(bundle: String = "com.apple.TextEdit", role: String = kAXTextAreaRole,
                       value: String? = "", selection: NSRange? = .init(location: 0, length: 0),
                       selectedText: Bool = false, writableValue: Bool = true, authorized: Bool = true) -> String? {
            AXEditorEvidence.insertionAttribute(bundle: bundle, role: role, text: value, selection: selection,
                selectedTextWritable: selectedText, valueWritable: writableValue, allowBlankValue: authorized)
        }
        #expect(attribute() == kAXValueAttribute)
        #expect(attribute(selectedText: true) == kAXSelectedTextAttribute)
        #expect(attribute(value: "existing") == nil)
        #expect(attribute(value: nil) == nil)
        #expect(attribute(selection: nil) == nil)
        #expect(attribute(selection: .init(location: 1, length: 0)) == nil)
        #expect(attribute(role: kAXTextFieldRole) == nil)
        #expect(attribute(bundle: "com.apple.Notes") == nil)
        #expect(attribute(writableValue: false) == nil)
        #expect(attribute(authorized: false) == nil)
    }

    @Test func acceptsOnlyTheIntendedLocalDraftRegardlessOfAXRepresentation() {
        let url = URL(fileURLWithPath: "/private/tmp/one/Untitled 1.txt")
        for raw: Any in [url, url.path, url.absoluteString] {
            #expect(AXEditorEvidence.matchesDocument(raw, required: url))
        }
        for raw: Any? in [nil, "", "Untitled 1.txt", "/private/tmp/two/Untitled 1.txt",
                          "file://remote/private/tmp/one/Untitled%201.txt",
                          "https://example.invalid/private/tmp/one/Untitled%201.txt", url.absoluteString + "#other"] {
            #expect(!AXEditorEvidence.matchesDocument(raw, required: url))
        }
    }

    @Test func blankDraftSettlesOnlyOnConsecutiveSamplesOfTheSameEditor() {
        var probe = AXBlankDraftProbe<Int>()
        let scope = UUID()
        func sample(window: Int = 7, field: Int = 8, ref: Int = 1, focused: Bool = true,
                    writable: Bool = true, selection: NSRange? = .init(location: 0, length: 0),
                    text: String? = "", document: UUID? = nil, owned: Bool = true) -> Bool {
            let editor = AXElementSnapshot(ref: ref, role: "AXTextArea", label: "",
                                           frame: [0, 0, 300, 500], focused: focused)
            let snapshot = DesktopObservation(bundleID: app, elements: [editor], scopeID: document ?? scope)
            return probe.observe(snapshot, window: window, field: field, text: text, selection: selection,
                                 writable: writable, owns: { _, _, _ in owned })
        }
        #expect(!sample(selection: nil))
        #expect(!sample())
        #expect(!sample(field: 9))
        #expect(!sample(window: 6))
        #expect(!sample(document: UUID()))
        #expect(!sample(ref: 2))
        #expect(!sample())
        #expect(sample())
        #expect(!sample(owned: false))
        #expect(!sample())
        #expect(!sample(writable: false))
        #expect(!sample(focused: false))
        #expect(!sample(text: nil))
        #expect(!sample(text: " "))
        #expect(!sample())
        #expect(sample())
    }

    private func review() throws -> EditReview {
        let json = #"""
        {"review_id":"0123456789abcdef0123456789abcdef","task_id":"task-1",
         "mode":"background","target_app":"com.apple.TextEdit","editor_ref":1,
         "editor_label":"","editor_role":"AXTextArea",
         "command":{"cmd_id":"review-0123456789abcdef0123456789abcdef",
                    "kind":"type","args":{"text":"Example"}}}
        """#
        return try JSONDecoder().decode(EditReview.self, from: Data(json.utf8))
    }

    @Test func expiryAndTargetChangesInvalidateTheExactApprovedAction() throws {
        let request = try review()
        let scope = UUID()
        func sample(_ pid: pid_t = 101, window: Int = 1, editor: Int = 2, focus: Int? = 2,
                    text: String = "", offset: Int = 0, document: UUID? = nil,
                    attribute: String = kAXValueAttribute) -> AXEditorIdentity<Int> {
            .init(pid: pid, scope: document ?? scope, window: window, field: editor,
                  focus: focus, selection: NSRange(location: offset, length: 0), text: text, writeAttribute: attribute)
        }
        let start = ContinuousClock.now
        let expiry = start + .seconds(30)
        var lease = AXEditLease(review: request, identity: sample(), expires: expiry)
        let expired = lease.approve(request, current: sample(), now: expiry)
        #expect(!expired)
        let accepted = lease.approve(request, current: sample(), now: start)
        #expect(accepted)
        let duplicate = lease.approve(request, current: sample(), now: start)
        #expect(!duplicate)
        func permits(_ identity: AXEditorIdentity<Int>?, at time: ContinuousClock.Instant) -> Bool {
            lease.permits(request.command, mode: .background, bundle: app, current: identity, now: time)
        }
        #expect(permits(sample(), at: start))
        #expect(!permits(sample(), at: expiry))
        for changed in [nil, sample(102), sample(window: 3), sample(editor: 3), sample(focus: nil),
                        sample(focus: 3), sample(text: "user input"), sample(offset: 1), sample(document: UUID()),
                        sample(attribute: kAXSelectedTextAttribute)] {
            #expect(!permits(changed, at: start))
        }
    }

    // Synthetic decoded action for the post-authorization write boundary only.
    // AssistantDispatchTests covers genuine session proof and signed permits.
    private func scroll(expiry: Double = 4_000_000_000) throws -> DesktopAction {
        let wire = #"""
        {"cmd_id":"scroll-1","kind":"scroll","args":{"dx":0,"dy":-400},
         "permit":{"cmd_id":"scroll-1","permit_id":"fixture","session_id":"test","frame_seq":0,
                   "issued_at":100,"expires_at":\#(expiry),"signature":"fixture","target_app":"fixture"}}
        """#
        return try JSONDecoder().decode(DesktopAction.self, from: Data(wire.utf8))
    }

    enum Refusal: CaseIterable { case preview, guide, stopped, expired, lostTarget, moved, boundary, invalid }

    @Test(arguments: Refusal.allCases)
    func refusedBeforeDispatchHasNoEffect(_ reason: Refusal) async throws {
        let mode: BrainExecutionMode = reason == .preview ? .dryRun : (reason == .guide ? .guide : .background)
        let gate = LiveExecutionAuthority(mode: mode)
        try #require(gate.admit(detector: nil))
        var reads = 0, writes = 0
        let action = try scroll(expiry: reason == .expired ? 200 : 4_000_000_000)
        let result = await AXDesktopEffect.scroll(action, authority: gate, current: {
            reason != .lostTarget || reads == 0
        }, read: {
            reads += 1
            if reason == .stopped && reads == 2 { gate.revoke() }
            if reason == .boundary { return 1 }
            if reason == .invalid { return .nan }
            return reason == .moved && reads == 2 ? 0.6 : 0.5
        }, write: { _ in writes += 1; return true })
        #expect(!result.ok && result.dispatchCertainty == .notSent)
        #expect(writes == 0 && !gate.hasUnresolvedWrite)
        #expect(result.wire(id: action.id)["cmd_id"] as? String == "scroll-1")
    }

    @Test func reviewExpiryAtTheCommitBoundarySendsNoInput() async throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let action = try scroll()
        var writes = 0
        let result = await AXDesktopEffect.apply(action, authority: gate, evidence: "Fixture",
            reviewDeadline: .now, current: { true }, ready: { true }, write: {
                writes += 1
                return true
            }, readback: { true })
        #expect(result.dispatchCertainty == .notSent)
        #expect(writes == 0)
    }

    enum Uncertain: CaseIterable { case lostTarget, stop, rejected, wrongDirection }

    @Test func blankInsertWritesOnceAndRequiresReadbackFromTheSameTarget() async throws {
        let wire = #"""
        {"cmd_id":"insert-1","kind":"type","args":{"text":"Canopy\nनमस्ते"},
         "permit":{"cmd_id":"insert-1","permit_id":"fixture","session_id":"test","frame_seq":0,
                   "issued_at":100,"expires_at":4000000000,"signature":"fixture","target_app":"com.apple.TextEdit"}}
        """#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(wire.utf8))
        let text = try #require(action.args.text)
        let zero = NSRange(location: 0, length: 0)
        let noOverwrite = LiveExecutionAuthority(mode: .background)
        try #require(noOverwrite.admit(detector: nil))
        var draft = ""
        var writesAfterUserTyping = 0
        let blocked = await AXDesktopEffect.apply(action, authority: noOverwrite, evidence: "Exact text matched",
            current: {
                draft = "User typed during the target check"
                return true
            }, ready: { AXEditorEvidence.isEmptyInsertion(selection: zero, text: draft) }, write: {
                writesAfterUserTyping += 1
                return true
            }, readback: { false })
        #expect(blocked.dispatchCertainty == .notSent)
        #expect(writesAfterUserTyping == 0)

        for changesTarget in [false, true] {
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            var writes = 0
            var sameTarget = true
            var value = ""
            func attempt() async -> DesktopResult {
                await AXDesktopEffect.apply(action, authority: gate, evidence: "Exact text matched",
                    current: { sameTarget }, ready: { value.isEmpty }, write: {
                        writes += 1
                        value += text
                        sameTarget = !changesTarget
                        return true
                    }, readback: { value.utf8.elementsEqual(text.utf8) })
            }
            let observed = await attempt()
            #expect(observed.verified == !changesTarget)
            if changesTarget { #expect(observed.dispatchCertainty == .possiblySent) }
            let replay = await attempt()
            #expect(replay.dispatchCertainty == .notSent)
            #expect(writes == 1 && value == text)
        }
    }

    @Test(arguments: Uncertain.allCases)
    func ambiguousWriteCannotBeRetried(_ reason: Uncertain) async throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let action = try scroll()
        var writes = 0, position = 0.5
        func attempt() async -> DesktopResult {
            await AXDesktopEffect.scroll(action, authority: gate,
                current: { writes == 0 || reason != .lostTarget }, read: { position }, write: { value in
                    writes += 1
                    if reason == .stop { gate.revoke() }
                    position = reason == .wrongDirection ? 0.25 : value
                    return reason != .rejected
                })
        }
        let result = await attempt()
        #expect(result.dispatchCertainty == .possiblySent && !result.retryable && !result.verified)
        #expect(gate.hasUnresolvedWrite)
        let retry = await attempt()
        #expect(retry.dispatchCertainty == .notSent && writes == 1)
    }
}
