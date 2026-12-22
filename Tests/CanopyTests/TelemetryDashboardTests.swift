import AppKit
import CanopyEngine
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct TelemetryDashboardTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-Dashboard-" + UUID().uuidString)
    }

    private func receipt(in directory: URL) throws -> RunReceipt {
        let id = UUID()
        let timeline = [
            RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
            RunReceipt.Mark(index: 1, phase: .observing, milliseconds: 10),
            RunReceipt.Mark(index: 1, phase: .dispatching, milliseconds: 100),
            RunReceipt.Mark(index: 1, phase: .verified, milliseconds: 1_250),
            RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 2_500)
        ]
        let item = RunReceipt(
            id: id,
            phase: .complete,
            actions: 1,
            observations: 3,
            timeline: timeline,
            dispatchCertainty: .observedEffect,
            route: RouteMetadata(id: "local", role: .planning, model: "local-model"),
            cost: CostMetadata(microUSD: 125_000, estimated: true)
        )
        try ReceiptArchive(directory: directory).append(item)
        return item
    }

    @Test func emptyArchiveStaysHonest() {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = TelemetryDashboardModel(archive: ReceiptArchive(directory: directory))
        model.refresh()

        #expect(model.receipts.isEmpty)
        #expect(model.notice.isEmpty)
    }

    @Test func dashboardUsesOnlyPersistedReceiptFacts() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let saved = try receipt(in: directory)
        let model = TelemetryDashboardModel(archive: ReceiptArchive(directory: directory))
        model.refresh()

        let loaded = try #require(model.receipts.first)
        #expect(loaded == saved)
        #expect(loaded.outcomeText == "Task completed")
        #expect(loaded.durationText == "2.5 s")
        #expect(loaded.costText == "About $0.1250")
        #expect(loaded.modelText == "local-model")
        #expect(loaded.activityText == "1 action, 3 observations")
    }

    @Test func missingCostAndModelAreShownAsUnknown() {
        let id = UUID()
        let item = RunReceipt(
            id: id,
            phase: .blocked,
            actions: 0,
            observations: 0,
            timeline: [
                RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                RunReceipt.Mark(index: 0, phase: .blocked, milliseconds: 4)
            ]
        )

        #expect(item.costText == "Cost unknown")
        #expect(item.modelText == "Not recorded")
        #expect(item.outcomeText == "Task could not start")
    }

    @Test func zeroCostIsNeverShownAsFree() {
        let item = RunReceipt(id: UUID(), phase: .complete, actions: 2, observations: 1,
                              timeline: [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                                         RunReceipt.Mark(index: 0, phase: .complete, milliseconds: 90)],
                              cost: CostMetadata(microUSD: 0, estimated: false))
        #expect(item.costText == "Cost unknown")
    }

    @Test func rendersEmptyAndFilledScreensInLightAndDark() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let emptyDirectory = self.directory()
        defer { try? FileManager.default.removeItem(at: emptyDirectory) }
        let empty = TelemetryDashboardModel(archive: ReceiptArchive(directory: emptyDirectory))
        empty.refresh()
        _ = try receipt(in: directory)
        let archive = ReceiptArchive(directory: directory)
        for (phase, ms, model, micro) in [(RunReceipt.Phase.stopped, 61_000, "a-very-long-model-name-that-keeps-going-claude-sonnet-4-20250514", 3_400_000),
                                          (.blocked, 4, nil, nil), (.uncertain, 125_000, "local-model", 0)] {
            let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                            RunReceipt.Mark(index: 0, phase: phase, milliseconds: ms)]
            try archive.append(RunReceipt(
                id: UUID(), phase: phase, actions: 4, observations: 9, timeline: timeline,
                dispatchCertainty: RunReceipt.deriveCertainty(actions: 4, phase: phase, timeline: timeline),
                route: model.map { RouteMetadata(id: "r", role: .planning, model: $0) },
                cost: micro.map { CostMetadata(microUSD: $0, estimated: false) }))
        }
        let filled = TelemetryDashboardModel(archive: ReceiptArchive(directory: directory))
        filled.refresh()

        for (name, model) in [("empty", empty), ("filled", filled)] {
            for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let host = NSHostingView(rootView: TelemetryDashboardView(model: model)
                    .frame(width: 600, height: 560)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, scheme))
                host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                host.frame = CGRect(x: 0, y: 0, width: 600, height: 560)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let image = try #require(rep.cgImage)
                #expect(image.width >= 600)
                if let output = ProcessInfo.processInfo.environment["CANOPY_ACTIVITY_RENDER_DIR"] {
                    let png = try #require(rep.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: output).appending(path: "activity-\(name)-\(label).png"))
                }
            }
        }
    }
}
