import AppKit
import CanopyEngine
import Darwin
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
            route: RouteMetadata(id: "local", role: .planning, model: "local-model", endpoint: "http://127.0.0.1:11434"),
            cost: CostMetadata(microUSD: 0, estimated: false, basis: .onThisMac)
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
        #expect(loaded.costText == "No charge, ran on this Mac")
        #expect(loaded.modelText == "A model on this Mac")
        #expect(loaded.summaryText == "Made 1 change and checked the result.")
        #expect(loaded.activityText == "1 action, 3 looks at the screen")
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

    @Test func onlineModelNamesAndCostsStayHonest() {
        #expect(RunReceipt.friendlyModelName("claude-sonnet-4-20250514") == "Claude Sonnet 4")
        #expect(RunReceipt.friendlyModelName("gpt-6-luna") == "GPT 6 Luna")
        let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                        RunReceipt.Mark(index: 0, phase: .stopped, milliseconds: 90_000)]
        let item = RunReceipt(id: UUID(), phase: .stopped, actions: 0, observations: 2, timeline: timeline,
                              issue: .cancelled,
                              route: RouteMetadata(id: "r", role: .planning, model: "claude-sonnet-4"),
                              cost: CostMetadata(microUSD: 1_500, estimated: true))
        #expect(item.costText == "About $0.0015")
        #expect(item.modelText == "Claude Sonnet 4")
        #expect(item.durationText == "1 min 30 s")
        #expect(item.summaryText == "Looked at your screen and changed nothing. You stopped it.")
    }

    @Test func planCostsShowNoAmountAndOldReceiptsStayReadable() throws {
        func item(_ cost: CostMetadata) -> RunReceipt {
            RunReceipt(id: UUID(), phase: .complete, actions: 0, observations: 0,
                       timeline: [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                                  RunReceipt.Mark(index: 0, phase: .complete, milliseconds: 5)],
                       cost: cost)
        }
        #expect(item(CostMetadata(microUSD: 900, estimated: false, basis: .planExtraCharges)).costText
                == "Your plan, extra charges possible")
        #expect(item(CostMetadata(microUSD: 900, estimated: false, basis: .includedInPlan)).costText
                == "Included in your plan")
        #expect(item(CostMetadata(microUSD: 900, estimated: true, basis: .unknown)).costText == "Cost unknown")
        #expect(item(CostMetadata(microUSD: 1_500, estimated: false, basis: .estimate)).costText == "About $0.0015")
        #expect(item(CostMetadata(microUSD: 1_500, estimated: false)).costText == "$0.0015")

        let old = Data(#"{"microUSD":1500,"estimated":true}"#.utf8)
        let decoded = try JSONDecoder().decode(CostMetadata.self, from: old)
        #expect(decoded.basis == nil)
        let future = Data(#"{"microUSD":1,"estimated":false,"basis":"something new"}"#.utf8)
        #expect(try JSONDecoder().decode(CostMetadata.self, from: future).basis == nil)
        let round = try JSONDecoder().decode(CostMetadata.self, from: JSONEncoder().encode(
            CostMetadata(microUSD: 0, estimated: false, basis: .planExtraCharges)))
        #expect(round.basis == .planExtraCharges)
    }

    @Test func loopbackProxyIsNotProofOfLocalOrFree() {
        func item(micro: Int, basis: CostBasis?) -> RunReceipt {
            RunReceipt(id: UUID(), phase: .complete, actions: 1, observations: 1,
                       timeline: [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                                  RunReceipt.Mark(index: 0, phase: .complete, milliseconds: 5)],
                       route: RouteMetadata(id: "r", role: .planning, model: "claude-sonnet-4",
                                            endpoint: "http://127.0.0.1:8080"),
                       cost: CostMetadata(microUSD: micro, estimated: false, basis: basis))
        }
        let zero = item(micro: 0, basis: nil)
        #expect(zero.costText == "Cost unknown")
        #expect(zero.modelText == "Claude Sonnet 4")
        #expect(!zero.provenOnThisMac)
        #expect(item(micro: 2_000, basis: nil).costText == "$0.0020")
        #expect(!item(micro: 2_000, basis: nil).provenOnThisMac)
        #expect(item(micro: 0, basis: .planExtraCharges).costText == "Your plan, extra charges possible")
        #expect(item(micro: 2_000, basis: .estimate).costText == "About $0.0020")
        let proven = item(micro: 0, basis: .onThisMac)
        #expect(proven.costText == "No charge, ran on this Mac")
        #expect(proven.modelText == "A model on this Mac")
    }

    @Test func zeroObservationsNeverClaimScreenAccess() {
        let item = RunReceipt(id: UUID(), phase: .blocked, actions: 0, observations: 0,
                              timeline: [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                                         RunReceipt.Mark(index: 0, phase: .blocked, milliseconds: 3)])
        #expect(item.summaryText == "No changes were made.")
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
        let local = "http://127.0.0.1:11434"
        var minutesAgo = 0.0
        for (phase, actions, ms, model, endpoint, micro) in [
            (Phase.stopped, 2, 61_000, "claude-sonnet-4-20250514", "https://api.example.com/v1", 3_400),
            (.blocked, 0, 4, nil, nil, nil),
            (.uncertain, 4, 125_000, "local-model", local, 0),
            (.complete, 1, 8_000, "gpt-6-luna", local, 0)
        ] as [(Phase, Int, Int, String?, String?, Int?)] {
            let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                            RunReceipt.Mark(index: 0, phase: phase, milliseconds: ms)]
            minutesAgo += 700
            try archive.append(RunReceipt(
                id: UUID(), phase: phase, actions: actions, observations: 9, timeline: timeline,
                dispatchCertainty: RunReceipt.deriveCertainty(actions: actions, phase: phase, timeline: timeline),
                route: model.map { RouteMetadata(id: "r", role: .planning, model: $0, endpoint: endpoint) },
                cost: micro.map { CostMetadata(microUSD: $0, estimated: false, basis: model == "local-model" ? .onThisMac : nil) },
                recordedAt: minutesAgo == 700 ? nil : Date().addingTimeInterval(-minutesAgo * 60)))
        }
        let filled = TelemetryDashboardModel(archive: ReceiptArchive(directory: directory))
        filled.refresh()

        filled.isTaskActive = false
        let active = TelemetryDashboardModel(archive: ReceiptArchive(directory: directory))
        active.refresh()
        active.isTaskActive = true
        let plansDirectory = self.directory()
        defer { try? FileManager.default.removeItem(at: plansDirectory) }
        let plansArchive = ReceiptArchive(directory: plansDirectory)
        for (phase, model, basis, micro) in [
            (Phase.complete, "claude-sonnet-4-20250514", CostBasis.planExtraCharges, 0),
            (.complete, "gpt-6-luna", .includedInPlan, 0),
            (.uncertain, "gpt-6-luna", nil, 0),
            (.stopped, "claude-sonnet-4-20250514", .estimate, 1_800)
        ] as [(Phase, String, CostBasis?, Int)] {
            let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                            RunReceipt.Mark(index: 0, phase: phase, milliseconds: 12_000)]
            try plansArchive.append(RunReceipt(
                id: UUID(), phase: phase, actions: 2, observations: 5, timeline: timeline,
                dispatchCertainty: RunReceipt.deriveCertainty(actions: 2, phase: phase, timeline: timeline),
                route: RouteMetadata(id: "r", role: .planning, model: model, endpoint: local),
                cost: CostMetadata(microUSD: micro, estimated: basis == .estimate, basis: basis)))
        }
        let plans = TelemetryDashboardModel(archive: plansArchive)
        plans.refresh()
        for (name, model) in [("empty", empty), ("completed", filled), ("active", active), ("plans", plans)] {
            for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let host = NSHostingView(rootView: TelemetryDashboardView(model: model)
                    .frame(width: 600, height: 820)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, scheme))
                host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                host.frame = CGRect(x: 0, y: 0, width: 600, height: 820)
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

    private func finished(_ phase: Phase = .complete) -> RunReceipt {
        let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                        RunReceipt.Mark(index: 1, phase: .dispatching, milliseconds: 100),
                        RunReceipt.Mark(index: 1, phase: phase, milliseconds: 900)]
        return RunReceipt(id: UUID(), phase: phase, actions: 1, observations: 2, timeline: timeline,
                          dispatchCertainty: RunReceipt.deriveCertainty(actions: 1, phase: phase, timeline: timeline))
    }

    @Test func twoTasksWithDelayedCostsStayApartAndSurviveReopen() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = ActivityRecorder(archive: ReceiptArchive(directory: directory))
        let first = finished()
        let second = finished()
        #expect(recorder.record(first))
        #expect(recorder.record(second))
        #expect(!recorder.record(first))

        // Cost for the first task arrives after the second finished; the second stays unknown.
        #expect(recorder.attach(TaskCostEvidence(runID: first.id, microUSD: 2_000, basis: .estimate)))
        #expect(!recorder.attach(TaskCostEvidence(runID: first.id, microUSD: 9_000, basis: .estimate)))
        #expect(!recorder.attach(TaskCostEvidence(runID: UUID(), microUSD: 5, basis: .estimate)))
        #expect(!recorder.attach(TaskCostEvidence(runID: second.id, microUSD: 7, basis: .planExtraCharges)))

        let reopened = ReceiptArchive(directory: directory)
        let stored = try reopened.list()
        #expect(stored.map(\.id) == [second.id, first.id])
        #expect(stored[1].costText == "About $0.0020")
        #expect(stored[0].costText == "Cost unknown")
        #expect(stored.allSatisfy { $0.reason == nil && $0.route == nil })

        // A repeated finish event after a restart changes nothing.
        #expect(!ActivityRecorder(archive: reopened).record(first))
        #expect(try reopened.list() == stored)
    }

    @Test func failedLateCostWriteChangesNothingAndReportsFailure() throws {
        let directory = directory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let archive = ReceiptArchive(directory: directory)
        let recorder = ActivityRecorder(archive: archive)
        let first = finished()
        let second = finished()
        #expect(recorder.record(first))
        #expect(recorder.record(second))
        let before = try archive.list()

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let ok = recorder.attach(TaskCostEvidence(runID: first.id, microUSD: 2_000, basis: .estimate))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        #expect(!ok)
        #expect(try ReceiptArchive(directory: directory).list() == before)
    }

    @Test func safeIdentifiersSurviveRecording() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = finished()
        let withIDs = RunReceipt(
            id: base.id, phase: base.phase, actions: base.actions, observations: base.observations,
            timeline: base.timeline, dispatchCertainty: base.dispatchCertainty,
            effectID: "effect-1", attemptID: "attempt-1", observationID: "obs-1",
            comparison: ComparisonDigest(keyID: "k1", algorithm: ComparisonDigest.algorithmName,
                                         value: String(repeating: "ab", count: 32)))
        let archive = ReceiptArchive(directory: directory)
        #expect(ActivityRecorder(archive: archive).record(withIDs))
        let stored = try #require(try archive.list().first)
        #expect(stored.effectID == "effect-1" && stored.attemptID == "attempt-1" && stored.observationID == "obs-1")
        #expect(stored.comparison == withIDs.comparison)
        #expect(ActivityRecorder(archive: archive).attach(TaskCostEvidence(runID: base.id, microUSD: 0, basis: .includedInPlan)))
        #expect(try archive.list().first?.effectID == "effect-1")
    }

    @Test func recorderStampsFinishTimeAndKeepsItWhenCostArrivesLater() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = finished()
        let archive = ReceiptArchive(directory: directory)
        let moment = Date(timeIntervalSince1970: 1_710_064_860.9)
        let recorder = ActivityRecorder(archive: archive, clock: { moment })
        #expect(recorder.record(base))
        #expect(try archive.list().first?.recordedAt == Date(timeIntervalSince1970: 1_710_064_860))
        #expect(recorder.attach(TaskCostEvidence(runID: base.id, microUSD: 0, basis: .includedInPlan)))
        #expect(try ReceiptArchive(directory: directory).list().first?.recordedAt == Date(timeIntervalSince1970: 1_710_064_860))
    }

    @Test func receiptsWithoutOrWithDamagedTimeStillLoadAndShowNoTime() throws {
        let old = finished()
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        #expect(object["recordedAt"] == nil)
        #expect(old.whenText() == nil)
        for damaged: Any in ["yesterday", -5, 1e30] {
            object["recordedAt"] = damaged
            let data = try JSONSerialization.data(withJSONObject: object)
            let loaded = try JSONDecoder().decode(RunReceipt.self, from: data)
            #expect(loaded.id == old.id && loaded.recordedAt == nil)
        }
    }

    @Test func timeReadsInTheMacsLanguageClockAndZone() throws {
        func receipt(at date: Date) -> RunReceipt {
            let base = finished()
            return RunReceipt(id: base.id, phase: base.phase, actions: base.actions, observations: base.observations,
                              timeline: base.timeline, recordedAt: date)
        }
        func calendar(_ zone: String) -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            return calendar
        }
        let plain: (String?) -> String? = { $0?.replacingOccurrences(of: "\u{202F}", with: " ") }
        // 2024-03-10 04:11 UTC is 09:41 in Kolkata and 20:11 the evening before in Los Angeles.
        let moment = Date(timeIntervalSince1970: 1_710_043_860)
        let now = moment.addingTimeInterval(3_600)
        let kolkata = calendar("Asia/Kolkata")
        #expect(plain(receipt(at: moment).whenText(now: now, calendar: kolkata, locale: Locale(identifier: "en_US"))) == "Today, 9:41 AM")
        #expect(receipt(at: moment).whenText(now: now, calendar: kolkata, locale: Locale(identifier: "en_GB")) == "Today, 09:41")
        let losAngeles = calendar("America/Los_Angeles")
        #expect(plain(receipt(at: moment).whenText(now: now, calendar: losAngeles, locale: Locale(identifier: "en_US"))) == "Today, 8:11 PM")
        #expect(plain(receipt(at: moment).whenText(now: now.addingTimeInterval(86_400), calendar: losAngeles,
                                                   locale: Locale(identifier: "en_US"))) == "Yesterday, 8:11 PM")
        let older = receipt(at: moment).whenText(now: now.addingTimeInterval(3 * 86_400), calendar: kolkata,
                                                 locale: Locale(identifier: "en_US"))
        #expect(older?.hasPrefix("Mar 10, 2024") == true)
    }

    @Test func summaryNeverOverclaimsChecksOrSending() {
        let base = finished()
        func make(_ phase: Phase, _ certainty: DispatchCertainty?) -> RunReceipt {
            RunReceipt(id: UUID(), phase: phase, actions: 3, observations: 2, timeline: base.timeline,
                       dispatchCertainty: certainty)
        }
        #expect(make(.complete, .observedEffect).summaryText == "Made 3 changes and checked the result.")
        #expect(make(.uncertain, .observedEffect).summaryText == "Tried 3 changes. Some were checked, but the task did not finish.")
        #expect(make(.complete, nil).summaryText == "Tried 3 changes. Whether they worked was not recorded.")
        #expect(!make(.complete, nil).summaryText.contains("Nothing was sent"))
        let tiny = RunReceipt(id: UUID(), phase: .complete, actions: 0, observations: 0, timeline: base.timeline,
                              cost: CostMetadata(microUSD: 7, estimated: true, basis: .estimate))
        #expect(tiny.costText == "Less than $0.0001")
    }

    @Test func lateSaveNeverReplacesACostAnotherProcessStored() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = finished()
        let archive = ReceiptArchive(directory: directory)
        let withCost = RunReceipt(id: base.id, phase: base.phase, actions: base.actions, observations: base.observations,
                                  timeline: base.timeline, dispatchCertainty: base.dispatchCertainty,
                                  cost: CostMetadata(microUSD: 1_200, estimated: false))
        try archive.append(withCost)
        #expect(try archive.appendIfAbsent(base) == false)
        #expect(ActivityRecorder(archive: archive).submit(base) == .duplicate)
        #expect(try archive.list().first?.cost?.microUSD == 1_200)
    }

    private func hold(_ directory: URL) -> Int32 {
        let fd = open(directory.appendingPathComponent(".lock").path, O_RDWR)
        _ = flock(fd, LOCK_EX | LOCK_NB)
        return fd
    }

    private func release(_ fd: Int32) { flock(fd, LOCK_UN); close(fd) }

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func seeded(center: NotificationCenter = NotificationCenter()) throws -> (URL, ReceiptArchive, ActivityRecorder) {
        let directory = directory()
        let archive = ReceiptArchive(directory: directory)
        try archive.append(finished())
        let recorder = ActivityRecorder(archive: archive, retryDelays: [.milliseconds(10), .milliseconds(10), .milliseconds(10)], center: center)
        return (directory, archive, recorder)
    }

    @Test func busyArchiveKeepsReceiptsInOrderAndSavesOnceReleased() async throws {
        let (directory, archive, recorder) = try seeded()
        defer { try? FileManager.default.removeItem(at: directory) }
        var changes = 0
        recorder.onChange = { changes += 1 }
        let first = finished(), second = finished()
        let fd = hold(directory)
        #expect(recorder.submit(first) == .pending)
        #expect(recorder.submit(second) == .pending)
        #expect(recorder.submit(first) == .duplicate)
        release(fd)
        await settle { (try? archive.list().count) == 3 }
        let stored = try ReceiptArchive(directory: directory).list()
        #expect(stored.map(\.id).prefix(2) == [second.id, first.id])
        #expect(stored.count == 3)
        #expect(recorder.saveProblem == nil && changes >= 1)
        #expect(recorder.submit(second) == .duplicate)
    }

    @Test func persistentLockGivesUpWithPlainNoticeAndNoTaskContent() async throws {
        let (directory, archive, recorder) = try seeded()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = TelemetryDashboardModel(archive: archive)
        model.bind(to: recorder)
        let fd = hold(directory)
        #expect(recorder.submit(finished()) == .pending)
        await settle { recorder.saveProblem != nil }
        release(fd)
        #expect(recorder.saveProblem == ActivityRecorder.saveProblemText)
        #expect(model.notice == ActivityRecorder.saveProblemText)
        try await Task.sleep(for: .milliseconds(80))
        #expect(try archive.list().count == 1)
    }

    @Test func permanentErrorsAreNotRetried() throws {
        let (directory, archive, recorder) = try seeded()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        #expect(recorder.submit(finished()) == .failed)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(recorder.saveProblem != nil)
        #expect(try archive.list().count == 1)
    }

    @Test func clearingHistoryDropsReceiptsStillWaiting() async throws {
        let center = NotificationCenter()
        let (directory, archive, recorder) = try seeded(center: center)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fd = hold(directory)
        #expect(recorder.submit(finished()) == .pending)
        release(fd)
        _ = try archive.clear()
        center.post(name: .runHistoryCleared, object: nil)
        try await Task.sleep(for: .milliseconds(120))
        #expect(try archive.list().isEmpty)
    }

    @Test func dashboardLiveBindsResponseTimingAndTaskActivityWithVisibleP95AndCounts() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let domain = "TelemetryDashboardTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }

        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        let model = TelemetryDashboardModel(archive: ReceiptArchive(directory: directory))
        model.bind(to: session)

        #expect(!model.isTaskActive)
        #expect(model.responseTimes.count == 4)
        #expect(model.responseTimes.allSatisfy { !$0.hasMeasurements && $0.plainText == "No measurements · n=0" })

        #expect(session.sendCommand("Summarize this page", mode: .dryRun))
        #expect(model.isTaskActive)

        session.emergencyStop(
            reason: "Stopped",
            stopTiming: .init(inputMs: ResponseTiming.uptimeMs(), surface: .telemetryDashboard)
        )
        #expect(!model.isTaskActive)

        let stopAck = try #require(model.responseTimes.first { $0.label == ResponseTiming.Metric.stopAcknowledgement.label })
        #expect(stopAck.sampleCount == 1 && stopAck.p95Ms != nil && stopAck.withinBudget == true)
        #expect(stopAck.plainText.contains("p95 "))
        #expect(stopAck.plainText.contains("target <150 ms (met)"))
        #expect(stopAck.plainText.contains("n=1"))

        let stopPres = try #require(model.responseTimes.first { $0.label == ResponseTiming.Metric.stopPresentation.label })
        #expect(stopPres.sampleCount == 0 && stopPres.missingCount == 1)
        #expect(stopPres.plainText == "No measurements · n=0 · missing=1")

        // Verify the view renders cleanly with live timing rows in both appearances.
        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: TelemetryDashboardView(model: model)
                .frame(width: 600, height: 820)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme))
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.frame = CGRect(x: 0, y: 0, width: 600, height: 820)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let image = try #require(rep.cgImage)
            #expect(image.width >= 600)
        }
    }
}
