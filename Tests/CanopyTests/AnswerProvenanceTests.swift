import Foundation
import Testing
@testable import Canopy

struct AnswerProvenanceTests {
    @Test(arguments: ["How do you know that?", "How do you know", "Canopy, what's your source?", "What’s your source?",
                      "Where did this come from?", "What did you base it on?", "How do you  know that?",
                      "Canopy,\twhat’s your source?", "What\u{00a0}is your source?"])
    func recognizesSourceFollowUps(_ question: String) {
        #expect(AnswerProvenance.isQuestion(question))
    }

    @Test(arguments: ["How do you know that? Open Mail.", "How do you know that and open Mail?",
                      "How do I know that?", "Type how do you know that", "What was in Mail?",
                      "What’s your source? Open Mail.", "How do you  know that?\tOpen Mail.",
                      "How do you\nknow that?", "How do you know that?\nOpen Mail."])
    func leavesOtherCommandsAlone(_ text: String) {
        #expect(!AnswerProvenance.isQuestion(text))
    }

    @Test func datesSavedRecordsAppNoteUseAndVerifiedObservation() {
        let taskDate = Date(timeIntervalSince1970: 1_761_705_600)
        let noteDate = taskDate.addingTimeInterval(86_400)
        let liveDate = noteDate.addingTimeInterval(86_400)
        let sources = AnswerProvenance(records: [.init(conversationID: UUID(), entryID: UUID(), date: taskDate)],
                                       verifiedAt: liveDate, appNotes: .init(revision: UUID(), includedAt: noteDate))
        let explanation = sources.explanation
        #expect(explanation.contains("saved task record dated " + taskDate.formatted(date: .abbreviated, time: .omitted)))
        #expect(explanation.contains("saved app notes on " + noteDate.formatted(date: .abbreviated, time: .omitted)))
        #expect(explanation.contains("verified a result in the app on this Mac at " +
                                     liveDate.formatted(date: .abbreviated, time: .shortened)))
    }
}
