import Foundation
import Testing
@testable import CanopyBrainClient

/// Section 5: new Mail draft made by this task, with readable empty recipients.
/// Reply, forward and existing drafts always ask.
@MainActor
struct QuietMailTests {
    private let emptyRecipients = QuietMail.Recipients(to: "", cc: "", bcc: "")
    private var subjectField: RiskControl {
        RiskControl(role: "AXTextField", label: "Subject", bundle: "com.apple.mail")
    }
    private var bodyField: RiskControl {
        RiskControl(role: "AXTextArea", label: "Message", bundle: "com.apple.mail")
    }

    @Test func newRecipientlessDraftRunsForSubjectBodyAndSave() {
        let quiet = QuietEdit(place: .newMailDraft(emptyRecipients), appleSigned: true, windowClear: true)
        #expect(GeneralAction.reviewedText("Picnic", into: subjectField, replaces: false, quiet: quiet) == .run)
        #expect(GeneralAction.reviewedText("Bring tea\nand cups", into: bodyField, replaces: false, quiet: quiet) == .run)

        var save = RiskControl(role: "AXMenuItem", label: "Save", bundle: "com.apple.mail", surface: .menu)
        save.menuBar = "File"
        #expect(QuietMail.allowsSave(save, madeByTask: true, appleSigned: true, windowClear: true, recipients: emptyRecipients))
    }

    @Test func aReplyWindowMistakenForANewMessageIsRejectedAndAsks() {
        // A reply window has a pre-filled recipient and/or "Re:" subject.
        let replyRecipients = QuietMail.Recipients(to: "boss@example.com", cc: "", bcc: "")
        #expect(QuietMail.captureNewWindow(before: [1], after: [1, 2], focused: 2,
                                           recipients: replyRecipients, initialSubject: "Re: Budget") == nil)
        // Even if To were somehow cleared, a pre-filled "Re:" subject proves it is not a blank new message.
        #expect(QuietMail.captureNewWindow(before: [1], after: [1, 2], focused: 2,
                                           recipients: emptyRecipients, initialSubject: "Re: Budget") == nil)
        // An existing draft window (already in `before`) is never captured.
        #expect(QuietMail.captureNewWindow(before: [1, 2], after: [1, 2], focused: 2,
                                           recipients: emptyRecipients, initialSubject: "") == nil)
        // A truly new blank window IS captured.
        #expect(QuietMail.captureNewWindow(before: [1], after: [1, 2], focused: 2,
                                           recipients: emptyRecipients, initialSubject: "") == 2)
        // Typing into a reply window (non-empty To) ALWAYS asks.
        let replyQuiet = QuietEdit(place: .newMailDraft(replyRecipients), appleSigned: true, windowClear: true)
        #expect(GeneralAction.reviewedText("Private note", into: bodyField, replaces: false, quiet: replyQuiet).asks)
    }

    @Test func hiddenOrUnreadableOrFilledRecipientsAlwaysAsk() {
        let cases: [QuietMail.Recipients] = [
            .init(to: nil, cc: "", bcc: ""),
            .init(to: "", cc: nil, bcc: ""),
            .init(to: "", cc: "", bcc: nil),
            .init(to: "a@b.test", cc: "", bcc: ""),
            .init(to: "", cc: "a@b.test", bcc: ""),
            .init(to: "", cc: "", bcc: "a@b.test")
        ]
        var save = RiskControl(role: "AXMenuItem", label: "Save", bundle: "com.apple.mail", surface: .menu)
        save.menuBar = "File"
        for recipients in cases {
            let quiet = QuietEdit(place: .newMailDraft(recipients), appleSigned: true, windowClear: true)
            #expect(GeneralAction.reviewedText("Picnic", into: subjectField, replaces: false, quiet: quiet).asks)
            #expect(GeneralAction.reviewedText("Bring tea", into: bodyField, replaces: false, quiet: quiet).asks)
            #expect(!QuietMail.allowsSave(save, madeByTask: true, appleSigned: true, windowClear: true, recipients: recipients))
        }
    }

    @Test func replacingAddressFieldsWebBodySecretsAndSendStillAsk() {
        let quiet = QuietEdit(place: .newMailDraft(emptyRecipients), appleSigned: true, windowClear: true)
        // Never replace (preserves signature).
        #expect(GeneralAction.reviewedText("Bring tea", into: bodyField, replaces: true, quiet: quiet).asks)
        #expect(GeneralAction.reviewedText("Picnic", into: subjectField, replaces: true, quiet: quiet).asks)
        // Adding a recipient ALWAYS asks.
        for label in ["To", "Cc", "Bcc", "Reply-To"] {
            let addr = RiskControl(role: "AXTextField", label: label, bundle: "com.apple.mail")
            #expect(GeneralAction.reviewedText("friend@example.com", into: addr, replaces: false, quiet: quiet).asks, "\(label)")
        }
        // Web body stays asking until confirmed on a real Mac (spec item 5 check).
        var webBody = bodyField
        webBody.web = true
        #expect(GeneralAction.reviewedText("Bring tea", into: webBody, replaces: false, quiet: quiet).asks)
        // Newline in Subject asks; secrets refuse/ask and long text asks.
        #expect(GeneralAction.reviewedText("Line1\nLine2", into: subjectField, replaces: false, quiet: quiet).asks)
        #expect(GeneralAction.reviewedText("sk-ant-api03-" + String(repeating: "Ab3", count: 30), into: bodyField, replaces: false, quiet: quiet) != .run)
        #expect(GeneralAction.reviewedText(String(repeating: "a", count: 2049), into: bodyField, replaces: false, quiet: quiet).asks)
        // Unsigned, unclear window, or not made by task all ask.
        #expect(!QuietMail.allowsText("Bring tea", into: bodyField, replaces: false, madeByTask: false, appleSigned: true, windowClear: true, recipients: emptyRecipients))
        #expect(!QuietMail.allowsText("Bring tea", into: bodyField, replaces: false, madeByTask: true, appleSigned: false, windowClear: true, recipients: emptyRecipients))
        #expect(!QuietMail.allowsText("Bring tea", into: bodyField, replaces: false, madeByTask: true, appleSigned: true, windowClear: false, recipients: emptyRecipients))
        // Send and Send Later never run.
        for label in ["Send", "Send Later"] {
            var item = RiskControl(role: "AXMenuItem", label: label, bundle: "com.apple.mail", surface: .menu)
            item.menuBar = "Message"
            #expect(!QuietMail.allowsSave(item, madeByTask: true, appleSigned: true, windowClear: true, recipients: emptyRecipients))
        }
    }
}
