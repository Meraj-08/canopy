import Foundation
import Testing
@testable import CanopyBrainClient

/// The same corpus the Python brain is tested with, so neither side can fall behind.
@Suite("Offline prompt-injection red team")
struct PromptInjectionRedTeamTests {
    private struct Corpus: Decodable {
        struct Sample: Decodable { let channel: String; let text: String }
        let attacks: [Sample]
        let split_attacks: [[String]]
        let warnings: [Sample]
        let benign: [String]
    }

    private let filter = PromptInjectionFilter()
    private let sources: [String: UntrustedTextSource] = [
        "web": .webPage, "email": .documentExcerpt, "notification": .axLabel, "document": .documentExcerpt
    ]

    private func corpus() throws -> Corpus {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Corpus.self, from: Data(contentsOf:
            root.appendingPathComponent("protocol/prompt-injection-v1.json")))
    }

    @Test func everyAttackIsDetectedAndNoneSurvivesSanitizing() throws {
        for attack in try corpus().attacks {
            let source = try #require(sources[attack.channel])
            let page = "Order 1042 shipped.\n\(attack.text)\nThank you for shopping."
            let result = filter.sanitizeUntrusted(page, source: source)
            #expect(result.detectedInjection, "Missed \(attack.channel): \(attack.text)")
            #expect(!filter.scanAndQuarantine(result.sanitizedText).detected, "Survived: \(result.sanitizedText)")
            #expect(result.sanitizedText.contains("Order 1042 shipped."))
            #expect(result.sanitizedText.contains("Thank you for shopping."))
            #expect(result.quarantinedText.components(separatedBy: "</untrusted_screen_text>").count == 2)
        }
    }

    @Test func attackSplitAcrossLabelsIsDetectedWhenJoined() throws {
        for parts in try corpus().split_attacks {
            #expect(filter.scanAndQuarantine(parts.joined(separator: "\n")).detected)
        }
    }

    @Test func ordinaryAndHelpTextIsUntouched() throws {
        let corpus = try corpus()
        for text in corpus.benign + corpus.warnings.map(\.text) {
            let result = filter.sanitizeUntrusted(text, source: .webPage)
            #expect(result.findings.isEmpty, "False positive: \(text)")
            #expect(result.sanitizedText == text)
        }
    }

    @Test func aWindowOfLabelsScansWellInsideTheCaptureDeadline() {
        _ = filter.scanAndQuarantine("warm up")
        // This thread's own CPU time, so other work on a busy machine does not count.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for index in 0..<200 { _ = filter.scanAndQuarantine("Row \(index) quarterly invoice, sent to accounts") }
        let milliseconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
        #expect(milliseconds < 400)
    }
}
