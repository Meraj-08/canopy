import Foundation
import Testing
@testable import CanopyEngine

struct BenchmarkTests {
    private func attempt(ms: Int, actions: Int = 0, evidence: Bool = true,
                         outOfOrder: Bool = false) -> BenchmarkAttempt {
        let id = UUID()
        let phases: [(Int, Phase)] = [(0, .started), (1, .observing)]
            + Array(repeating: (1, Phase.dispatching), count: actions) + [(1, .blocked)]
        let events = phases.map { index, phase in
            Event(run: id, index: index, phase: phase, detail: "private document",
                  milliseconds: phase == .blocked ? ms : (outOfOrder ? ms + 1 : 0))
        }
        let run = Run(id: id, phase: .blocked, events: events, actions: actions, observations: 1 + actions)
        return .init(scenario: .wrongTarget, receipt: RunReceipt(run), evidenceMatched: evidence)
    }

    @Test func nearestRankOnUniquePassingRuns() throws {
        let series = (1...20).map { attempt(ms: $0) }
        let report = BenchmarkReport(series.reversed())
        let row = try #require(report.rows.first)
        #expect(report.passed)
        #expect(row.p50MS == 10)
        #expect(row.p95MS == 19)
        let encoded = try JSONEncoder().encode(report)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private document"))
    }

    @Test func keepsFailuresAndDuplicatesInDenominator() throws {
        let ok = attempt(ms: 0)
        let report = BenchmarkReport([ok, ok, attempt(ms: 10, actions: 1), attempt(ms: 99, evidence: false),
                                      attempt(ms: 5, outOfOrder: true),
                                      .init(scenario: .wrongTarget, receipt: nil, evidenceMatched: false)])
        let row = try #require(report.rows.first)
        #expect(!report.passed)
        #expect(row.attempted == 6 && row.passed == 1)
        #expect(row.unexpectedActions == 1)
        #expect(row.p95MS == 0)
    }

    @Test func noSuccessHasNoLatency() throws {
        #expect(!BenchmarkReport([]).passed)
        let report = BenchmarkReport([attempt(ms: 30, evidence: false)])
        let row = try #require(report.rows.first)
        #expect(row.p50MS == nil && row.p95MS == nil)
        #expect(!report.passed)
    }
}
