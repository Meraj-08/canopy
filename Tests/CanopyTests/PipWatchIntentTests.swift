import Testing
@testable import Canopy

struct PipWatchIntentTests {
    @Test(arguments: [
        ("Tell me when this says Approved", "Approved", PipWatchLanguage.english),
        ("Let me know when the status says “Ready, set.”", "Ready, set.", .english),
        ("Watch for “Ready for review”", "Ready for review", .english),
        ("jab status Done ho jaye to batana", "Done", .hinglish),
        ("जब यह पूरा हो जाए तो बताना", "पूरा", .hindi),
        ("जब यह नया संदेश हो जाए तो बताना", "नया संदेश", .hindi),
    ])
    @MainActor
    func namedStatusRequestsReachTheConsentPicker(text: String, label: String, language: PipWatchLanguage) {
        #expect(LiveSessionController.WatchSubmission.classify(text, mode: .background, enabled: true)
                == .offer(.export, .named(label), language))
        #expect(PipWatchIntent.reviewed(text, enabled: false) == nil)
    }

    @Test(arguments: [
        "Tell me when this says",
        "Tell me when the other window says Approved",
        "Tell me when this says Approved or Ready",
        "Tell me when this says “Approved” and “Ready”",
        "Tell me when this says Approved, then send that to the team",
        "jab status ho jaye to batana",
        "जब यह हो जाए तो बताना",
        "जब यह पूरा या तैयार हो जाए तो बताना",
    ])
    @MainActor
    func unclearNamedWatchRequestsAskForTextAndWindow(text: String) {
        guard case .explain = LiveSessionController.WatchSubmission.classify(text, mode: .background, enabled: true)
        else { Issue.record("Expected a clarification for \(text)"); return }
    }

    @Test(arguments: [
        ("Tell me when the upload finishes", PipWatchIntent.propose(.upload, .completionOrFailure, .english)),
        ("जब अपलोड पूरा हो जाए तो बताना", .propose(.upload, .completionOrFailure, .hindi)),
        ("jab upload complete ho jaye toh bata dena", .propose(.upload, .completionOrFailure, .hinglish)),
        ("Watch this build.", PipWatchIntent.propose(.build, .completionOrFailure, .english)),
        ("Pip, tell me when my export finishes.", .propose(.export, .completionOrFailure, .english)),
        ("Let me know if the export fails.", .propose(.export, .failureOnly, .english)),
        ("एक्सपोर्ट पूरा हो जाए तो मुझे बताना।", .propose(.export, .completionOrFailure, .hindi)),
        ("अगर डाउनलोड फेल हो जाए तो मुझे बताना।", .propose(.download, .failureOnly, .hindi)),
        ("Build fail ho toh bata dena.", .propose(.build, .failureOnly, .hinglish)),
        ("agar download complete ho jaye to mujhe batana", .propose(.download, .completionOrFailure, .hinglish)),
    ])
    func reviewedRequestsProposeOneJobAndOutcome(text: String, expected: PipWatchIntent) {
        #expect(PipWatchIntent.reviewed(text, enabled: true) == expected)
        #expect(PipWatchIntent.reviewed(text, enabled: false) == nil)
    }

    @Test(arguments: [
        "Don't watch this build.",
        "Do not tell me if the build fails.",
        "Don't stop watching.",
        "Watch this.",
        "Watch this build and the export.",
        "Keep watching this build while I work in Chrome.",
        "Watch the other build.",
        "Tell me when the build finishes, then send it to the team.",
        "Stop watching and start watching the export.",
        "Stop?",
        "No, the other window.",
        "बिल्ड पूरा हो जाए तो मुझे मत बताना।",
        "Build fail ho toh mat bata dena.",
    ])
    func ambiguousMixedAndNegatedRequestsDoNotPropose(text: String) {
        #expect(PipWatchIntent.reviewed(text, enabled: true) == .clarify)
    }

    @Test(arguments: [true, false])
    func standaloneStopsRemainAvailable(enabled: Bool) {
        for text in ["Stop", "Pip, stop!", "रुको।", "ruko"] {
            #expect(PipWatchIntent.reviewed(text, enabled: enabled) == .globalStop)
        }
        for text in ["Stop watching.", "देखना बंद करो।", "watch band karo"] {
            #expect(PipWatchIntent.reviewed(text, enabled: enabled) == .stopWatching)
        }
    }

    @Test(arguments: [
        "Type the word stop.", "Type ‘stop watching’ in the document.", "“Stop”",
        "The log says build failed.", "Download 100%", "Is the build finished?",
        "Tell me when the meeting starts.", "pipette, stop", "startup",
    ])
    func literalStatusAndUnrelatedTextDoNotBecomeWatchIntents(text: String) {
        #expect(PipWatchIntent.reviewed(text, enabled: true) == nil)
    }
}
