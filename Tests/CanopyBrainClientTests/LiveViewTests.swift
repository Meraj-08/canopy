import Foundation
import Testing
@testable import CanopyBrainClient

struct LiveViewTests {
    private func parse(_ type: String, _ data: String, session: String? = "s") -> BrainServerEvent? {
        BrainServerEvent.parse(jsonString: #"{"type":"\#(type)","session":"s","data":\#(data)}"#, expectedSession: session)
    }

    @Test func repliesAreCumulativeAndOnlyTheLastOneHasAStatus() {
        #expect(parse("realtime.reply", #"{"id":"q","text":"Exporting","final":false,"route":"live","frame_seq":3}"#)
            == .liveReply(LiveReply(id: "q", text: "Exporting", status: nil)))
        #expect(parse("realtime.reply", #"{"id":"q","text":"Done.","final":true,"status":"answered"}"#)
            == .liveReply(LiveReply(id: "q", text: "Done.", status: .answered)))
    }

    @Test(arguments: [
        #"{"text":"Hi","final":false}"#, #"{"id":"","text":"Hi","final":false}"#, #"{"id":"q","final":false}"#,
        #"{"id":"q","text":"Hi"}"#, #"{"id":"q","text":"Hi","final":true}"#,
        #"{"id":"q","text":"Hi","final":true,"status":"clicked"}"#, #"{"id":"q","text":"Hi","final":false,"status":"answered"}"#,
    ]) func aMalformedReplyIsDropped(_ data: String) {
        #expect(parse("realtime.reply", data) == nil)
    }

    @Test func anotherSessionsWordsAreDropped() {
        let reply = #"{"id":"q","text":"Hi","final":false}"#
        #expect(parse("realtime.reply", reply, session: "other") == nil)
        #expect(parse("realtime.reply", reply, session: nil) == nil)
        #expect(parse("realtime.live.state", #"{"state":"live","provider":"\#(LiveView.provider)"}"#, session: nil) == nil)
    }

    @Test func stateNeedsTheKnownProviderAndKeepsOnlyTimings() throws {
        guard case .liveView(let report)? = parse("realtime.live.state", """
            {"state":"live","provider":"\(LiveView.provider)","connect_ms":210.5,"first_text_ms":-1,"uploads":3}
            """) else { return #expect(Bool(false)) }
        #expect(report.state == .live && report.connectMs == 210.5 && report.firstTextMs == nil && report.replyMs == nil)
        #expect(parse("realtime.live.state", #"{"state":"live","provider":"openai-realtime:other"}"#) == nil)
        #expect(parse("realtime.live.state", #"{"state":"acting","provider":"\#(LiveView.provider)"}"#) == nil)
    }

    /// The ordinary error event would end the request.
    @Test func aRefusedQuestionIsNotATaskError() {
        #expect(parse("error", #"{"code":"live_unavailable","message":"x"}"#)
            == .liveReply(LiveReply(id: nil, text: "", status: .unavailable)))
    }

    @Test func onlyARequestedViewFromTheNamedProviderIsAccepted() throws {
        let on = [LiveView.capability]
        #expect(try LiveView.negotiated(requested: true, capabilities: on, provider: LiveView.provider))
        #expect(try !LiveView.negotiated(requested: true, capabilities: [], provider: nil))
        #expect(throws: (any Error).self) { try LiveView.negotiated(requested: false, capabilities: on, provider: LiveView.provider) }
        #expect(throws: (any Error).self) { try LiveView.negotiated(requested: true, capabilities: on, provider: nil) }
        #expect(throws: (any Error).self) { try LiveView.negotiated(requested: true, capabilities: on, provider: "openai-realtime:other") }
    }

    @Test func theHelperIsLaunchedWithItOnlyForAnOnlineOpenAIModel() throws {
        func plan(_ chain: String, local: Bool = false, live: Bool = true) throws -> BrainLaunchPlan {
            try BrainProcessManager.makeLaunchPlan(repoRoot: .temporaryDirectory, providerChain: chain, localOnly: local,
                                                   pythonExecutable: "/bin/sh", liveView: live)
        }
        let live = try plan("openai:gpt-6.1-terra")
        let index = try #require(live.arguments.firstIndex(of: "--live"))
        #expect(live.usesLiveView && live.arguments[index + 1] == LiveView.provider)
        #expect(try live != plan("openai:gpt-6.1-terra", live: false))
        #expect(try !plan("openai:gpt-6.1-terra", live: false).usesLiveView)
        #expect(try !plan("openai:gpt-6.1-terra", local: true).usesLiveView)
        #expect(try !plan("anthropic:claude-sonnet-5-6,openai:gpt-6.1-terra").usesLiveView)
        #expect(try !plan("").usesLiveView)
    }

    @Test(arguments: [
        "What is happening?", "what are you doing", "Why did you press that?", "is it done", "Pip, how long will this take?",
        "Did you save the file?", "Can you see the chart?", "could you explain this step", "Almost done?",
        "Yeh kya hai?", "kitna time lagega", "क्या हो रहा है?", "यह कब तक होगा?", "How do I open this myself?",
        "Why did it stop, did you save the file?", "Did you open Notes and type it?", "What is this, the export?",
        "Which file did you use, the first one?", "What does Save do, and why is it grey?", "Is the 1.5 version open?",
        "Is this the right chart, or do you need another one?", "What’s happening and why is it slow?",
        "Did you save the draft and send it?", "Why did you stop but not say anything?", "Is it saved, and don't you need my name?",
        "Is the yoga mat visible?",
    ]) func aQuestionAsksAboutTheTask(_ text: String) {
        #expect(LiveView.isQuestion(text))
    }

    @Test(arguments: [
        "", "make it blue", "Can you make it blue?", "could you open Notes", "please hurry", "What about blue?", "how about Friday",
        "what if you use red", "Why don't you use Friday?", "What is this? Open Notes and type hello", "when done, save it",
        "Open Notes and type hello?", "do the second one", "have it say hello", "is it done, then open Safari",
        "Is it done, please open Safari", "Is it done, open Safari", "is it done please open Safari", "Is it done and open Safari",
        "What is this, and then make it blue", "Can you see the chart, make it blue", "Is it done? Pip, go back", "Is it done\nopen Safari",
        "What's that — rename it to Final", "is it done, also export it", "Ho gaya kya, Safari kholo", "क्या हो गया, सफारी खोलो",
        "Is it saved, don’t send it",
        "Did you save the draft but don’t send it yet", "Did you save the draft but do not send it", "Did you save the draft and dont send it yet",
        "Did you save the draft don't send it yet", "Did you save the draft but never send it", "Did you save the draft but don't email it",
        "Did you save the draft but send it to Sam", "Did you save the draft and now send it", "Did you open Notes but wait",
        "Kya draft save kiya lekin mat bhejo", "Kya draft save kiya aur Safari kholo", "क्या ड्राफ्ट सेव किया लेकिन मत भेजो", "क्या नोट्स खोलो और भेजना मत", "Notes kholo?", "नोट्स खोलो?", "blue", "Export finished.",
    ]) func anythingThatCouldBeAnInstructionIsNotAQuestion(_ text: String) {
        #expect(!LiveView.isQuestion(text))
    }

    /// The helper counts code points, so Hindi must not pass here and fail there.
    @Test func lengthIsCountedLikeTheHelperCounts() {
        let long = "क्या " + String(repeating: "कि", count: 999)
        #expect(long.count < 2_000 && long.unicodeScalars.count > 2_000)
        #expect(!LiveView.isQuestion(long))
    }

    @MainActor @Test func theChoiceIsOffUntilTurnedOn() throws {
        let domain = "LiveViewChoice." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.effective.liveView == nil)
        #expect(preferences.update { $0.liveView = true })
        #expect(Preferences(defaults: defaults).effective.liveView == true)
        #expect(preferences.startFresh() && preferences.effective.liveView == nil)
    }
}
