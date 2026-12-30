#if DEBUG
import ApplicationServices
@testable import CanopyBrainClient
import CanopyOverlay
import CoreImage
import CoreVideo
import CryptoKit
import Foundation
import ScreenCaptureKit
import Testing
@testable import Canopy

/// The controller, capture stream, socket and Brain are the real ones. Only the pixels, the window
/// facts, the Accessibility reading and the model's answers are supplied. Nothing on screen is read.
@MainActor
@Suite("Continuous vision session", .serialized)
struct ContinuousVisionSessionTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    nonisolated private static let provider = "anthropic:claude-sonnet-5-6"
    nonisolated private static let livePlanner = "openai:gpt-6.1-terra"
    private static let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
    private static let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)

    enum Ending: String, CaseIterable, Sendable {
        case none, stop, screenSharingOff, picturesOff, picturesOffElsewhere, screenPermissionLost
    }

    /// One task whose window, pixels and permissions the test controls.
    @MainActor private final class Fixture {
        let domain = "ContinuousVisionSession." + UUID().uuidString
        let defaults: UserDefaults
        let target: DesktopTarget
        private final class Foreground {
            var target: DesktopTarget?
        }
        private let front = Foreground()
        private(set) var opened = [String]()
        let session: LiveSessionController
        let executor: DesktopActionExecutor
        let stream: WindowFrameStream
        let received: URL
        private let output: WindowStreamOutput
        private(set) var permitted = true
        private let folder: URL
        private(set) var surface: CGImage?
        /// Presses that got past every native check, in order.
        private(set) var pressed: [DesktopAction] = []
        var duringPress: () async -> Void = {}
        private(set) var pressReturned = false
        /// Runs when a signed action has arrived and the controller has not seen it yet.
        var beforeAction: (DesktopAction) async throws -> Void = { _ in }
        private(set) var problem: (any Error)?
        /// Digests of the pictures the stream published, in order.
        private(set) var shown: [String] = []

        init(url: URL, token: String, received: URL, reservations: Bool, live: Bool, textOnly: Bool) async throws {
            self.received = received
            folder = received.deletingLastPathComponent()
            defaults = try #require(UserDefaults(suiteName: domain))
            let pid = pid_t.max
            let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                    window: AXUIElementCreateApplication(pid)))
            self.target = target
            let broker = try ExecutionBroker(directory: folder.appending(path: "broker"))
            front.target = target
            session = LiveSessionController(defaults: defaults, foreground: { [front] in front.target },
                                            conversations: ConversationStore(inMemory: true), isolatedWriter: broker)
            let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)

            let gate = LiveExecutionAuthority(mode: .drive)
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            let connection = BrainConnection(url: url, ownerToken: token, authority: gate)
            // Limited Drive. General Drive needs the real input monitor.
            try await connection.connect(mode: .drive, driveConsent: true, reportTaskStarts: true,
                                         screenAuthorized: true, localOnly: false, integrationMode: .canopyUsesPlanner,
                                         trackReservations: reservations || live, liveView: live, historyControls: true)
            executor = DesktopActionExecutor(ownerToken: token, authority: gate)
            executor.syntheticWindow = .init(target: target, scope: scope, observation: DesktopObservation(
                bundleID: target.bundle, elements: [
                    AXElementSnapshot(ref: 1, role: "AXButton", label: "Show Sidebar", frame: [1, 2, 30, 40])],
                scopeID: UUID(), scanStatus: AXScanStatus.complete.rawValue))

            session.recordConnectedProviders([live ? livePlanner : provider])
            let company = live ? "OpenAI" : "Anthropic"
            if textOnly {
                try #require(session.preferences.update { $0.providerChain = provider })
                try #require(session.preferences.update { $0.localOnly = false })
                var settings = SettingsContent(version: "Test", shortcuts: [], shortcut: nil,
                                               language: .india, whisperSize: "", keyCompanies: [company])
                settings.localOnly = session.plannerLocalOnly
                settings.readSharing(session.sharingChoices, planners: [company])
                var edited = settings
                edited.shareText.insert(company)
                try #require(edited.saveSharing(changedFrom: settings, session: session) == nil)
            } else {
                for kind in SharingKind.allCases { session.setSharing(kind, company: company, enabled: true) }
            }
            session.activeMode = .drive
            let consented = session.preferences.update { $0.driveConsent = true }
            try #require(consented)
            guard case .accepted(let grant) = try broker.admit(caller: "test", request: "1", body: "goal") else {
                throw ExecutionBroker.Failure.unavailable
            }
            executor.isolatedBroker = broker
            session.grant = grant
            session.connection = connection
            session.authority = gate
            session.executor = executor
            session.continuousVision = await connection.supportsContinuousVision
            try #require(session.continuousVision)
            let watching = await connection.supportsLiveView
            try #require(watching == live)
            session.liveViewUse = LiveViewUse(launched: live, connected: watching)
            session.beginSharingForTask()
            try #require(session.picturesAllowed == !textOnly)

            var permission: () -> Bool = { true }
            stream = session.makeWindowStream(for: target, windows: WindowFacts(
                permitted: { permission() },
                focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
                listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                            kCGWindowNumber as String: $0, kCGWindowName as String: "Export"]] },
                find: { _ in
                    guard textOnly else { Issue.record("Unexpected window lookup"); return nil }
                    return (scope.windowID, scope.display)
                }))
            session.windowStream = stream
            session.screenCaptureEnabled = true
            let pinned = try #require(stream.pin(scope))
            output = stream.makeOutput(for: pinned)
            stream.deliver(from: output, scope: pinned)
            permission = { [weak self] in self?.permitted ?? false }
            stream.syntheticStill = { [weak self] in self?.surface }
            executor.syntheticWindow?.openApp = { [weak self] bundle in
                guard let self else { return .refused("Fixture ended") }
                opened.append(bundle)
                front.target = DesktopTarget(pid: pid - 1, bundle: bundle, window: AXUIElementCreateApplication(pid - 1))
                return .success("Verified synthetic application")
            }
            executor.syntheticWindow?.press = { [weak self] action in
                // A failed expectation can release the held press as the fixture
                // tears down. Keep its owner alive until this callback returns.
                guard let self else { return .refused("Fixture ended") }
                pressed.append(action)
                await duringPress()
                pressReturned = true
                return .success("Synthetic press")
            }
        }

        /// Start the task the way the app does: observe, ask, then follow the Brain's events.
        func start(inspectionOnly: Bool = false, goal: String? = nil) async throws {
            let connection = try #require(session.connection)
            if let goal {
                try #require(session.beginTurn(goal: goal, target: target, mode: .drive))
                session.beginHandoffProgress(goal: goal, mode: .drive)
            }
            try await show(20)
            session.isRunning = true
            try await session.observeTarget(on: connection, target: target)
            #expect(session.visionPump == nil)
            try await connection.sendTextRequest(goal ?? "Press Show Sidebar when the export has finished")
            let events = await connection.eventStream(onHistory: { [weak session] notice in
                if session?.connection === connection { session?.receiveHistoryCheck(notice) }
            }, immediate: { [weak session] event in
                await session?.receiveDuringAction(event, on: connection)
            })
            session.eventLoopTask = Task { [weak self, weak session] in
                for await event in events {
                    if case .execute(let action) = event {
                        do { try await self?.beforeAction(action) } catch { self?.problem = error }
                    }
                    guard let session, session.connection === connection, !Task.isCancelled else { break }
                    await session.handleServerEvent(event)
                }
            }
            if inspectionOnly { return }
            try await until("the task starts") { self.session.taskStarted }
            // A press takes over the picture, and a scripted one can begin before this look.
            #expect(session.visionPump?.isActive == true || session.nativeActionPending)
        }

        /// A changed window reaches the production output, encoder and cache.
        func show(_ level: UInt8, streamCallback: Bool = true, quarterOnly: Bool = false,
                  hostTimestamp: Double? = nil) async throws {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            var opaque = UInt32(0xff00_0000) | UInt32(level) * 0x01_0101
            memset_pattern4(try #require(CVPixelBufferGetBaseAddress(buffer)), &opaque, CVPixelBufferGetDataSize(buffer))
            if quarterOnly {
                var baseline: UInt32 = 0xff14_1414
                let changedBytes = CVPixelBufferGetBytesPerRow(buffer) * 12
                let start = try #require(CVPixelBufferGetBaseAddress(buffer)).advanced(by: changedBytes)
                memset_pattern4(start, &baseline, CVPixelBufferGetDataSize(buffer) - changedBytes)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            surface = CIContext().createCGImage(CIImage(cvPixelBuffer: buffer), from: CGRect(x: 0, y: 0, width: 64, height: 48))
            guard streamCallback else { return }
            let previous = stream.latest()?.seq
            output.receive(status: .complete, pixels: buffer, age: 0, now: Date().timeIntervalSince1970,
                           hostTimestamp: hostTimestamp)
            guard stream.isStreaming else { return }
            try await until("the picture is published") {
                self.stream.latest().map { $0.seq != previous } == true || !self.stream.isStreaming
            }
            guard let frame = stream.latest() else { return }
            let digest = Self.digest(frame.jpeg)
            try #require(!shown.contains(digest), "Each picture must look different")
            shown.append(digest)
        }

        func withdraw(_ ending: Ending) throws {
            switch ending {
            case .none: break
            case .stop: session.emergencyStop()
            case .screenSharingOff: session.setScreenCaptureEnabled(false)
            case .picturesOff: session.setSharing(.pictures, company: "Anthropic", enabled: false)
            case .picturesOffElsewhere:
                let saved = Preferences(defaults: defaults).update { $0.sharing?.set(.pictures, .anthropic, false) }
                try #require(saved)
            case .screenPermissionLost: permitted = false
            }
        }

        struct Entry: Decodable {
            var type: String?, base: UInt32?, picture: String?, model: [String]?
            var seq: UInt32?
            var ok: Bool?, command: String?
            var screenAuthorized: Bool?, windowShared: Bool?, grants: [String: [String: Bool]]?
            /// What the hosted conversation was asked, and how many pictures it could see.
            var said: String?, saw: Int?
        }

        /// What the Brain's socket and model were given, in order.
        func log() throws -> [Entry] {
            try String(contentsOf: received, encoding: .utf8).split(separator: "\n")
                .map { try JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
        }
        func pictures() throws -> [String] { try log().compactMap(\.picture) }

        func until(_ what: String, _ done: () throws -> Bool) async throws {
            for _ in 0..<1000 {
                if try done() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(try done(), "Timed out waiting until \(what). \(session.statusLine)")
        }

        func end() async {
            if let problem { Issue.record(problem) }
            let connection = session.connection
            session.emergencyStop()
            await connection?.stopAndDisconnect()
            defaults.removePersistentDomain(forName: domain)
        }

        private static func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    @Test(.enabled(if: python != nil))
    func verifiedWindowWithOnlyTextEnabledSendsNoPictures() async throws {
        try await withFixture(textOnly: true) { f in
            let session = f.session
            let connection = try #require(session.connection)
            try #require(session.textAllowed && !session.picturesAllowed)
            session.isRunning = true
            session.taskStarted = true
            try await session.observeTarget(on: connection, target: f.target)
            try await f.until("the verified text observation reaches the local brain") {
                try f.log().contains { $0.type == "ax.elements" }
            }
            let entry = try #require(try f.log().first { $0.type == "ax.elements" })
            #expect(entry.screenAuthorized == true && entry.windowShared == true)
            #expect(entry.grants == ["anthropic": ["text": true]])
            #expect(try f.pictures().isEmpty)
            #expect(session.windowSharingStatus == "Text only")
            f.stream.pause()
            #expect(session.windowSharingStatus == "Paused")
            session.stopTask()
            #expect(session.windowSharingStatus == "Off")
        }
    }

    @Test(.enabled(if: python != nil), arguments: [
        "local", "provider", "window", "staged", "retired", "sensitive", "held", "revoked", "withdrawn", "stop", "picture", "skipCapture"
    ])
    func settingsReflectOnlyTheCurrentSharedObservation(_ change: String) async throws {
        try await withFixture { f in
            let session = f.session
            let connection = try #require(session.connection)
            try #require(session.preferences.update { $0.providerChain = Self.provider })
            try #require(session.preferences.update { $0.localOnly = false })
            if change == "picture" {
                try await f.show(20)
            } else if change != "skipCapture" {
                session.endSharing()
            }
            session.isRunning = true
            session.taskStarted = true
            #expect(session.windowSharingStatus == "Off")
            try await session.observeTarget(on: connection, target: f.target, capture: change != "skipCapture")
            if change == "picture" {
                #expect(session.windowSharingStatus == "On")
                f.executor.holdCapture()
                #expect(session.windowSharingStatus == "Paused")
                return
            }
            #expect(session.screenCaptureEnabled == (change == "skipCapture"))
            #expect(session.windowSharingStatus == "Control names only")
            if change == "skipCapture" { return }
            switch change {
            case "local": try #require(session.preferences.update { $0.localOnly = true })
            case "provider": session.recordConnectedProviders(["anthropic:replacement"])
            case "window":
                session.boundTarget = try #require(DesktopTarget(pid: f.target.pid, bundle: f.target.bundle,
                    window: AXUIElementCreateApplication(f.target.pid - 1)))
            case "staged": _ = session.sharingForBrain(includePictures: false)
            case "retired": session.retireTurnObservation()
            case "sensitive":
                let scope = try #require(f.executor.syntheticWindow?.scope)
                f.executor.bindObservationScope(scope, hasSecureControl: true)
            case "held": f.executor.holdCapture()
            case "revoked": f.executor.revokeCaptureScope()
            case "withdrawn": session.setSharing(.text, company: "Anthropic", enabled: false)
            default: session.stopTask()
            }
            let off = ["local", "withdrawn", "stop"].contains(change)
            #expect(session.windowSharingStatus == (off ? "Off" : "Paused"))
            if change == "stop" { #expect(!session.taskStarted && !session.isRunning) }
        }
    }

    @Test(.enabled(if: python != nil), arguments: ["open", "differentGoal", "scroll", "stop", "consent", "expired", "noGrant"])
    func truncatedWindowOnlyAllowsExplicitStandaloneOpen(_ mode: String) async throws {
        let command = mode == "scroll" ? "scroll down" : "open Notes"
        try await withFixture(replies: [command]) { f in
            let complete = try #require(f.executor.syntheticWindow?.observation)
            f.executor.syntheticWindow?.observation = DesktopObservation(
                bundleID: complete.bundleID, elements: complete.elements, scopeID: complete.scopeID, scanStatus: "truncated")
            var commands = [DesktopAction]()
            f.beforeAction = { [unowned f] action in
                commands.append(action)
                #expect(f.session.inspectionOnly != nil && f.executor.visualScopeID == nil)
                if mode == "open" {
                    #expect(f.session.activeRequest == "open Notes")
                    #expect(f.session.lastGoalText == "open Notes")
                    #expect(action.args.target?.lowercased() == "notes")
                    #expect(f.executor.standaloneOpenBundle(action, request: f.session.activeRequest) == "com.apple.Notes",
                            "arguments \(action.args), frame \(String(describing: action.permit?.frameSeq))")
                }
                switch mode {
                case "stop": try f.withdraw(.stop)
                case "consent": try f.withdraw(.screenPermissionLost)
                case "expired": try await Task.sleep(for: .milliseconds(1650))
                case "noGrant": f.session.grant = nil
                default: break
                }
            }
            try await f.start(inspectionOnly: true, goal: mode == "differentGoal" ? "Show the sidebar" : command)
            try await f.until("standalone activation or refusal") {
                try !f.session.isRunning || f.log().contains { $0.type == "action.result" }
            }
            try #require(commands.count == 1)
            #expect(commands[0].kind == (mode == "scroll" ? "scroll" : "open"))
            #expect(f.pressed.isEmpty)
            #expect(f.opened == (mode == "open" ? ["com.apple.Notes"] : []), "\(f.session.statusLine)")
            #expect(try f.pictures().count == 1)
            if mode == "open" {
                let entries = try f.log()
                #expect(entries.filter { $0.type == "action.result" }.map(\.ok) == [true])
                #expect(entries.last { $0.type == "ax.elements" }?.command == commands[0].id)
                #expect(f.session.windowStream == nil && f.executor.scopeRevoked)
            } else if mode == "scroll" || mode == "differentGoal" || mode == "expired" {
                #expect(f.session.statusLine.contains("already happened before repeating"))
            }
        }
    }

    @Test(.enabled(if: python != nil), arguments: ["complete", "truncated", "changedScope", "covered", "denied", "coveredAfterReview"])
    func inspectionRequiresNewCommandAndFreshTarget(_ mode: String) async throws {
        try await withFixture(replies: ["ax_press #1", "ax_press #1"]) { f in
            let complete = try #require(f.executor.syntheticWindow?.observation)
            f.executor.syntheticWindow?.observation = DesktopObservation(
                bundleID: complete.bundleID, elements: complete.elements, scopeID: complete.scopeID, scanStatus: "truncated")
            var commands = [DesktopAction]()
            var hits = [Int]()
            var reviewed = [String]()
            f.executor.syntheticWindow?.reviewPress = { action in
                reviewed.append(action.id)
                return mode != "denied"
            }
            f.executor.syntheticWindow?.hitTest = { ref, _ in
                hits.append(ref)
                return mode != "covered" && (mode != "coveredAfterReview" || reviewed.isEmpty)
            }
            f.beforeAction = { [unowned f] action in
                commands.append(action)
                if commands.count == 1 {
                    #expect(f.executor.visualScopeID == nil && f.session.frameProbe == nil)
                    #expect(f.pressed.isEmpty)
                    if mode == "changedScope" {
                        f.executor.syntheticWindow?.observation = DesktopObservation(
                            bundleID: complete.bundleID, elements: complete.elements, scopeID: UUID())
                    } else if mode != "truncated" {
                        f.executor.syntheticWindow?.observation = complete
                    }
                }
            }
            try await f.start(inspectionOnly: true)
            try await f.until("one verified replacement or an explicit handoff") {
                try !f.session.isRunning || f.log().filter { $0.type == "action.result" }.count == 2
            }
            let results = try f.log().filter { $0.type == "action.result" }
            if mode == "complete" {
                try #require(commands.count == 2)
                #expect(commands[0].id != commands[1].id)
                #expect(try #require(commands[1].permit?.frameSeq) > #require(commands[0].permit?.frameSeq))
                #expect(results.map(\.ok) == [false, true])
                #expect(f.pressed.map(\.id) == [commands[1].id])
                #expect(reviewed == [commands[1].id])
                #expect(hits == [1, 1])
                #expect(f.session.isRunning)
            } else if mode == "denied" || mode == "coveredAfterReview" {
                try #require(commands.count == 2)
                #expect(reviewed == [commands[1].id])
                #expect(f.pressed.isEmpty)
                #expect(results.map(\.ok) == [false, false])
            } else {
                #expect(reviewed.isEmpty)
                let message = mode == "covered" ? "finish this step yourself" : "already happened before repeating"
                #expect(!f.session.isRunning && f.session.statusLine.contains(message))
                #expect(commands.count == (mode == "covered" ? 2 : 1))
                #expect(hits == (mode == "covered" ? [1] : []))
                #expect(f.pressed.isEmpty)
                #expect(f.session.frameProbe == nil && f.executor.visualScopeID == nil)
            }
        }
    }

    @Test(.enabled(if: python != nil))
    func repeatedSkewHandsOffWithoutActing() async throws {
        try await withFixture { f in
            let connection = try #require(f.session.connection)
            try await f.show(20)
            f.session.isRunning = true
            try await Task.sleep(for: .milliseconds(950))
            try await f.session.observeTarget(on: connection, target: f.target)
            let recovery = try #require(f.session.inspectionOnly)
            let newer = try #require(try await f.stream.frame(since: Date().timeIntervalSince1970))
            #expect(newer.seq > recovery.sequence)
            try await Task.sleep(for: .milliseconds(950))
            await #expect(throws: CancellationError.self) {
                try await f.session.observeTarget(on: connection, target: f.target, recovering: recovery)
            }
            #expect(f.session.statusLine.contains("finish this step yourself"))
            #expect(try f.pictures().count == 1)
            #expect(f.session.frameProbe == nil && f.executor.visualScopeID == nil && f.pressed.isEmpty)
        }
    }

    @Test(.enabled(if: python != nil), arguments: [false, true])
    func expiredPictureUsesOnlyFreshFallbackOrHandsOff(replacement: Bool) async throws {
        try await withFixture { f in
            let connection = try #require(f.session.connection)
            try await f.show(20)
            let initial = try #require(f.stream.latest())
            if !replacement { f.stream.syntheticStill = { nil } }
            try await Task.sleep(for: .milliseconds(1650))
            f.session.isRunning = true
            if replacement {
                try await f.session.observeTarget(on: connection, target: f.target)
                try await f.until("the replacement reaches the receiver") { try f.pictures().count == 1 }
                let seq = try #require(f.session.frameProbe?.sequence)
                #expect(seq > initial.seq)
                #expect(try f.log().filter { $0.picture != nil }.compactMap(\.seq) == [seq])
                #expect(f.stream.hasFreshLocalPair)
            } else {
                await #expect(throws: CancellationError.self) {
                    try await f.session.observeTarget(on: connection, target: f.target)
                }
                #expect(f.session.statusLine.contains("finish this step yourself"))
                #expect(f.session.frameProbe == nil && f.executor.visualScopeID == nil)
                #expect(try f.pictures().isEmpty)
            }
            #expect(f.pressed.isEmpty)
        }
    }

    @Test(.enabled(if: python != nil), arguments: ["truncated", "ambiguous", "skew"])
    func advisoryPictureSurvivesConnectedSendAndRequiresFreshRead(_ mode: String) async throws {
        try await withFixture { f in
            let connection = try #require(f.session.connection)
            let complete = try #require(f.executor.syntheticWindow?.observation)
            try await f.show(20)
            if mode == "skew" {
                try await Task.sleep(for: .milliseconds(1050))
            } else {
                f.executor.syntheticWindow?.observation = DesktopObservation(
                    bundleID: complete.bundleID, elements: complete.elements, scopeID: complete.scopeID, scanStatus: mode)
            }
            f.session.isRunning = true
            try await f.session.observeTarget(on: connection, target: f.target)
            try await f.until("the advisory picture arrives") { try f.pictures().count == 1 }
            #expect(f.session.isRunning && f.stream.isStreaming)
            #expect(f.session.windowStream === f.stream)
            #expect(f.session.authority?.isActive == true)
            #expect(f.session.frameProbe == nil)
            #expect(f.executor.visualScopeID == nil)
            #expect(f.executor.captureScope() == nil)
            #expect(f.session.selectedLocalFrameCount == 0)
            f.executor.syntheticWindow?.observation = complete
            let fresh = try #require(try await f.stream.frame(since: Date().timeIntervalSince1970))
            try await f.session.observeTarget(on: connection, target: f.target)
            #expect(f.executor.visualScopeID == complete.scopeID)
            #expect(f.session.frameProbe?.sequence == fresh.seq)
            #expect(f.stream.hasFreshLocalPair)
            #expect(f.pressed.isEmpty)
        }
    }

    @Test(.enabled(if: python != nil), arguments: ["stable", "full", "quarter", "confirmed", "intervening",
        "ownNotice", "o1Late", "naturalLate", "confirmedLate", "o1OwnConfirmedLate"])
    func postActionChangeDeliversVerificationWithoutReusingStaleInput(_ mode: String) async throws {
        let followUp = ["full", "confirmed", "intervening",
                        "ownNotice", "o1Late", "naturalLate", "confirmedLate", "o1OwnConfirmedLate"].contains(mode)
        let ownNotice = mode == "ownNotice" || mode == "o1OwnConfirmedLate"
        let twoPicture = mode == "confirmedLate" || mode == "o1OwnConfirmedLate"
        let replies = followUp ? ["ax_press #1", "ax_press #2", "ax_press #2"] : ["ax_press #1"]
        try await withFixture(replies: replies) { f in
            let watch = PinnedWindowWatch(pinnedPID: f.target.pid, overlayPIDs: [], ownAction: { true })
            defer { watch.stop() }
            var interveningSequence: Int?
            var commands = [DesktopAction]()
            if followUp {
                let scan = try #require(f.executor.syntheticWindow?.observation)
                f.executor.syntheticWindow?.observation = DesktopObservation(bundleID: scan.bundleID,
                    elements: scan.elements + [AXElementSnapshot(ref: 2, role: "AXButton", label: "Continue",
                        frame: [51, 2, 30, 40])], scopeID: scan.scopeID)
                f.beforeAction = { [unowned f] action in
                    commands.append(action)
                    if commands.count == 2 {
                        #expect(f.session.inspectionOnly != nil && f.session.frameProbe == nil)
                        if ownNotice { #expect(f.stream.hasPendingLocalNotice) }
                        if mode == "intervening" || mode.hasSuffix("Late") {
                            if mode == "intervening" {
                                try await f.show(100)
                            } else {
                                // Control for the forced AX read. Elapsed time alone
                                // should not settle a pending advisory observation.
                                if !twoPicture { try await Task.sleep(for: .milliseconds(420)) }
                                let captured = LocalWindowObservation.now
                                if mode == "o1Late" {
                                    let read = f.stream.beginLocalAXRead()
                                    f.stream.discardLocalAXRead(read)
                                } else if twoPicture {
                                    try await f.show(200, quarterOnly: true, hostTimestamp: captured)
                                    try #require(f.stream.latest().map { Int($0.seq) } != action.permit?.frameSeq)
                                }
                                let prior = try #require(f.stream.latest()?.seq)
                                try await f.show(110, hostTimestamp: captured.nextUp)
                                let tracked = f.stream.localObservationFreshness.frameIdentity?.frameSeq
                                #expect(tracked == (mode == "naturalLate" ? f.stream.latest()?.seq : prior))
                            }
                            let sequence = try #require(f.stream.latest()?.seq)
                            interveningSequence = Int(sequence)
                            let advisory = try #require(action.permit?.frameSeq)
                            #expect(Int(sequence) > advisory)
                        }
                        #expect(f.executor.visualScopeID == nil && f.pressed.count == 1)
                    }
                    if commands.count == 3 {
                        if let interveningSequence {
                            #expect(try #require(action.permit?.frameSeq) > interveningSequence)
                        }
                        #expect(f.stream.hasFreshLocalPair && f.pressed.count == 1)
                        #expect(f.session.frameProbe.map { Int($0.sequence) } == action.permit?.frameSeq)
                    }
                }
            }
            f.duringPress = { [unowned f] in
                guard f.pressed.count == 1 else { return }
                do {
                    if ownNotice {
                        f.stream.localPinnedWatch = watch
                        watch.endSettlingForTesting()
                        watch.note(.layout, sourcePID: f.target.pid)
                    }
                    try await f.show(mode == "stable" ? 20 : 200, streamCallback: false, quarterOnly: mode == "quarter")
                    if ownNotice {
                        _ = try #require(try await f.stream.frame(since: Date().timeIntervalSince1970))
                        watch.rearm()
                    }
                    if mode == "confirmed" {
                        for _ in 0..<2 {
                            _ = try #require(try await f.stream.frame(since: Date().timeIntervalSince1970))
                        }
                    }
                } catch { Issue.record(error) }
            }
            try await f.start()
            try await f.until("the changed window and action result arrive") {
                try f.log().filter { $0.type == "action.result" }.count == (followUp ? 3 : 1) || !f.session.isRunning
            }
            if followUp {
                let results = try f.log().filter { $0.type == "action.result" }
                #expect(f.session.isRunning && f.stream.isStreaming, "\(f.session.statusLine)")
                #expect(results.map(\.ok) == [true, false, true])
                try #require(commands.count == 3)
                #expect(f.pressed.map(\.id) == [commands[0].id, commands[2].id])
                #expect(commands[1].id != commands[2].id)
                #expect(try #require(commands[2].permit?.frameSeq) > #require(commands[1].permit?.frameSeq))
                #expect(try f.pictures().count == 4)
                return
            }
            let command = try #require(f.pressed.first?.id)
            let wire = try f.log()
            #expect(wire.filter { $0.type == "ax.elements" }.last?.command == command)
            #expect(wire.first { $0.type == "action.result" && $0.command == command }?.ok == true)
            #expect(try f.pictures().count == 2)
            #expect(f.session.isRunning && f.stream.isStreaming && f.session.authority?.isActive == true)
            #expect(f.pressed.count == 1)
            if mode == "stable" {
                #expect(f.session.frameProbe != nil && f.executor.visualScopeID != nil)
                #expect(f.stream.hasFreshLocalPair)
                return
            }
            #expect(f.session.lastLocalObservationRejection == .staleGeneration)
            #expect(f.session.selectedLocalFrameCount == 1 && f.session.latestSelectedLocalFrame == nil)
            #expect(f.session.frameProbe == nil && f.executor.visualScopeID == nil)
            #expect(f.executor.captureScope() == nil)
        }
    }

    @Test(.enabled(if: python != nil), arguments: ["fresh", "confirmed", "afterConfirmation", "unavailable", "stop"])
    func latePreSettlePictureRequiresNewCapture(_ mode: String) async throws {
        try await withFixture { f in
            let connection = try #require(f.session.connection)
            let events = await connection.eventStream()
            let receiver = Task { @MainActor in
                for await event in events {
                    if case .visionFrame = event { await f.session.handleServerEvent(event) }
                }
            }
            defer { receiver.cancel() }
            try await f.show(20)
            f.session.isRunning = true
            try await f.session.observeTarget(on: connection, target: f.target)
            let base = try #require(f.session.frameProbe?.sequence)
            try await f.show(140)
            let pending = try #require(f.stream.latest())
            let twoFrames = mode == "confirmed" || mode == "afterConfirmation"
            if !twoFrames { try await Task.sleep(for: .milliseconds(420)) }
            // Capture both pictures before confirmation advances the evidence floor.
            // Deliver the later one only after confirmation.
            let captured = LocalWindowObservation.now
            if twoFrames {
                try await f.show(140, quarterOnly: true, hostTimestamp: captured)
                try #require(f.stream.latest()?.seq != pending.seq)
            } else {
                try #require(f.executor.canReplaceVisualFrame(with: pending, stream: f.stream))
            }
            let prior = try #require(f.stream.latest()?.seq)
            if mode == "afterConfirmation" {
                try await f.show(230, hostTimestamp: LocalWindowObservation.now)
                let current = try #require(f.stream.latest())
                #expect(current.seq > prior)
                #expect(f.stream.localObservationFreshness.frameIdentity?.frameSeq == current.seq)
                #expect(!f.stream.takePreSettleRecovery(current))
                return
            }
            try await f.show(230, hostTimestamp: captured.nextUp)
            let rejected = try #require(f.stream.latest())
            try #require(f.stream.localObservationFreshness.frameIdentity?.frameSeq == prior)
            var requests = 0
            f.stream.syntheticStill = { [unowned f] in
                requests += 1
                if mode == "stop" { f.session.emergencyStop() }
                return mode == "unavailable" ? nil : f.surface
            }
            f.session.taskStarted = true
            f.session.startContinuousVision(on: connection)
            let pump = try #require(f.session.visionPump)
            defer { pump.stop() }
            pump.noteActionCompleted()
            try await f.until("first offer resolves") {
                pump.acceptedCount > 0 || pump.unchangedCount > 0 || !pump.isActive
            }
            #expect(requests == 1)
            let wire = try f.log().filter { $0.picture != nil }.compactMap(\.seq)
            if mode == "fresh" || mode == "confirmed" {
                let fresh = try #require(f.session.frameProbe?.sequence)
                #expect(fresh > rejected.seq)
                #expect(wire == [base, fresh])
                #expect(pump.acceptedCount == 1 && pump.sentCount == 1)
            } else {
                #expect(wire == [base])
                #expect(pump.acceptedCount == 0 && pump.sentCount == 0)
            }
            #expect(f.pressed.isEmpty)
        }
    }

    @Test(.enabled(if: python != nil), arguments: ["rate_limited", "action_pending"], [false, true])
    func freshSuccessorAfterSkewedRetry(_ reason: String, changed: Bool) async throws {
        try await withFixture(refuseOnce: reason) { f in
            let connection = try #require(f.session.connection)
            let events = await connection.eventStream()
            let receiver = Task { @MainActor in
                for await event in events {
                    if case .visionFrame = event { await f.session.handleServerEvent(event) }
                }
            }
            defer { receiver.cancel() }
            try await f.show(20)
            f.session.isRunning = true
            try await f.session.observeTarget(on: connection, target: f.target)
            let base = try #require(f.session.frameProbe?.sequence)
            f.session.taskStarted = true
            f.session.startContinuousVision(on: connection)
            let pump = try #require(f.session.visionPump)
            defer { pump.stop() }

            // Confirm the change, then pair a fresh still just before the first offer.
            try await f.show(140)
            let changedFrame = try #require(f.stream.latest())
            try await Task.sleep(for: .milliseconds(475))
            try #require(f.executor.canReplaceVisualFrame(with: changedFrame, stream: f.stream))
            try await Task.sleep(for: .milliseconds(385))
            let refused = try #require(try await f.stream.frame(since: changedFrame.timestamp.nextUp))
            pump.noteActionCompleted()
            try await f.until("the retry exceeds AX skew") {
                pump.backpressureCount == 1 && pump.unchangedCount > 0
                    && f.stream.localObservationFreshness.status == .crossModalSkewExceeded
            }
            #expect(pump.isActive && pump.sentCount == 1 && pump.acceptedCount == 0)
            #expect(f.session.frameProbe?.sequence == base)
            if changed { try await f.show(230, streamCallback: false) }
            let fresh = try #require(try await f.stream.frame(since: Date().timeIntervalSince1970))
            #expect((fresh.sample != refused.sample) == changed)
            try await f.until("the successor binds") { pump.acceptedCount == 1 }
            #expect(f.session.frameProbe?.sequence == fresh.seq)
            if !changed { #expect(f.session.latestSelectedLocalFrame?.frameSeq == fresh.seq) }
            try await Task.sleep(for: .milliseconds(850))
            let wire = try f.log()
            #expect(wire.filter { $0.picture != nil }.compactMap(\.seq) == [base, refused.seq, fresh.seq])
            #expect(wire.filter { $0.type == "media.frame.meta" }.compactMap(\.seq) == [refused.seq, fresh.seq])
            #expect(pump.isActive && pump.sentCount == 2 && pump.acceptedCount == 1)
            #expect(f.pressed.isEmpty)
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func theSessionFollowsTheWindowAndForwardsLaterPictures() async throws {
        try await withFixture { fixture in
            try await fixture.start()
            let session = fixture.session
            let pump = try #require(session.visionPump)
            let observation = session.observationGeneration
            var bound = try #require(session.frameProbe?.sequence)

            for (count, level) in [(2, UInt8(120)), (3, 230)] {
                // Past the pump's first look and its spacing, only a stream update can cause a send.
                try await Task.sleep(for: VisionFramePump.interval + .milliseconds(400))
                #expect(try fixture.pictures().count == count - 1)
                try await fixture.show(level)
                try await fixture.until("the Mac binds picture \(count)") { pump.acceptedCount == count - 1 }
                let now = try #require(session.frameProbe?.sequence)
                #expect(now > bound)
                let entry = try #require(try fixture.log().last { $0.type == "media.frame.meta" })
                #expect(entry.seq == now && entry.base == bound)
                bound = now
            }
            try await fixture.until("the model sees all three") {
                try fixture.log().contains { $0.model?.count == 3 }
            }

            #expect(try fixture.pictures() == fixture.shown)
            let log = try fixture.log()
            #expect(log.compactMap(\.model) == (1...3).map { Array(fixture.shown.prefix($0)) })
            // One observation covered all of them.
            #expect(log.filter { $0.type == "ax.elements" }.count == 1)
            #expect(!log.contains { $0.type == "ax.invalidated" })
            #expect(session.visionPump === pump && pump.isActive && session.observationGeneration == observation)
        }
    }

    /// A picture is already waiting for its turn when permission ends. `none` shows that it would have gone out.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)), arguments: Ending.allCases)
    func nothingIsSentOnceSharingEnds(_ ending: Ending) async throws {
        try await withFixture { fixture in
            try await fixture.start()
            let session = fixture.session
            let pump = try #require(session.visionPump)
            try await fixture.show(120)
            try await fixture.until("the first later picture is bound") { pump.acceptedCount == 1 }

            try await fixture.show(230)
            #expect(try fixture.pictures().count == 2)
            try fixture.withdraw(ending)
            if ending == .none {
                try await fixture.until("the waiting picture is sent") { pump.acceptedCount == 2 }
                #expect(try fixture.pictures() == fixture.shown)
                return
            }
            try await fixture.until("the session stops") { !session.isRunning }
            #expect(!pump.isActive && session.visionPump == nil && session.frameProbe == nil)
            #expect(!session.screenCaptureEnabled && session.windowStream == nil && !fixture.stream.isStreaming)
            try await fixture.show(60)
            try await Task.sleep(for: VisionFramePump.interval * 2)
            #expect(try fixture.pictures() == Array(fixture.shown.prefix(2)))
            #expect(try fixture.log().filter { $0.type == "media.frame.meta" }.count == 1)
            #expect(pump.acceptedCount == 1)
        }
    }

    /// Private content or different controls end the observation. The new picture stays on this Mac.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)), arguments: [true, false])
    func aWindowThatTurnsPrivateOrChangesControlsIsNotForwarded(_ sensitive: Bool) async throws {
        try await withFixture { fixture in
            try await fixture.start()
            let pump = try #require(fixture.session.visionPump)
            if sensitive {
                fixture.executor.syntheticWindow?.sensitive = true
            } else {
                fixture.executor.syntheticWindow?.observation = DesktopObservation(
                    bundleID: fixture.target.bundle, elements: [
                        AXElementSnapshot(ref: 1, role: "AXButton", label: "Delete", frame: [1, 2, 30, 40])],
                    scopeID: try #require(fixture.executor.visualScopeID), scanStatus: AXScanStatus.complete.rawValue)
            }
            try await fixture.show(120)
            try await fixture.until("the observation is retired") {
                try fixture.log().contains { $0.type == "ax.invalidated" }
            }
            #expect(!pump.isActive && fixture.session.visionPump == nil && fixture.session.frameProbe == nil)
            #expect(try fixture.pictures() == Array(fixture.shown.prefix(1)))
            #expect(try !fixture.log().contains { $0.type == "media.frame.meta" })
        }
    }

    /// The controller answers such a step without executing it.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func pointerStepsDecidedFromAReplacedPictureAreSuperseded() async throws {
        try await withFixture { fixture in
            try await fixture.start()
            let session = fixture.session
            let seen = Int(try #require(session.frameProbe?.sequence))
            func step(_ kind: String, frame: Int) throws -> DesktopAction {
                try JSONDecoder().decode(DesktopAction.self, from: Data("""
                {"cmd_id":"c1","kind":"\(kind)","args":{"canvas_op":"handwriting","x":5,"y":5,"dx":60,"dy":40,"value":"Hi"},
                 "permit":{"permit_id":"p","session_id":"s","cmd_id":"c1","target_app":"com.example.app",
                           "frame_seq":\(frame),"issued_at":0,"expires_at":0,"signature":""}}
                """.utf8))
            }
            let pointerSteps = ["canvas", "visual_act", "cross_drag"]
            for kind in pointerSteps { #expect(try !session.visualPlanSuperseded(step(kind, frame: seen))) }
            // Changed, but the pump may not send it yet.
            try await fixture.show(120)
            for kind in pointerSteps { #expect(try session.visualPlanSuperseded(step(kind, frame: seen))) }
            #expect(try !session.visualPlanSuperseded(step("canvas", frame: seen + 7)))
            #expect(try !session.visualPlanSuperseded(step("inspect", frame: seen)))
            // A correction is not a changed picture. Its own fence stops the step.
            session.beginLiveCorrection(on: try #require(session.connection))
            #expect(try !session.visualPlanSuperseded(step("canvas", frame: seen)))
            #expect(session.authority?.lastWriteTimestamp == nil)
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func aCorrectionEndsPicturesAndInk() async throws {
        try await withFixture { fixture in
            try await fixture.start()
            let session = fixture.session
            let pump = try #require(session.visionPump)
            @MainActor func mark() {
                session.annotationStore.add(ScreenAnnotation(id: "ink", kind: .pen, rect: CGRect(x: 0, y: 0, width: 9, height: 9),
                                                             strokes: [[.zero, CGPoint(x: 1, y: 1)]]))
            }
            mark()
            #expect(!session.annotationStore.items.isEmpty)
            try await fixture.show(120)
            try await fixture.until("the later picture is bound") { pump.acceptedCount == 1 }
            #expect(session.annotationStore.items.isEmpty, "Ink from the old picture stayed")
            let bound = session.frameProbe?.sequence

            // A reply that crosses the start of a correction binds nothing.
            session.correctionPhase = .draining
            try await fixture.show(230)
            try await fixture.until("the crossing picture is sent") { try fixture.pictures().count == 3 }
            try await Task.sleep(for: .milliseconds(300))
            #expect(pump.acceptedCount == 1 && session.frameProbe?.sequence == bound)
            session.correctionPhase = .idle

            mark()
            #expect(session.handleLiveCorrection("Pause", mode: .drive) == .handled)
            #expect(!pump.isActive && session.visionPump == nil && session.frameProbe == nil)
            #expect(session.windowStream == nil && !fixture.stream.isStreaming)
            #expect(session.annotationStore.items.isEmpty)
            try await fixture.until("the pause is confirmed") { session.correctionPhase != .draining }
            try await fixture.show(60)
            try await Task.sleep(for: VisionFramePump.interval * 2)
            #expect(try fixture.pictures() == Array(fixture.shown.prefix(3)))
            #expect(session.authority?.lastWriteTimestamp == nil)
        }
    }

    /// The window changes after the Brain signed a press and before the Mac handles it.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func aSupersededActionIsNotSentAndTheNextOneIs() async throws {
        try await withFixture(replies: ["ax_press #1", "ax_press #1"]) { fixture in
            var signed: [DesktopAction] = [], pumps: [VisionFramePump?] = []
            fixture.beforeAction = { action in
                #expect(fixture.pressed.isEmpty)
                signed.append(action)
                pumps.append(fixture.session.visionPump)
                #expect(action.permit?.frameSeq == fixture.session.frameProbe.map { Int($0.sequence) })
                if signed.count == 1 { try await fixture.show(120) }
            }
            try await fixture.start()
            try await fixture.until("both answers reach the Brain") {
                try fixture.log().filter { $0.type == "action.result" }.count == 2
            }
            try #require(signed.count == 2)
            let (stale, current) = (signed[0], signed[1])
            #expect(fixture.pressed.map(\.id) == [current.id] && stale.id != current.id)
            #expect(try #require(current.permit?.frameSeq) > #require(stale.permit?.frameSeq))

            let log = try fixture.log()
            let results = log.filter { $0.type == "action.result" }
            #expect(results.map(\.command) == [stale.id, current.id] && results.map(\.ok) == [false, true])
            // The second decision was made with the changed window as its current picture.
            #expect(log.compactMap(\.model).prefix(2) == [[fixture.shown[0]], fixture.shown])
            #expect(fixture.session.isRunning && fixture.session.authority?.hasUnresolvedWrite == false)
            // Delivery resumed on the new observation.
            #expect(pumps[1] !== pumps[0] && pumps[0]?.isActive == false && pumps[1] != nil)
        }
    }

    /// Delivering the retired action again must never reach the window, and ends the task.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func aRetiredActionCannotBeReplayed() async throws {
        try await withFixture(replies: ["ax_press #1"]) { fixture in
            var signed: DesktopAction?
            fixture.beforeAction = { action in
                signed = action
                try await fixture.show(120)
            }
            try await fixture.start()
            try await fixture.until("the retired action is answered") {
                try fixture.log().contains { $0.type == "action.result" }
            }
            try await fixture.until("the window is observed again") { fixture.session.visionPump != nil }
            let stale = try #require(signed)
            #expect(fixture.session.isRunning && fixture.pressed.isEmpty)
            await fixture.session.handleServerEvent(.execute(stale))
            #expect(fixture.session.statusLine.contains("Action does not match the shared frame"))
            #expect(fixture.pressed.isEmpty && !fixture.session.isRunning)
            #expect(fixture.session.authority == nil && fixture.session.frameProbe == nil)
        }
    }

    /// A press decided from a later picture runs once while that picture is still what the window shows.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func aCurrentActionFromALaterPictureRuns() async throws {
        try await withFixture(replies: ["hold", "ax_press #1"]) { fixture in
            try await fixture.start()
            let first = try #require(fixture.session.frameProbe?.sequence)
            try await fixture.show(120)
            try await fixture.until("the press is answered") {
                try fixture.log().contains { $0.type == "action.result" }
            }
            let action = try #require(fixture.pressed.first)
            #expect(fixture.pressed.count == 1 && action.kind == "ax_press")
            #expect(try #require(action.permit?.frameSeq) > Int(first))
            let log = try fixture.log()
            #expect(log.first { $0.type == "action.result" }?.ok == true)
            #expect(log.first { $0.type == "media.frame.meta" }?.seq.map(Int.init) == action.permit?.frameSeq)
            #expect(fixture.session.isRunning)
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func suspendedSyntheticPressCanFinishAfterFixtureTeardown() async throws {
        let (release, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        var pending: Task<DesktopResult, Never>?
        try await withFixture { fixture in
            let press = try #require(fixture.executor.syntheticWindow?.press)
            let wire = #"{"cmd_id":"held","kind":"ax_press","args":{},"element":1}"#
            let action = try JSONDecoder().decode(DesktopAction.self, from: Data(wire.utf8))
            fixture.duringPress = {
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            pending = Task { @MainActor in await press(action) }
            try await fixture.until("the synthetic press suspends") { fixture.pressed.count == 1 }
            #expect(!fixture.pressReturned)
        }
        signal.finish()
        let task = try #require(pending)
        let result = await task.value
        #expect(result.ok)
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func silentWindowChangesReachPlanningAndTheOutstandingPress() async throws {
        try await withFixture(replies: ["hold", "ax_press #1", "compare"]) { fixture in
            var release: CheckedContinuation<Void, Never>?
            defer { release?.resume() }
            fixture.duringPress = { await withCheckedContinuation { release = $0 } }
            try await fixture.start()
            // The first still is unchanged and must not trigger another request.
            try await fixture.until("the unchanged still is sampled") { fixture.stream.metrics.publishedCount >= 2 }
            #expect(try fixture.pictures().count == 1)
            try await fixture.show(120, streamCallback: false)
            try await fixture.until("the changed still drives the press") { release != nil }
            let gate = try #require(fixture.session.authority)
            try await fixture.show(230, streamCallback: false)
            try await fixture.until("action feedback pauses the writer") { gate.isRevoked }
            let log = try fixture.log()
            let pictures = log.compactMap(\.picture)
            try #require(pictures.count == 3)
            #expect(Set(pictures).count == 3)
            #expect(log.compactMap(\.model) == [[pictures[0]], Array(pictures.prefix(2)), Array(pictures.suffix(2))])
            #expect(!fixture.pressReturned && fixture.pressed.count == 1)
            #expect(!fixture.stream.isStreaming && fixture.session.visionPump == nil)
            release?.resume()
            release = nil
            try await fixture.until("the cancelled press unwinds") { fixture.pressReturned }
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func changedWindowStopsAnExecutingPressBeforeItsReceipt() async throws {
        try await withFixture(replies: ["hold", "ax_press #1", "compare"], reservations: true) { fixture in
            var release: CheckedContinuation<Void, Never>?
            defer { release?.resume() }
            fixture.duringPress = { await withCheckedContinuation { release = $0 } }
            try await fixture.start()
            try await fixture.show(120)
            try await fixture.until("the signed press is in progress") { release != nil }
            let gate = try #require(fixture.session.authority)
            let action = try #require(fixture.pressed.first)
            try await Task.sleep(for: VisionFramePump.interval)
            try await fixture.show(230)
            try await fixture.until("the socket revokes the writer") { gate.isRevoked }
            #expect(!fixture.pressReturned && fixture.pressed.count == 1)
            #expect(fixture.session.statusLine.contains("window changed during the action"))
            let log = try fixture.log()
            let update = try #require(log.last { $0.type == "media.frame.meta" })
            #expect(update.command == action.id && update.base.map(Int.init) == action.permit?.frameSeq)
            // Stop may close the stream before show() can copy its final digest. Compare the
            // exact signed and in-flight pictures recorded at the socket instead.
            let before = try #require(log.first { $0.seq == update.base && $0.picture != nil }?.picture)
            let after = try #require(log.first { $0.seq == update.seq && $0.picture != nil }?.picture)
            #expect(before != after && before == fixture.shown[1])
            #expect(log.compactMap(\.model).last == [before, after])
            #expect(!log.contains { $0.type == "action.result" })
            #expect(log.filter { $0.type == "budget.recorded" }.count >= 3)
            release?.resume()
            release = nil
            try await fixture.until("the cancelled press unwinds") { fixture.pressReturned }
            #expect(fixture.pressed.count == 1)
        }
    }

    /// The press is held open at the native boundary for the whole conversation.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func aLiveQuestionIsAnsweredWhileAPressIsStillExecuting() async throws {
        try await withFixture(replies: ["ax_press #1"], live: true) { fixture in
            var release: CheckedContinuation<Void, Never>?
            defer { release?.resume() }
            fixture.duringPress = { await withCheckedContinuation { release = $0 } }
            try await fixture.start()
            let session = fixture.session
            try await fixture.until("the press is in progress") { release != nil }
            let gate = try #require(session.authority)
            try await Task.sleep(for: VisionFramePump.interval)
            try await fixture.show(120)
            try await fixture.until("the changed window is sent") { try fixture.pictures().count == 2 }

            #expect(session.submitCommand("What is happening?", mode: .drive, notes: nil))
            try await fixture.until("the answer is shown") { session.taskView.liveAnswer?.finished == true }
            #expect(session.taskView.liveAnswer?.text == "It is exporting your file.")
            let asked = try #require(try fixture.log().first { $0.said != nil })
            #expect(asked.said == "What is happening?" && asked.saw == 2)
            // The answer neither finished, repeated nor stopped the action. Its cost was recorded meanwhile.
            #expect(!fixture.pressReturned && fixture.pressed.count == 1 && session.nativeActionPending)
            #expect(gate.isActive && session.isRunning && session.correctionPhase == .idle)
            #expect(try fixture.log().contains { $0.type == "budget.recorded" })
            #expect(try !fixture.log().contains { $0.type == "action.result" })

            // A correction is never answered. It pauses the task, as without a live view.
            #expect(session.submitCommand("Actually, use the second one", mode: .drive, notes: nil))
            #expect(session.correctionPhase == .draining && session.pendingCorrection == "Actually, use the second one")
            release?.resume()
            release = nil
            try await fixture.until("the press unwinds") { fixture.pressReturned }
            #expect(try fixture.log().compactMap(\.said) == ["What is happening?"])
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)), arguments: [true, false])
    func stoppingDropsAnAnswerThatHasNotArrived(_ byTurningItOff: Bool) async throws {
        try await withFixture(replies: ["ax_press #1"], live: true) { fixture in
            var release: CheckedContinuation<Void, Never>?
            defer { release?.resume() }
            fixture.duringPress = { await withCheckedContinuation { release = $0 } }
            try await fixture.start()
            let session = fixture.session
            try await fixture.until("the press is in progress") { release != nil }
            #expect(session.submitCommand("What happens next?", mode: .drive, notes: nil))
            try await fixture.until("the question arrives") { try fixture.log().contains { $0.said != nil } }
            let question = try #require(session.taskView.liveAnswer)
            #expect(!question.finished)
            let broker = try #require(session.localWriter)
            let grant = try #require(session.grant)
            let connection = try #require(session.connection)
            let gate = try #require(session.authority)
            try #require(gate.hasUnresolvedWrite)
            if byTurningItOff { session.setLiveView(false) } else { session.emergencyStop() }
            #expect(!session.isRunning && session.taskView.liveAnswer == nil)
            #expect(gate.isRevoked && session.authority == nil && session.visionPump == nil)
            #expect(!session.liveViewUse.connected && session.executor == nil)
            #expect(session.connection === connection && connection.isHistoryOnly)
            await #expect(throws: CancellationError.self) {
                try await connection.sendLiveQuestion("Still there?", id: UUID().uuidString)
            }
            await #expect(throws: CancellationError.self) {
                try await connection.sendScreenFrame(jpeg: Data(), seq: 99)
            }
            await #expect(throws: CancellationError.self) {
                try await connection.sendAudioPCM16(Data([0, 0]), seq: 99)
            }
            await #expect(throws: CancellationError.self) {
                try await connection.sendTextRequest("Continue")
            }
            try await fixture.until("the history notice follows the late reply") { session.historyCheck != nil }
            guard case .check(let token, _, let command) = session.historyCheck else {
                Issue.record("Missing press notice")
                return
            }
            #expect(command == fixture.pressed.first?.id)
            #expect(try fixture.log().contains { $0.type == "late.reply" && $0.command == question.id })
            #expect(!session.canCheckHistory(token, on: connection))
            #expect(session.taskView.liveAnswer == nil && fixture.pressed.count == 1)
            release?.resume()
            release = nil
            try await fixture.until("the press unwinds") { fixture.pressReturned }
            #expect(session.taskView.liveAnswer == nil && !gate.commitWrite())
            try await fixture.until("the matching receipt drains") { session.canCheckHistory(token, on: connection) }
            #expect(broker.hasBlockingReceipts)
            session.checkHistory(token, on: connection)
            try await fixture.until("the checked socket closes") { session.connection == nil }
            #expect(session.historyCheck == nil && !broker.hasBlockingReceipts)
            #expect(broker.unresolved.map(\.id) == [grant.id])
            #expect(fixture.pressed.count == 1 && session.taskView.liveAnswer == nil)
        }
    }

    private func withFixture(replies: [String] = [], reservations: Bool = false, live: Bool = false,
                             refuseOnce: String? = nil, textOnly: Bool = false,
                             _ body: (Fixture) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let received = folder.appending(path: "received")
        try Data().write(to: received)
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.currentDirectoryURL = folder
        server.environment = ["HOME": folder.path, "CANOPY_OWNER_TOKEN": token, "ANTHROPIC_API_KEY": "fixture",
                              "REPLIES": replies.joined(separator: "|"),
                              "PYTHONPATH": [root.appending(path: "brain/src"), root.appending(path: "brain/tests")]
                                  .map(\.path).joined(separator: ":")]
        if let refuseOnce { server.environment?["REFUSE_ONCE"] = refuseOnce }
        if live { server.environment?.merge(["LIVE": "1", "OPENAI_API_KEY": "fixture"]) { $1 } }
        server.arguments = ["-B", "-s", "-c", """
        import asyncio, base64, hashlib, json, os, signal, httpx, websockets
        signal.alarm(100)
        from canopy_brain.protocol import decode_media_frame
        from canopy_brain.providers import parse_provider_spec
        from canopy_brain.server import CanopyBrainServer

        if "REFUSE_ONCE" in os.environ:
            from canopy_brain.server import BrainSession
            ingest = BrainSession.ingest_later_frame
            def refuse_once(session, frame, meta):
                BrainSession.ingest_later_frame = ingest
                return session.vision.drop(os.environ["REFUSE_ONCE"])
            BrainSession.ingest_later_frame = refuse_once

        pictures = 0
        replies = [r for r in os.environ["REPLIES"].split("|") if r]
        def record(**entry):
            with open("received", "a") as output:
                output.write(json.dumps(entry) + "\\n")
        def digest(data):
            return hashlib.sha256(data).hexdigest()

        class Far:
            "The provider's end of the hosted conversation, from the Brain's own tests."
            accept, hosted_turns, verdict = True, [], staticmethod(lambda turn: "wait")
            refuse = staticmethod(lambda event: False)
            @staticmethod
            def reply(turn):
                said = live_tests.asked(turn)["user_message"]
                record(said=said, saw=len(live_tests.shown(turn)))
                return None if "next" in said else "It is exporting your file."
            async def dial(self, url, headers, max_size):
                return live_tests.Hosted(self, url, headers)

        async def openai_model(request):
            line = "wait"
            if "action_in_progress" not in request.content.decode():
                line = replies.pop(0) if replies else "wait 1500"
            events = [{"choices": [{"delta": {"content": line + "\\n"}}]}, {"choices": [{"delta": {}, "finish_reason": "stop"}]},
                      {"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 1}}]
            return httpx.Response(200, content="".join("data: " + json.dumps(e) + "\\n\\n" for e in events).encode() + b"data: [DONE]\\n\\n")

        async def model(request):
            parts = json.loads(request.content)["messages"][0]["content"]
            images = [digest(base64.b64decode(p["source"]["data"])) for p in parts if p["type"] == "image"]
            record(model=images)
            seen = pictures
            line = replies.pop(0) if replies else "hold"
            if line == "compare":
                line = "pause" if len(images) == 2 and images[0] != images[1] and "action_in_progress" in str(parts) else "wait"
            if line == "hold":
                line = "wait 1500"
                while pictures == seen:
                    await asyncio.sleep(0.01)
            events = [{"type": "content_block_delta", "delta": {"text": line + "\\n"}},
                      {"type": "message_delta", "delta": {"stop_reason": "end_turn"}}, {"type": "message_stop"}]
            return httpx.Response(200, content="".join("data: " + json.dumps(e) + "\\n\\n" for e in events).encode())

        class Recorded:
            def __init__(self, socket):
                self.socket = socket
            def __getattr__(self, name):
                return getattr(self.socket, name)
            question_id = None
            async def send(self, message):
                # Order the late answer before the history notice on the Brain socket.
                if self.question_id and isinstance(message, str):
                    event = json.loads(message)
                    if event["type"] == "history.check":
                        late = dict(event, type="realtime.reply",
                                    data=dict(id=self.question_id, text="Late", final=True, status="answered"))
                        await self.socket.send(json.dumps(late))
                        record(type="late.reply", command=self.question_id)
                        self.question_id = None
                await self.socket.send(message)
            def note(self, message):
                global pictures
                if isinstance(message, bytes):
                    frame = decode_media_frame(message)
                    record(seq=frame.seq, picture=digest(frame.payload))
                    pictures += 1
                else:
                    sent = json.loads(message)
                    if sent["type"] == "realtime.say":
                        self.question_id = sent["data"]["id"]
                    record(type=sent["type"], seq=sent["data"].get("seq"), base=sent["data"].get("base_seq"),
                           ok=sent["data"].get("ok"), command=sent["data"].get("cmd_id"),
                           screenAuthorized=sent["data"].get("screen_authorized"),
                           windowShared=sent["data"].get("window_shared"),
                           grants=sent["data"].get("sharing") if sent["type"] == "ax.elements" else None)
                return message
            async def recv(self, *args, **kwargs):
                return self.note(await self.socket.recv(*args, **kwargs))
            async def __aiter__(self):
                async for message in self.socket:
                    yield self.note(message)

        async def serve():
            global live_tests
            options = {}
            if os.environ.get("LIVE"):
                import test_live_view as live_tests
                options = {"live_provider": live_tests.LIVE_PROVIDER, "live_connector": Far().dial}
            brain = CanopyBrainServer(providers=[parse_provider_spec("\(live ? Self.livePlanner : Self.provider)")],
                                      owner_token=os.environ["CANOPY_OWNER_TOKEN"],
                                      transport=httpx.MockTransport(openai_model if options else model), **options)
            async with websockets.serve(lambda s: brain.handle_connection(Recorded(s)), "127.0.0.1", 0) as listener:
                with open("bound", "w") as output:
                    output.write(str(listener.sockets[0].getsockname()[1]))
                os.replace("bound", "port")
                await asyncio.Future()

        asyncio.run(serve())
        """]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let port = folder.appending(path: "port")
        for _ in 0..<600 where server.isRunning && !FileManager.default.fileExists(atPath: port.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let url = try #require(URL(string: "ws://127.0.0.1:\(String(contentsOf: port, encoding: .utf8))/v1/session"))
        let fixture = try await Fixture(url: url, token: token, received: received, reservations: reservations, live: live, textOnly: textOnly)
        do { try await body(fixture) } catch {
            await fixture.end()
            throw error
        }
        await fixture.end()
    }
}
#endif
