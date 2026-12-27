import Testing
@testable import Canopy

@MainActor struct OpenDraftTests {
    @Test func aliasRequiresSeparateSubmission() async {
        let draft = GoalDraft()
        draft.text = "open Aperçu"
        let ready = draft.readyToSubmit(isPrivate: false) { name in
            name == "Aperçu" ? "open preview" : nil
        }
        #expect(!ready)
        await draft.openLookup?.value
        #expect(draft.text == "open preview")
        #expect(draft.notice.contains("Review"))
        #expect(draft.readyToSubmit(isPrivate: false))
    }

    @Test func smartMailboxSkipsAppLookupOnlyForSafePublicDrafts() {
        let draft = GoalDraft()
        for request in ["Open the Builds Smart Mailbox.", "Open Builds Smart Mailbox",
                        #"Open the "CI Builds" Smart Mailbox"#, #"Open "CI Builds" Smart Mailbox in Mail"#] {
            draft.text = request
            #expect(draft.readyToSubmit(isPrivate: false) { _ in nil })
            #expect(draft.text == request && draft.openLookup == nil)
            #expect(!draft.readyToSubmit(isPrivate: true) { _ in nil })
            #expect(draft.openLookup == nil)
        }
        for text in ["Open the https://example.com Smart Mailbox", "Open the mailto:a@example.com Smart Mailbox",
                     #"Open the "https://example.com" Smart Mailbox"#, #"Open "mailto:a@example.com" Smart Mailbox"#,
                     #"Open the "CI Builds" Smart Mailbox then open Notes"#] {
            draft.text = text
            #expect(!draft.readyToSubmit(isPrivate: false) { _ in nil })
            #expect(draft.openLookup == nil)
        }
    }

    @Test func staleLookupCannotReplaceEditedText() async {
        let draft = GoalDraft()
        draft.text = "open Aperçu"
        let ready = draft.readyToSubmit(isPrivate: false) { _ in "open preview" }
        #expect(!ready)
        let lookup = draft.openLookup
        draft.text = "inspect Notes"
        await lookup?.value
        #expect(draft.text == "inspect Notes")
        #expect(draft.notice.isEmpty)
    }

    @Test func refusalKeepsOriginalDraftAndNoExternalLookup() {
        let draft = GoalDraft()
        for text in ["open example.com", "open mailto:test@example.com"] {
            draft.text = text
            #expect(!draft.readyToSubmit(isPrivate: false))
            #expect(draft.openLookup == nil)
            #expect(draft.text == text && draft.notice.contains("Nothing was sent"))
        }
    }
}
