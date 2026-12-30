import CryptoKit
import Foundation
import os

public enum BrainIntegrationMode: String, Codable, Sendable, CaseIterable, Equatable {
    case canopyUsesPlanner = "canopy_uses_planner"
    case externalAgentUsesCanopy = "external_agent_uses_canopy"

    public var title: String {
        switch self {
        case .canopyUsesPlanner: "Canopy uses a planner"
        case .externalAgentUsesCanopy: "External agent uses Canopy"
        }
    }

    public var summary: String {
        switch self {
        case .canopyUsesPlanner:
            "Canopy calls your selected model or local server for typed proposals. Nested desktop/MCP tools are blocked."
        case .externalAgentUsesCanopy:
            "An external agent calls Canopy's scoped MCP tools. Canopy remains the sole native consent & execution boundary."
        }
    }
}

public struct BrainRouteHandshake: Sendable, Equatable {
    public let sessionID: String
    public let maxSpendUSD: Double?
    public let localOnly: Bool?
    public let integrationMode: String?
    public let routeDigest: String?
    public let providers: [String]
    public let checkerCompany: SharingCompany?
}

public enum BrainConnectionState: String, Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case stopped
}

public struct TaskStep: Decodable, Equatable, Sendable {
    public struct Placement: Decodable, Equatable, Sendable {
        public let app: String
        public let window: UInt32
        public let redirected: Bool
    }
    public let placement: Placement?
    public let request: String
    public let condition: String
    public let state: String?
    public let done: Bool
}

/// Decoded server-to-client events arriving over the Canopy Protocol v2 WebSocket.
public enum BrainServerEvent: Sendable, Equatable {
    case sessionCreated(sessionID: String)
    case statusUpdate(String)
    case assistantText(String)
    case assistantPartial(AssistantPartial)
    case instantReply(String)
    case drawElement(revision: UUID, ref: Int, kind: String)
    /// Handwriting or a freehand stroke anchored to an observed element.
    case drawInk(OverlayInk)
    case drawAnnotation(revision: UUID, id: String, kind: String, x: Double, y: Double, width: Double, height: Double, label: String?)
    case clearOverlay(revision: UUID?)
    case lesson(LessonEvent)
    case voiceObservation(requestID: String, admittedText: String?)
    case editReadbackAcknowledged(Data)
    case execute(DesktopAction)
    case referenceRequest(ReferenceRequest)
    case review(EditReview)
    case taskProgress(UUID, [TaskStep])
    case taskStarted(mode: BrainExecutionMode, target: String?)
    case appNotesBypassed
    case taskBlocked(Blocker, summary: String)
    case plannerResult(status: String, summary: String, motion: MotionReceipt? = nil)
    case taskUpdated(status: String, summary: String)
    case windowRestoreVerified(command: String, summary: String)
    case budgetReservation(UUID, committedUSD: Double?)
    case budgetUpdate(BudgetReport)
    indirect case terminalBudget(BudgetReport, result: BrainServerEvent)
    case privacyRedacted(count: Int)
    case liveState(String)
    case voiceReady(VoiceRoute), controlsReady(VoiceRoute), takeoverReady(VoiceRoute)
    case spokenTaskStop, spokenMicOff
    case voiceStopped(message: String)
    case voiceUnavailable(String)
    case voiceFeedback(String)
    case voiceDraftOffer(recording: UUID, command: VoiceDraftCommand)
    case liveTranscript(text: String, isFinal: Bool)
    case taskPausing
    case taskPaused(resumeID: UUID?, uncertain: Bool)
    case takeoverControl(UUID, String, ClosedRange<UInt32>)
    case controlsDrained(UUID)
    case liveCorrection(String, packets: ClosedRange<UInt32>? = nil)
    case liveReply(LiveReply)
    case liveView(LiveViewReport)
    case strokeTranscript(command: String, sequence: UInt32, final: String?, packets: ClosedRange<UInt32>? = nil)
    case voiceOut(pcm16: Data, seq: UInt32)
    case observationHeld(generation: UInt64, reason: String)
    case actionPause(command: String, seq: UInt32)
    case visionFrame(seq: UInt32, accepted: Bool, reason: String?)
    case plannerModelSwitch(id: UUID, status: String, model: PlannerModelSelection?, code: String?)
    case plannerModelActive(PlannerModelSelection)
    case error(String)
    case disconnected

    private static var noModel: Self {
        .taskUpdated(status: "no_model", summary: "Pip needs a model for this. Without one, Pip can only follow direct commands.")
    }

    private static func refusal(_ code: String, reset: Int?) -> Self? {
        switch code {
        case "auth_required", "signed_out":
            return .taskBlocked(.signedOut, summary: "Sign in again to keep using this model.")
        case "quota_exhausted":
            let resets = reset.flatMap { seconds -> Date? in
                guard (1..<253402300800).contains(seconds) else { return nil }
                let date = Date(timeIntervalSince1970: TimeInterval(seconds))
                return date > Date() ? date : nil
            }
            return .taskBlocked(.planUsedUp(resets: resets), summary: "You’ve used up your plan for now.")
        case "key_override_unknown":
            return .taskBlocked(.chargesUnclear(canAccept: false), summary: "Pip can’t confirm how this plan would be billed.")
        case "bad_key": return .taskBlocked(.badKey, summary: "Check your key or add a new one.")
        case "offline": return .taskBlocked(.offline, summary: "You’re offline.")
        case "price_unknown": return .taskBlocked(.priceUnknown, summary: "Pip doesn’t know what this model costs.")
        case "secret_on_screen": return .taskBlocked(.secretOnScreen, summary: "There’s a code or secret in this window.")
        case "password_on_screen": return .taskBlocked(.passwordOnScreen, summary: "There’s a password field here.")
        case "human_check": return .taskBlocked(.humanCheck, summary: "This page wants to know you’re human.")
        default: return nil
        }
    }

    /// Instant replies carry presentation metadata but still finish a task.
    /// All lifecycle consumers must run the same verification and cleanup path.
    public var lifecycleEvent: Self {
        if case .windowRestoreVerified(_, let summary) = self {
            return .taskUpdated(status: "verified", summary: summary)
        }
        if case .taskBlocked(_, let summary) = self {
            return .taskUpdated(status: "blocked", summary: summary)
        }
        if case .plannerResult(let status, let summary, _) = self {
            return .taskUpdated(status: status, summary: summary)
        }
        if case .instantReply(let text) = self {
            return .taskUpdated(status: "completed", summary: text)
        }
        return self
    }

    private static func taskResult(_ task: [String: Any], data: [String: Any], session: String? = nil) -> Self? {
        guard let status = task["status"] as? String else { return nil }
        let summary = task["summary"] as? String
        let code = task["code"] as? String ?? data["code"] as? String ?? data["provider_error"] as? String
        if status != "stopped" {
            if status == "no_model" || code == "no_model" { return .noModel }
            if let code, let refusal = refusal(code, reset: data["reset_at"] as? Int) { return refusal }
        }
        if data["route"] as? String == "planner", status != "stopped",
           let provider = data["provider"] as? String, !provider.isEmpty {
            guard !provider.lowercased().hasPrefix("fake:") else { return .noModel }
            return .plannerResult(status: status, summary: summary ?? status, motion: MotionReceipt(data, session: session))
        }
        // Only a verified instant command uses the localized reply as its summary.
        let isReply = data["route"] as? String == "instant" && status == "completed"
            && summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if isReply, let summary { return .instantReply(summary) }
        if status == "verified", let command = task["undo_cmd_id"] as? String, !command.isEmpty {
            return .windowRestoreVerified(command: command, summary: summary ?? status)
        }
        return .taskUpdated(status: status, summary: summary ?? status)
    }

    private static func speechPackets(_ data: [String: Any]) -> ClosedRange<UInt32>? {
        guard let first = data["first_seq"] as? NSNumber, CFGetTypeID(first) != CFBooleanGetTypeID(),
              let last = data["last_seq"] as? NSNumber, CFGetTypeID(last) != CFBooleanGetTypeID(),
              let start = UInt32(exactly: first), let end = UInt32(exactly: last),
              start > 0, end >= start else { return nil }
        return start...end
    }

    /// Parses a JSON text envelope from Canopy Brain into a typed `BrainServerEvent`.
    public static func parse(jsonString: String, expectedSession: String? = nil) -> BrainServerEvent? {
        guard let raw = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }
        if let expectedSession, obj["session"] as? String != expectedSession { return nil }
        let data = obj["data"] as? [String: Any] ?? [:]

        switch type {
        case "session.created":
            let sid = (data["session_id"] as? String) ?? (obj["session"] as? String) ?? "unknown"
            return .sessionCreated(sessionID: sid)

        case "assistant.partial":
            guard let expectedSession, !expectedSession.isEmpty else { return nil }
            return AssistantPartial(wire: data).map(Self.assistantPartial)

        case "status", "task.status", "assistant.text":
            let msg = (data["text"] as? String) ?? (data["message"] as? String) ?? ""
            return type == "assistant.text" ? .assistantText(msg) : .statusUpdate(msg)

        case "overlay.draw", "draw":
            // A screenshot may be window-relative. Never guess its coordinate space.
            if data["coordinate_space"] as? String == "ax_element" {
                guard let value = data["guidance_revision"] as? String,
                      let revision = UUID(uuidString: value),
                      let ref = data["element"] as? Int, ref > 0,
                      let kind = data["kind"] as? String
                else { return nil }
                if OverlayInk.kinds.contains(kind) {
                    return OverlayInk(revision: revision, ref: ref, kind: kind, data: data).map { .drawInk($0) }
                }
                guard ["box", "ellipse", "circle"].contains(kind) else { return nil }
                return .drawElement(revision: revision, ref: ref, kind: kind)
            }
            guard data["coordinate_space"] as? String == "display",
                  let value = data["guidance_revision"] as? String,
                  let revision = UUID(uuidString: value) else { return nil }
            let id = (data["id"] as? String) ?? UUID().uuidString
            let kind = (data["kind"] as? String) ?? (data["shape"] as? String) ?? "circle"
            guard let x = data["x"] as? Double, let y = data["y"] as? Double,
                  let w = (data["width"] ?? data["w"]) as? Double,
                  let h = (data["height"] ?? data["h"]) as? Double else { return nil }
            let label = data["label"] as? String
            return .drawAnnotation(revision: revision, id: id, kind: kind, x: x, y: y, width: w, height: h, label: label)

        case "overlay.clear", "draw.clear":
            // Keep explicit global clears, but never promote a malformed scoped clear to global.
            guard let raw = data["guidance_revision"] else { return .clearOverlay(revision: nil) }
            guard let value = raw as? String, let revision = UUID(uuidString: value) else { return nil }
            return .clearOverlay(revision: revision)

        case "lesson.approval":
            return LessonEvent.parse(type, data: data)
        case "ax.query":
            if data["purpose"] as? String == "lesson" { return LessonEvent.parse(type, data: data) }
            guard data["purpose"] as? String == "voice",
                  let id = data["request_id"] as? String, id.utf8.count == 32,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return .error("Invalid voice observation request") }
            let admittedText = (data["admitted_request"] as? String).flatMap {
                (1...2_048).contains($0.count) ? $0 : nil
            }
            return .voiceObservation(requestID: id, admittedText: admittedText)

        case "confirm.request":
            guard let bytes = try? JSONSerialization.data(withJSONObject: data),
                  let review = try? JSONDecoder().decode(EditReview.self, from: bytes),
                  review.valid else { return .error("Malformed review request") }
            return .review(review)
        case "action.readback.ack":
            guard let echo = try? JSONSerialization.data(withJSONObject: data, options: .sortedKeys)
            else { return nil }
            return .editReadbackAcknowledged(echo)
        case "reference.resolve":
            guard expectedSession != nil, let bytes = try? JSONSerialization.data(withJSONObject: data),
                  let request = try? JSONDecoder().decode(ReferenceRequest.self, from: bytes) else { return nil }
            return .referenceRequest(request)
        case "action.execute":
            guard let bytes = try? JSONSerialization.data(withJSONObject: data),
                  let action = try? JSONDecoder().decode(DesktopAction.self, from: bytes),
                  !action.id.isEmpty else { return .error("Malformed desktop command") }
            return .execute(action)
        case "undo.result":
            if data["status"] as? String == "verified" {
                return .statusUpdate("Original window placement restored")
            }
            return .statusUpdate((data["reason"] as? String) ?? "Window undo unavailable")
        case "task.progress":
            guard let rawID = data["id"] as? String, let id = UUID(uuidString: rawID),
                  let rows = data["steps"] as? [[String: Any]], (1...128).contains(rows.count),
                  let bytes = try? JSONSerialization.data(withJSONObject: rows),
                  let steps = try? JSONDecoder().decode([TaskStep].self, from: bytes) else { return nil }
            return .taskProgress(id, steps)
        case "task.started":
            if data["lesson_id"] != nil { return LessonEvent.parse(type, data: data) }
            guard let raw = data["mode"] as? String, let mode = BrainExecutionMode(rawValue: raw)
            else { return .error("Invalid task mode") }
            return .taskStarted(mode: mode, target: data["target_app"] as? String)
        case "task.app_notes.bypassed":
            return .appNotesBypassed
        case "task.updated":
            let task = (data["task"] as? [String: Any]) ?? data
            if task["lesson_id"] != nil || data["route"] as? String == "lesson" {
                return LessonEvent.parse(type, data: task)
            }
            if expectedSession != nil, task["status"] as? String == "stopped",
               data["control"] as? String == "stop_task" { return .spokenTaskStop }
            return taskResult(task, data: data, session: expectedSession)

        case "budget.reserve":
            guard let raw = data["request_id"] as? String, let id = UUID(uuidString: raw) else { return nil }
            let amount = data["committed_usd"] as? NSNumber
            let valid = amount.map { CFGetTypeID($0) != CFBooleanGetTypeID() } ?? false
            return .budgetReservation(id, committedUSD: valid ? amount?.doubleValue : nil)

        case "budget.update", "budget.report":
            if let budgetData = try? JSONSerialization.data(withJSONObject: data),
               let report = try? JSONDecoder().decode(BudgetReport.self, from: budgetData) {
                if report.remainingUSD == 0, let task = data["terminal_task"] as? [String: Any],
                   let result = taskResult(task, data: task) {
                    return .terminalBudget(report, result: result)
                }
                return .budgetUpdate(report)
            }
            return nil

        case "privacy.redacted":
            let count = (data["count"] as? Int) ?? 1
            return .privacyRedacted(count: count)

        case "live.state":
            guard let state = data["state"] as? String else { return nil }
            if expectedSession != nil, state == "stopped" {
                if data["control"] as? String == "stop_task" { return .spokenTaskStop }
                if data["control"] as? String == "mic_off" { return .spokenMicOff }
            }
            if state == "stopped",
               let message = (data["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !message.isEmpty {
                return .voiceStopped(message: message)
            }
            if state == "listening", data["provider"] as? String == "whisper.cpp", let route = VoiceRoute(wire: data["voice_route"]) {
                if data["controls_only"] as? Bool == true {
                    return data["takeover_controls"] as? Bool == true ? .takeoverReady(route) : .controlsReady(route)
                }
                return .voiceReady(route)
            }
            return .liveState(state)
        case "voice.draft.offer":
            guard expectedSession != nil, data.count == 2,
                  let raw = data["recording_id"] as? String, let recording = UUID(uuidString: raw),
                  let id = data["command"] as? String, let command = VoiceDraftCommand(rawValue: id)
            else { return nil }
            return .voiceDraftOffer(recording: recording, command: command)
        case "task.pausing":
            guard expectedSession != nil, data.isEmpty else { return nil }
            return .taskPausing
        case "task.paused":
            guard expectedSession != nil, let uncertain = data["uncertain"] as? Bool else { return nil }
            return .taskPaused(resumeID: (data["resume_id"] as? String).flatMap(UUID.init(uuidString:)),
                               uncertain: uncertain)
        case "live.controls.drained":
            guard expectedSession != nil, data.count == 1, let token = data["token"] as? String,
                  let id = UUID(uuidString: token) else { return nil }
            return .controlsDrained(id)
        case "live.takeover":
            guard expectedSession != nil, data.count == 4, let packets = speechPackets(data),
                  let raw = data["recording_id"] as? String, let recording = UUID(uuidString: raw),
                  let control = data["control"] as? String,
                  control == "resume" || control.range(
                    of: #"(?i)\A(?:actually|instead),? +(?:use +)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\z"#,
                    options: .regularExpression) != nil else { return nil }
            return .takeoverControl(recording, control, packets)
        case "live.correction":
            guard expectedSession != nil, let text = data["text"] as? String, !text.isEmpty,
                  text.count <= 2000 else { return nil }
            if data.count == 1 { return .liveCorrection(text) }
            guard data.count == 3, let packets = speechPackets(data) else { return nil }
            return .liveCorrection(text, packets: packets)
        case "realtime.reply":
            guard expectedSession != nil else { return nil }
            return LiveReply(wire: data).map { .liveReply($0) }
        case "realtime.live.state":
            guard expectedSession != nil else { return nil }
            return LiveViewReport(wire: data).map { .liveView($0) }
        case "live.stroke":
            guard expectedSession != nil, let command = data["cmd_id"] as? String,
                  !command.isEmpty, command.utf8.count <= 128,
                  let raw = data["seq"] as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
                  let sequence = UInt32(exactly: raw), sequence > 0 else { return nil }
            if data.count == 2 { return .strokeTranscript(command: command, sequence: sequence, final: nil) }
            guard let text = data["text"] as? String, !text.isEmpty, text.utf8.count <= 200 else { return nil }
            if data.count == 3 { return .strokeTranscript(command: command, sequence: sequence, final: text) }
            guard data.count == 5, let packets = speechPackets(data) else { return nil }
            return .strokeTranscript(command: command, sequence: sequence, final: text, packets: packets)
        case "live.transcript":
            guard let isFinal = data["final"] as? Bool else { return nil }
            if isFinal {
                // Final/clear signal empties the live preview only; never delivers final text from this event.
                return .liveTranscript(text: "", isFinal: true)
            }
            guard let text = (data["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else { return nil }
            return .liveTranscript(text: text, isFinal: false)
        case "observation.held":
            let gen = (data["capture_generation"] as? NSNumber)?.uint64Value ?? 0
            let reason = (data["reason"] as? String) ?? CaptureInvalidationReason.captureHeld.rawValue
            return .observationHeld(generation: gen, reason: reason)
        case "action.pause":
            guard expectedSession != nil, let command = data["cmd_id"] as? String,
                  let seq = data["seq"] as? UInt32, seq > 0 else { return nil }
            return .actionPause(command: command, seq: seq)
        case "media.frame.ack":
            guard let seq = (data["seq"] as? NSNumber).flatMap({ UInt32(exactly: $0) }), seq > 0,
                  let accepted = data["accepted"] as? Bool else { return nil }
            return .visionFrame(seq: seq, accepted: accepted, reason: data["reason"] as? String)
        case "planner.model.switch.result":
            guard let id = (data["request_id"] as? String).flatMap(UUID.init(uuidString:)),
                  let status = data["status"] as? String, ["pending", "applied", "failed"].contains(status) else { return nil }
            let model = (data["provider"] as? String).flatMap(PlannerModelSelection.init(providerSpec:))
            guard status != "applied" || model != nil else { return nil }
            return .plannerModelSwitch(id: id, status: status, model: model, code: data["code"] as? String)

        case "planner.model.active":
            guard let spec = data["provider"] as? String,
                  let model = PlannerModelSelection(providerSpec: spec) else { return nil }
            return .plannerModelActive(model)

        case "error":
            let message = data["message"] as? String
            switch data["code"] as? String {
            case "no_model": return .noModel
            case "live_unavailable":
                // Only the question failed. The task goes on.
                return .liveReply(LiveReply(id: nil, text: "", status: .unavailable))
            case "voice_unavailable":
                return .voiceUnavailable(message ?? "Voice input unavailable")
            case "voice_feedback":
                return .voiceFeedback(message ?? "Repeat the voice request or type it.")
            default:
                return .error(message ?? "Unknown brain error")
            }

        default:
            return nil
        }
    }
}

package struct BudgetTrackingUnavailable: Error {}
package enum BrainRouteError: Error { case unexpectedProvider }

/// The complete wire vocabulary for local app experience. No arguments or free text.
public enum AppOperationHint: String, Sendable {
    case scroll, maximize
    case move = "move_window"
}

/// Native Swift 6 WebSocket client connecting Canopy.app to local or wss:// Canopy Brain.
public actor BrainConnection {
    public let url: URL
    public nonisolated let authority: LiveExecutionAuthority?
    private let ownerToken: String?
    private var task: URLSessionWebSocketTask?
    private let session: URLSession
    public private(set) var state: BrainConnectionState = .disconnected
    public private(set) var sessionID: String?
    public private(set) var routeHandshake: BrainRouteHandshake?
    package private(set) var supportsAppNotes = false
    private var supportsReplyStream = false
    package private(set) var supportsGeneralActions = false
    private var supportsPointing = false
    package private(set) var supportsActionVision = false
    package private(set) var supportsLiveView = false
    package private(set) var supportsLocalPlanner = false
    private var actionFeedback: (@MainActor @Sendable (BrainServerEvent) async -> Bool)?
    package private(set) var supportsContinuousVision = false
    private var receiveLoopTask: Task<Void, Never>?
    private var transportClosed: (@MainActor @Sendable () -> Void)?
    private var voiceRefreshUnavailable = true
    private var voiceGate = VoiceGate.idle
    private var draftExchange = DraftExchange.idle
    private var draftDeclined: (@MainActor @Sendable (DraftReview) -> Void)?

    // Only the original failed task followed by its budget settlement can be checked.
    private var settlingMotion: MotionReceipt?
    private var deferredMotion: MotionReceipt?
    private var motionCheck: MotionCheck?
    private var motionScope: String?
    private var checkedMotion: MotionReceipt?
    private var signedMotion: SignedMotion?

    private func retireMotionCheck(matched: Bool = false) {
        signedMotion?.invalidate()
        signedMotion = nil
        checkedMotion = nil
        settlingMotion = nil
        deferredMotion = nil
        guard let check = motionCheck else { return }
        motionCheck = nil
        if matched {
            if let move = check.move { signedMotion = move }
            else { checkedMotion = check.receipt }
        } else { check.move?.invalidate() }
        check.timeout?.cancel()
        check.completion.resume(returning: matched)
    }

    package func checkMotion(_ receipt: MotionReceipt, until limit: ContinuousClock.Instant) async -> Bool {
        guard deferredMotion == receipt else { return false }
        deferredMotion = nil
        return await exchangeMotion(receipt, until: limit, move: nil)
    }

    func signMotion(_ receipt: MotionReceipt, evidence: MotionEvidence) async -> SignedMotion? {
        guard checkedMotion == receipt, let motionScope else { return nil }
        checkedMotion = nil
        let move = SignedMotion(evidence, scope: motionScope)
        guard await exchangeMotion(receipt, until: evidence.deadline, move: move),
              signedMotion === move else { return nil }
        return move
    }

    private func exchangeMotion(_ receipt: MotionReceipt, until limit: ContinuousClock.Instant,
                                move: SignedMotion?) async -> Bool {
        let deadline = min(limit, .now + .seconds(1))
        guard let revision = draftRevision, let request = receipt.request, deadline > .now,
              sessionID == receipt.session, voiceGate == .idle,
              authority?.motionComparisonCurrent(revision: revision, command: receipt.command) == true else { return false }
        let matched = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let check = MotionCheck(receipt: receipt, completion: continuation)
                check.move = move
                motionCheck = check
                check.timeout = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                    if motionCheck === check { retireMotionCheck() }
                }
                Task {
                    guard motionCheck === check else { return }
                    guard .now < deadline, draftRevision == revision, sessionID == receipt.session,
                          authority?.motionComparisonCurrent(revision: revision, command: receipt.command) == true
                    else { return retireMotionCheck() }
                    do {
                        var data = ["request_id": request, "task_id": receipt.task, "cmd_id": receipt.command]
                        if let move {
                            data["check_id"] = request
                            data["request_id"] = move.evidence.id.uuidString.lowercased()
                        }
                        try await sendEnvelope(type: move == nil ? "motion.check" : "motion.move", data: data)
                        guard motionCheck === check else { return }
                        check.sent = true
                        if check.matched { retireMotionCheck(matched: true) }
                    } catch {
                        if motionCheck === check { retireMotionCheck() }
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelMotionCheck(receipt) }
        }
        return matched && .now < deadline && draftRevision == revision && sessionID == receipt.session &&
            authority?.motionComparisonCurrent(revision: revision, command: receipt.command) == true
    }

    private func cancelMotionCheck(_ receipt: MotionReceipt) {
        if motionCheck?.receipt == receipt { retireMotionCheck() }
    }

    private var settlingDraft: DraftReview?
    private var deferredDraft: DraftReview?
    private var draftCheck: DraftCheck?
    private weak var reviewedRequest: DraftRequest?

    private func currentDraft(_ review: DraftReview) -> Bool {
        voiceGate == .idle && review.current && review.fresh.origin.sessionID == sessionID &&
            review.fresh.origin.revision == draftRevision && authority?.takeoverVetoed == false
    }

    private func retireDraftCheck(matched: Bool = false) {
        reviewedRequest?.invalidate()
        reviewedRequest = nil
        settlingDraft = nil
        deferredDraft = nil
        guard let check = draftCheck else { return }
        draftCheck = nil
        check.timeout?.cancel()
        let accepted = matched && currentDraft(check.review)
        if accepted { reviewedRequest = check.match.request }
        check.completion.resume(returning: accepted)
    }

    func checkDraft(_ match: DraftComparison.Match) async -> Bool {
        let review = match.review
        guard deferredDraft == review else { return false }
        deferredDraft = nil
        guard match.current, currentDraft(review) else { return false }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let check = DraftCheck(match, completion: continuation)
                draftCheck = check
                check.timeout = Task { [id = check.id] in
                    do { try await Task.sleep(until: match.deadline, clock: .continuous) }
                    catch { return }
                    if draftCheck?.id == id { retireDraftCheck() }
                }
                Task { [id = check.id] in await sendDraftCheck(id) }
            }
        } onCancel: {
            Task { await self.cancelDraftCheck(review) }
        }
        return result && match.current && currentDraft(review)
    }

    private func cancelDraftCheck(_ review: DraftReview) {
        if draftCheck?.review == review { retireDraftCheck() }
    }

    private func sendDraftCheck(_ id: String) async {
        guard let check = draftCheck, check.id == id else { return }
        guard check.match.current, currentDraft(check.review) else { return retireDraftCheck() }
        do {
            try await sendEnvelope(type: "draft.correction.check",
                                   data: ["request_id": id, "draft_decline": check.review.receipt])
            guard draftCheck === check else { return }
            check.sent = true
            if check.matched { retireDraftCheck(matched: true) }
        } catch {
            if draftCheck === check { retireDraftCheck() }
        }
    }

    package func onDraftDecline(_ callback: @escaping @MainActor @Sendable (DraftReview) -> Void) {
        retireMotionCheck()
        retireDraftCheck()
        draftExchange = .idle
        draftDeclined = callback
    }

    private var draftRevision: UInt64? {
        // General actions require the authenticated loopback owner even when
        // the user has selected a non-local planner.
        guard state == .connected, supportsGeneralActions, !isHistoryOnly, !Task.isCancelled,
              routeHandshake?.integrationMode == BrainIntegrationMode.canopyUsesPlanner.rawValue,
              let authority, authority.mode == .drive, !authority.hasUnresolvedWrite,
              authority.stopTimingSnapshot().stopRequestedAt == nil else { return nil }
        return authority.activeRevision
    }

    public init(url: URL = URL(string: "ws://127.0.0.1:8765/v1/session")!, ownerToken: String? = nil,
                authority: LiveExecutionAuthority? = nil) {
        self.authority = authority
        self.url = url
        self.ownerToken = ownerToken
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    public static func validateRouteEcho(
        data: [String: Any],
        sessionID: String,
        requestedMaxSpendUSD: Double?,
        requestedLocalOnly: Bool?,
        expectedRouteDigest: String?,
        expectedProviders: [String]? = nil
    ) throws -> BrainRouteHandshake {
        let echoedCap = data["max_spend_usd"] as? Double
        let echoedLocalOnly = data["local_only"] as? Bool
        let echoedIntegration = data["integration_mode"] as? String
        let echoedDigest = data["route_digest"] as? String
        let echoedProviders = (data["providers"] as? [String]) ?? []

        if let requestedMaxSpendUSD, requestedMaxSpendUSD > 0 {
            guard let echoedCap, echoedCap.isFinite, echoedCap > 0, echoedCap <= requestedMaxSpendUSD + 1e-6 else {
                throw BrainProtocolError.invalidEnvelope("Brain did not acknowledge requested spend cap")
            }
        }
        if requestedLocalOnly == true, echoedLocalOnly != true {
            throw BrainProtocolError.invalidEnvelope("Brain did not acknowledge local-only privacy mode")
        }
        if let expectedRouteDigest, !expectedRouteDigest.isEmpty, echoedDigest != expectedRouteDigest {
            throw BrainProtocolError.invalidEnvelope("Route configuration digest mismatch")
        }
        if let expectedProviders, data["providers"] as? [String] != expectedProviders {
            if expectedProviders.isEmpty && !echoedProviders.isEmpty { throw BrainRouteError.unexpectedProvider }
            throw BrainProtocolError.invalidEnvelope("Brain did not acknowledge the selected model and fallback")
        }
        return BrainRouteHandshake(
            sessionID: sessionID,
            maxSpendUSD: echoedCap,
            localOnly: echoedLocalOnly,
            integrationMode: echoedIntegration,
            routeDigest: echoedDigest,
            providers: echoedProviders,
            checkerCompany: (data["checker_company"] as? String).flatMap(SharingCompany.init(rawValue:))
        )
    }

    static let continuousVision = "vision.continuous.v1"
    static let generalFeatures = ["act.general.v1", "act.repeat.v1", "task.progress"]

    static func negotiatedGeneralActions(requested: Bool, capabilities: [String], synchronized: Bool) -> Bool {
        requested && synchronized && generalFeatures.allSatisfy(capabilities.contains) &&
            ["task.started", "permits.hmac", "action.execute"].allSatisfy(capabilities.contains)
    }

    static let scopedBackgroundCapability = "background.scoped.v1"

    static func supportsScopedBackground(_ capabilities: [String]) -> Bool {
        let required = [scopedBackgroundCapability, "task.started", "capture.invalidation"]
        return required.allSatisfy(capabilities.contains) &&
            !capabilities.contains("app.notes.v1") && !capabilities.contains("voice.observe")
    }

    static let localPlannerCapability = "realtime.local.planner.v1"
    private static let hintCapabilities = ["realtime.hints.v1", "realtime.hints.text.v1"]

    static func validateLocalPlanner(requested: Bool, general: Bool, capabilities: [String],
                                     data: [String: Any]) throws {
        guard requested == capabilities.contains(localPlannerCapability),
              !requested || (general && capabilities.contains("capture.invalidation") &&
                !capabilities.contains("planner.model.switch") && !capabilities.contains(LiveView.capability) &&
                data["live_provider"] == nil && data["checker_company"] == nil &&
                data["integration_mode"] as? String == BrainIntegrationMode.canopyUsesPlanner.rawValue)
        else { throw BrainProtocolError.invalidEnvelope("Canopy Brain couldn’t confirm local planning.") }
    }

    nonisolated func sessionCreatePayload(
        mode: BrainExecutionMode = .dryRun,
        targetApp: String? = nil,
        scopedBackground: Bool = false,
        driveConsent: Bool = false,
        confirmations: Bool = true,
        reportTaskStarts: Bool = false,
        refreshVoice: Bool = false,
        productionE2EEvidence: Bool = false,
        lessons: Bool = false,
        visualReview: Bool = false,
        generalActions: Bool = false,
        micAuthorized: Bool = false,
        screenAuthorized: Bool = false,
        maxSpendUSD: Double? = nil,
        localOnly: Bool? = true,
        integrationMode: BrainIntegrationMode? = nil,
        expectedRouteDigest: String? = nil,
        expectedProviders: [String]? = nil,
        writtenHintOnly: Bool = false,
        trackReservations: Bool = false,
        liveView: Bool = false,
        localPlanner: Bool = false,
        revokedTasks: Set<UUID> = []
    ) throws -> [String: Any] {
        if scopedBackground {
            guard mode == .background, reportTaskStarts, !writtenHintOnly, !micAuthorized, !screenAuthorized,
                  let targetApp, !targetApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, targetApp != "*",
                  authority?.mode == .background, authority?.isActive == true,
                  BrainProcessManager.isValidOwnerToken(ownerToken), BrainProcessManager.isLoopbackHost(url.host ?? "")
            else { throw BrainProtocolError.invalidEnvelope("Scoped background session unavailable") }
        }
        if mode == .drive {
            guard driveConsent, let authority, authority.mode == .drive, authority.isActive else {
                throw BrainProtocolError.invalidEnvelope("Pip needs your OK to use your pointer and keyboard, and an active input monitor")
            }
        }
        var payload: [String: Any] = [
            "client": "Canopy.app/2.0",
            "mode": mode.rawValue,
            "modes": BrainExecutionMode.allCases.map(\.rawValue),
            "drive_consent": driveConsent,
            "confirmations": confirmations,
            "mic_authorized": micAuthorized,
            "screen_authorized": screenAuthorized,
            "platform": "macos",
            "capabilities": [
                "ax.query", "ax.elements", "ax.verify", "live",
                "draw", "routines", "permits.hmac", "undo.window",
                "privacy.shield", "budget.guard", "capture.invalidation", "planner.model.active"
            ] + (lessons ? ["lesson.v1"] : []) + (reportTaskStarts ? ["task.started"] : []) + (refreshVoice ? ["voice.observe", "voice.route.v1"] : [])
        ]
        if productionE2EEvidence, reportTaskStarts, refreshVoice,
           BrainProcessManager.isValidOwnerToken(ownerToken), BrainProcessManager.isLoopbackHost(url.host ?? ""),
           var features = payload["capabilities"] as? [String] {
            features.append("production.e2e.evidence.v1")
            payload["capabilities"] = features
        }
        if reportTaskStarts, ownerToken?.isEmpty == false,
           var features = payload["capabilities"] as? [String] {
            features.append("app.notes.v1")
            if mode != .background, integrationMode != .externalAgentUsesCanopy,
               BrainProcessManager.isValidOwnerToken(ownerToken), BrainProcessManager.isLoopbackHost(url.host ?? "") {
                features.append(AssistantPartial.capability)
            }
            payload["capabilities"] = features
        }
        if trackReservations, var features = payload["capabilities"] as? [String] {
            features.append("budget.reserve.v1")
            payload["capabilities"] = features
        }
        if visualReview, mode == .drive, driveConsent, confirmations, ownerToken?.isEmpty == false,
           var features = payload["capabilities"] as? [String] {
            features.append("visual.review.v1")
            features.append("pointing.v1")
            payload["capabilities"] = features
        }
        // Native code makes the final risk decision, so this only tells the Brain
        // which commands this Mac can classify, ask about and report.
        let requestGeneral = generalActions && mode == .drive && driveConsent && confirmations && reportTaskStarts &&
            !writtenHintOnly && integrationMode == .canopyUsesPlanner &&
            BrainProcessManager.isValidOwnerToken(ownerToken) && BrainProcessManager.isLoopbackHost(url.host ?? "")
        if requestGeneral, var features = payload["capabilities"] as? [String] {
            features.append(contentsOf: Self.generalFeatures)
            features.append("task.references.v1")
            payload["capabilities"] = features
        }
        // Later pictures replace the one under an observation, so only a verified helper on this
        // Mac that reports task starts and invalidations may receive them.
        let requestVision = !scopedBackground && reportTaskStarts && !writtenHintOnly && integrationMode == .canopyUsesPlanner &&
            BrainProcessManager.isValidOwnerToken(ownerToken) && BrainProcessManager.isLoopbackHost(url.host ?? "")
        if requestVision, var features = payload["capabilities"] as? [String] {
            features.append(contentsOf: [Self.continuousVision, "vision.action.v1"])
            payload["capabilities"] = features
        }
        // A paid, hosted view needs everything the pictures need, and the user's own choice.
        let requestLive = liveView && requestVision && mode == .drive && driveConsent && trackReservations && localOnly == false
        if requestLive, var features = payload["capabilities"] as? [String] {
            features.append(LiveView.capability)
            payload["capabilities"] = features
            payload["live_consent"] = true
        }
        if writtenHintOnly { payload["capabilities"] = Self.hintCapabilities }
        if scopedBackground {
            payload["capabilities"] = [Self.scopedBackgroundCapability, "task.started", "ax.elements",
                                       "ax.verify", "capture.invalidation", "permits.hmac"]
                + (trackReservations ? ["budget.reserve.v1"] : [])
        }
        if localPlanner {
            guard requestGeneral, !liveView, targetApp == nil, !scopedBackground,
                  url.scheme == "ws", url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  let expectedProviders, Preferences.PlannerRoutes.supportsLocalPlanner(expectedProviders),
                  var features = payload["capabilities"] as? [String] else {
                throw BrainProtocolError.invalidEnvelope("Local planning requires general Drive with local models.")
            }
            features.removeAll { $0 == "planner.model.active" }
            features.append(Self.localPlannerCapability)
            payload["capabilities"] = features
            payload["local_planner_consent"] = true
        }
        if let targetApp { payload["target_app"] = targetApp }
        if let maxSpendUSD, maxSpendUSD.isFinite, maxSpendUSD > 0 {
            payload["max_spend_usd"] = maxSpendUSD
        }
        if let localOnly {
            payload["local_only"] = localOnly
        }
        if let integrationMode {
            payload["integration_mode"] = integrationMode.rawValue
        }
        if let expectedRouteDigest, !expectedRouteDigest.isEmpty {
            payload["expected_route_digest"] = expectedRouteDigest
        }
        if let ownerToken {
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            payload["revoked_tasks"] = revokedTasks.map { $0.uuidString.lowercased() }
            payload["owner_nonce"] = nonce
            payload["owner_proof"] = OwnerProof.sign(token: ownerToken, nonce: nonce)
        }

        return payload
    }

    public func connect(
        mode: BrainExecutionMode = .dryRun,
        targetApp: String? = nil,
        scopedBackground: Bool = false,
        driveConsent: Bool = false,
        confirmations: Bool = true,
        reportTaskStarts: Bool = false,
        refreshVoice: Bool = false,
        productionE2EEvidence: Bool = false,
        lessons: Bool = false,
        visualReview: Bool = false,
        generalActions: Bool = false,
        micAuthorized: Bool = false,
        screenAuthorized: Bool = false,
        maxSpendUSD: Double? = nil,
        localOnly: Bool? = true,
        integrationMode: BrainIntegrationMode? = nil,
        expectedRouteDigest: String? = nil,
        expectedProviders: [String]? = nil,
        writtenHintOnly: Bool = false,
        trackReservations: Bool = false,
        liveView: Bool = false,
        localPlanner: Bool = false,
        revokedTasks: Set<UUID> = [],
        privateHistory: Bool = false,
        historyControls: Bool = false
    ) async throws {
        var payload = try sessionCreatePayload(
            mode: mode, targetApp: targetApp, scopedBackground: scopedBackground,
            driveConsent: driveConsent, confirmations: confirmations, reportTaskStarts: reportTaskStarts,
            refreshVoice: refreshVoice, productionE2EEvidence: productionE2EEvidence, lessons: lessons,
            visualReview: visualReview, generalActions: generalActions, micAuthorized: micAuthorized,
            screenAuthorized: screenAuthorized, maxSpendUSD: maxSpendUSD, localOnly: localOnly,
            integrationMode: integrationMode, expectedRouteDigest: expectedRouteDigest,
            expectedProviders: expectedProviders, writtenHintOnly: writtenHintOnly,
            trackReservations: trackReservations, liveView: liveView, localPlanner: localPlanner, revokedTasks: revokedTasks)
        if privateHistory { payload["private_history"] = true }
        if historyControls { payload["history_controls"] = true }
        let requested = payload["capabilities"] as? [String] ?? []
        let requestGeneral = requested.contains("act.general.v1")
        let requestVision = requested.contains(Self.continuousVision)
        let requestLive = requested.contains(LiveView.capability)
        closeTransportHealth()
        state = .connecting
        let ws = session.webSocketTask(with: url)
        self.task = ws
        ws.resume()
        // A listening socket is not readiness. Bound both the initial send and
        // the authenticated session acknowledgement, without timing out live turns.
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            ws.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }

        do {
            try await sendEnvelope(type: "session.create", data: payload)
            guard case .string(let response) = try await ws.receive(),
                  let object = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any],
                  let data = object["data"] as? [String: Any],
                  case .sessionCreated(let id) = BrainServerEvent.parse(jsonString: response),
                  !id.isEmpty, id != "unknown"
            else { throw BrainProtocolError.invalidEnvelope("Brain rejected session") }
            if privateHistory && data["private_history"] as? Bool != true {
                throw BrainProtocolError.invalidEnvelope("Brain couldn’t confirm private mode.")
            }
            if reportTaskStarts, (object["session"] as? String != id || data["mode"] as? String != mode.rawValue ||
                (data["capabilities"] as? [String])?.contains("task.started") != true) {
                throw BrainProtocolError.invalidEnvelope("Restart Canopy Brain to enable task tracking")
            }
            if let ownerToken {
                guard let nonce = payload["owner_nonce"] as? String,
                      let proof = data["server_proof"] as? String,
                      Self.verifyServer(token: ownerToken, nonce: nonce, sessionID: id, proof: proof)
                else { throw BrainProtocolError.invalidEnvelope("Brain authentication failed") }
            }
            let capabilities = data["capabilities"] as? [String] ?? []
            if scopedBackground && !Self.supportsScopedBackground(capabilities) {
                throw BrainProtocolError.invalidEnvelope("Restart Canopy Brain for scoped background work")
            }
            if trackReservations && (ownerToken == nil || !capabilities.contains("budget.reserve.v1")) {
                throw BudgetTrackingUnavailable()
            }
            if !revokedTasks.isEmpty,
               data["revocations_processed"] as? Bool != true {
                throw BrainProtocolError.invalidEnvelope("Restart Canopy Brain to synchronize stopped tasks")
            }
            let handshake = try Self.validateRouteEcho(
                data: data,
                sessionID: id,
                requestedMaxSpendUSD: maxSpendUSD,
                requestedLocalOnly: localOnly,
                expectedRouteDigest: expectedRouteDigest,
                expectedProviders: expectedProviders
            )
            if writtenHintOnly {
                guard ownerToken != nil, object["session"] as? String == id,
                      data["mode"] as? String == BrainExecutionMode.dryRun.rawValue,
                      data["capabilities"] as? [String] == Self.hintCapabilities,
                      handshake.localOnly == false, handshake.maxSpendUSD != nil
                else { throw BrainProtocolError.invalidEnvelope("Written hints unavailable") }
            }
            guard requestGeneral || !capabilities.contains("act.general.v1") else {
                throw BrainProtocolError.invalidEnvelope("The helper enabled unrequested general actions.")
            }
            guard requestVision || !capabilities.contains(Self.continuousVision) else {
                throw BrainProtocolError.invalidEnvelope("The helper enabled unrequested continuous pictures.")
            }
            let live = try LiveView.negotiated(requested: requestLive, capabilities: capabilities,
                                               provider: data["live_provider"] as? String)
            let general = Self.negotiatedGeneralActions(
                requested: requestGeneral, capabilities: capabilities, synchronized: data["revocations_processed"] as? Bool == true)
            try Self.validateLocalPlanner(requested: localPlanner, general: general, capabilities: capabilities, data: data)
            supportsGeneralActions = general
            supportsLocalPlanner = localPlanner
            self.routeHandshake = handshake
            supportsContinuousVision = requestVision && capabilities.contains(Self.continuousVision)
            supportsPointing = capabilities.contains("pointing.v1")
            supportsActionVision = supportsContinuousVision && capabilities.contains("vision.action.v1")
            supportsLiveView = live && supportsActionVision
            supportsReplyStream = requested.contains(AssistantPartial.capability)
                && capabilities.contains(AssistantPartial.capability)
            supportsAppNotes = ownerToken?.isEmpty == false && capabilities.contains("app.notes.v1")
            voiceRefreshUnavailable = !refreshVoice || !capabilities.contains("voice.observe") ||
                !capabilities.contains("voice.route.v1")
            if mode == .drive && authority?.isActive != true { throw CancellationError() }
            self.sessionID = id
            state = .connected
        } catch {
            ws.cancel(with: .policyViolation, reason: nil)
            state = .disconnected
            throw error
        }
    }

    static func verifyServer(token: String, nonce: String, sessionID: String, proof: String) -> Bool {
        let payload = Data("canopy brain\n\(nonce)\n\(sessionID)".utf8)
        let key = SymmetricKey(data: Data(token.utf8))
        let expected = HMAC<SHA256>.authenticationCode(for: payload, using: key)
        return !token.isEmpty && expected.map { String(format: "%02x", $0) }.joined() == proof
    }

    package func transportHealthPing(onClose: @escaping @MainActor @Sendable () -> Void) -> BrainTransportPing? {
        guard state == .connected, let task else { return nil }
        transportClosed = onClose
        return task.healthPing
    }

    private func closeTransportHealth() {
        retireMotionCheck()
        retireDraftCheck()
        draftExchange = .idle
        draftDeclined = nil
#if DEBUG
        if let approvalProbe {
            self.approvalProbe = nil
            Task { @MainActor in approvalProbe.close() }
        }
#endif
        guard let transportClosed else { return }
        self.transportClosed = nil
        Task { @MainActor in transportClosed() }
    }

    /// Update both gates on the connection actor before buffering for the main actor.
    func prepareForOrderedDelivery(_ event: BrainServerEvent) -> BrainServerEvent {
        let checked = voiceGate.receive(event)
        authority?.received(checked)
        return checked
    }

    // Close the input gate synchronously, even for work already queued on this actor.
    private nonisolated let historyOnly = OSAllocatedUnfairLock(initialState: false)
    package nonisolated var isHistoryOnly: Bool { historyOnly.withLock { $0 } }

    package nonisolated func restrictToHistory() {
        historyOnly.withLock { $0 = true }
    }

    package func dismissForHistory() async throws {
        guard isHistoryOnly else { throw CancellationError() }
        voiceGate = .closed
        actionFeedback = nil
        closeTransportHealth()
        try await sendEnvelope(type: "task.dismiss", data: [:])
    }

    package func checkedHistory(_ token: UUID) async throws {
        try await sendEnvelope(type: "history.checked", data: ["token": token.uuidString.lowercased()])
    }

    /// Streams decoded text & binary server events until the WebSocket disconnects.
    /// `immediate` receives what a live view needs during a native action, which the ordered consumer waits for.
    public func eventStream(
        onHistory: (@MainActor @Sendable (HistoryCheck) -> Void)? = nil,
        onPause: (@Sendable () async -> Void)? = nil,
        immediate: (@Sendable (BrainServerEvent) async -> Void)? = nil,
        onStroke: (@MainActor @Sendable (String, UInt32, String?, ClosedRange<UInt32>?) -> Void)? = nil
    ) -> AsyncStream<BrainServerEvent> {
        AsyncStream { continuation in
            retireMotionCheck()
            retireDraftCheck()
            draftExchange = .idle
            self.receiveLoopTask?.cancel()
            guard let ws = self.task else {
                authority?.received(.disconnected)
                continuation.yield(.disconnected)
                continuation.finish()
                return
            }
            if let id = self.sessionID { continuation.yield(.sessionCreated(sessionID: id)) }
            self.receiveLoopTask = Task {
                while !Task.isCancelled {
                    do {
                        let message = try await ws.receive()
                        guard self.task === ws, !Task.isCancelled else { break }
                        if let check = motionCheck, check.accepts(message, token: ownerToken ?? "") {
                            check.matched = true
                            if check.sent { retireMotionCheck(matched: true) }
                            continue
                        }
                        let priorMotion = settlingMotion
                        retireMotionCheck()
                        if let check = draftCheck, check.accepts(message) {
                            check.matched = true
                            if check.sent { retireDraftCheck(matched: true) }
                            continue
                        }
                        let settling = settlingDraft
                        retireDraftCheck()
                        var priorDraft = draftExchange
                        draftExchange = .idle
                        switch message {
                        case .string(let text):
                            if let onHistory, let notice = HistoryCheck(wire: text, session: sessionID) {
                                await onHistory(notice)
                                continue
                            }
                            if isHistoryOnly { continue }
                            if let event = BrainServerEvent.parse(jsonString: text, expectedSession: self.sessionID) {
                                // Typed Drive ends with task.updated then exactly one budget.update.
                                // Deliver settlement normally. No other frame can keep the receipt.
                                if case .plannerResult("failed", _, let receipt?) = event, receipt.request != nil {
                                    settlingMotion = receipt
                                }
                                if case .budgetUpdate(let budget) = event, (settling != nil || priorMotion != nil),
                                   budget.remainingUSD > 0, budget.maxUSD > 0, budget.spentUSD >= 0,
                                   let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                                   frame["type"] as? String == "budget.update" {
                                    if let settling, currentDraft(settling) { deferredDraft = settling }
                                    deferredMotion = priorMotion
                                }
                                if case .sessionCreated = event { continue }
                                if case .assistantPartial = event, !supportsReplyStream { continue }
                                // The ordered event consumer is awaiting the native result.
                                if supportsLiveView, let immediate {
                                    switch event {
                                    // Keep terminalBudget ordered with the task. The reader
                                    // revokes authority before buffering it for the controller.
                                    case .budgetReservation, .budgetUpdate, .liveReply, .liveView:
                                        await immediate(event)
                                        continue
                                    default: break
                                    }
                                }
                                switch event {
                                case .strokeTranscript(let command, let sequence, let final, let packets):
                                    if case .listening = voiceGate, authority?.isActive == true {
                                        await onStroke?(command, sequence, final, packets)
                                    }
                                    continue
                                case .actionPause:
                                    _ = await actionFeedback?(event)
                                    continue
                                case .budgetReservation:
                                    if await actionFeedback?(event) == true { continue }
                                default: break
                                }
                                if case .execute(let action) = event, !priorDraft.pending {
                                    draftExchange.begin(action)
                                } else if priorDraft.pending, case .taskUpdated("declined", _) = event.lifecycleEvent,
                                          let draftDeclined,
                                          let review = priorDraft.receive(text, session: sessionID, revision: draftRevision) {
                                    if currentDraft(review) { settlingDraft = review }
                                    await draftDeclined(review)
                                }
                                let checked = prepareForOrderedDelivery(event)
                                if case .taskPausing = checked {
                                    await onPause?()
                                    if let id = authority?.takeUnsentCorrectionCommand() {
                                        try await sendEnvelope(type: "task.unsent", data: ["cmd_id": id])
                                    }
                                }
                                continuation.yield(checked)
                                if case .terminalBudget = checked {
                                    continuation.finish()
                                    return
                                }
                            }
                        case .data(let raw):
                            if !isHistoryOnly, let frame = try? BinaryMediaFrame.decode(raw), frame.kind == .voiceOut {
                                continuation.yield(.voiceOut(pcm16: frame.payload, seq: frame.seq))
                            }
                        @unknown default:
                            break
                        }
                    } catch {
                        authority?.received(.disconnected)
                        if self.task === ws {
                            self.state = .disconnected
                            self.closeTransportHealth()
                        }
                        continuation.yield(.disconnected)
                        continuation.finish()
                        return
                    }
                }
                continuation.finish()
            }
        }
    }

    package func resumeLesson() async throws {
        try await sendEnvelope(type: "lesson.resume", data: [:])
    }

    package func handoffLesson(_ id: UUID) async throws {
        try await sendEnvelope(type: "lesson.handoff", data: ["lesson_id": id.uuidString.lowercased()])
    }

    public func checkLesson(_ id: UUID) async throws {
        try await sendEnvelope(type: "lesson.check", data: ["lesson_id": id.uuidString.lowercased()])
    }

    public func replyToLessonReview(_ id: String, approved: Bool) async throws {
        try await sendEnvelope(type: "confirm.reply", data: ["review_id": id, "approved": approved])
    }

    public func resumeTask(_ id: UUID, correction: String?, confirmed: Bool, spokenTakeover: Bool = false) async throws {
        var data: [String: Any] = ["resume_id": id.uuidString.lowercased(), "text": "resume",
                                   "confirmed": confirmed, "correction": correction ?? ""]
        if spokenTakeover { data["spoken_takeover"] = true }
        try await sendEnvelope(type: "task.resume", data: data)
    }

    package func acknowledgeReservation(_ id: UUID) async throws {
        guard state == .connected, sessionID != nil, ownerToken != nil, authority?.isActive == true else {
            throw CancellationError()
        }
        try await sendEnvelope(type: "budget.recorded", data: ["request_id": id.uuidString.lowercased()])
    }

    /// Asks about the running task. It is never a command, and a newer question replaces it.
    package func sendLiveQuestion(_ text: String, id: String) async throws {
        guard supportsLiveView, state == .connected, sessionID != nil, authority?.isActive == true,
              (1...LiveView.maxQuestion).contains(text.unicodeScalars.count) else { throw CancellationError() }
        try await sendEnvelope(type: "realtime.say", data: ["id": id, "text": text])
    }

    package func sendPointedRequest(_ text: String, binding: SpokenBinding) async throws {
        guard supportsPointing, state == .connected, authority?.mode == .drive, authority?.activeRevision == binding.revision.turn,
              BrainProcessManager.isValidOwnerToken(ownerToken), BrainProcessManager.isLoopbackHost(url.host ?? ""),
              binding.expires > .now, !Task.isCancelled else { throw CancellationError() }
        let request: [String: Any] = ["seq": binding.revision.sequence, "refs": binding.refs, "pixels": binding.pixels]
        try await sendEnvelope(type: "input.text.append", data: ["text": text, "pointing": request])
    }

    package func sendParagraphRequest(_ text: String, turn: UInt64) async throws {
        guard authenticatedLocalSession, authority?.mode == .drive, authority?.activeRevision == turn,
              !Task.isCancelled else { throw CancellationError() }
        try await sendEnvelope(type: "input.text.append", data: ["text": text, "native_paragraph": true])
    }

    public func sendTextRequest(_ text: String, replyID: String? = nil) async throws {
        var data = ["text": text]
        if supportsReplyStream, let replyID { data["reply_id"] = replyID }
        try await sendEnvelope(type: "input.text.append", data: data)
    }

    /// A reviewed request is for exactly one recipient. Recheck after
    /// hopping back to the app for its current sharing and conversation scope.
    package func sendReviewedRequest(_ text: String, to model: PlannerModelSelection,
                                     authorized: @MainActor @Sendable () -> Bool) async throws {
        guard state == .connected, let id = sessionID, authority?.mode == .dryRun,
              ownerToken?.isEmpty == false, url.scheme == "ws",
              let host = url.host, BrainProcessManager.isLoopbackHost(host),
              routeHandshake?.providers == [model.providerSpec],
              await authorized(), sessionID == id, state == .connected,
              authority?.isActive == true, !Task.isCancelled else { throw CancellationError() }
        try await sendTextRequest(text)
    }

    package func sendTextRequest(_ text: String, appNotesBundle: String, appNotes: [String],
                                 appNotesCompany: String?, reviewedAppNotes: Bool,
                                 authorized: @MainActor @Sendable () -> Bool) async throws {
        guard supportsAppNotes, state == .connected, let id = sessionID,
              ownerToken?.isEmpty == false, authority?.isActive == true,
              url.scheme == "ws", let host = url.host, BrainProcessManager.isLoopbackHost(host),
              await authorized(), state == .connected, sessionID == id, authority?.isActive == true else {
            throw CancellationError()
        }
        var notes: [String: Any] = ["bundle": appNotesBundle, "notes": appNotes]
        if let appNotesCompany { notes["company"] = appNotesCompany }
        if reviewedAppNotes { notes["reviewed"] = true }
        try await sendEnvelope(type: "input.text.append", data: ["text": text, "app_notes": notes])
    }

    /// A cross-window follow-up is a new plain text request. Check again after
    /// the main actor verifies the observed destination, immediately before send.
    package func sendLocalFollowUp(_ question: String, revision: UInt64, replyID: String,
                                   authorized: @MainActor @Sendable () -> Bool) async throws {
        guard authority?.mode == .dryRun || authority?.mode == .guide,
              let id = sessionID, authenticatedLocalSession, authority?.activeRevision == revision,
              await authorized(), !Task.isCancelled, sessionID == id, authenticatedLocalSession,
              authority?.activeRevision == revision else { throw CancellationError() }
        try await sendTextRequest(question, replyID: replyID)
    }

    package var allowsAppHints: Bool { authenticatedLocalSession }

    package var authenticatedLocalSession: Bool {
        state == .connected && authority?.isActive == true && routeHandshake?.localOnly == true &&
            routeHandshake?.integrationMode == BrainIntegrationMode.canopyUsesPlanner.rawValue &&
            BrainProcessManager.isValidOwnerToken(ownerToken) && BrainProcessManager.isLoopbackHost(url.host ?? "")
    }

    public func sendAXElements(_ elements: [AXElementSnapshot], activeApp: String? = nil,
                               after actionID: String? = nil, guidanceRevision: UUID? = nil,
                               binding: CaptureGrantBinding? = nil,
                               micAuthorized: Bool? = nil,
                               screenAuthorized: Bool? = nil,
                               windowShared: Bool = false,
                               sharing: SharingChoices = SharingChoices(),
                               observation: DesktopObservation? = nil,
                               appHints: [AppOperationHint] = [],
                               lesson: LessonEvidence? = nil,
                               windowText: String? = nil) async throws {
        let encoded = try JSONEncoder().encode(elements)
        let jsonArray = try JSONSerialization.jsonObject(with: encoded)
        var data: [String: Any] = ["elements": jsonArray]
        if let activeApp { data["active_app"] = activeApp }
        if let actionID { data["cmd_id"] = actionID }
        if let guidanceRevision { data["guidance_revision"] = guidanceRevision.uuidString }
        if let micAuthorized { data["mic_authorized"] = micAuthorized }
        if let screenAuthorized { data["screen_authorized"] = screenAuthorized }
        data["window_shared"] = windowShared
        data["sharing"] = sharing.wire
        if let binding {
            data["capture_generation"] = binding.captureGeneration
            data["media_requirement"] = binding.mediaRequirement.rawValue
            if let windowID = binding.windowID { data["window_id"] = windowID }
            if let displayID = binding.displayID { data["display_id"] = displayID }
            if let displayScale = binding.displayScale { data["display_scale"] = displayScale }
            if let windowBounds = binding.windowBounds { data["window_bounds"] = windowBounds }
            if let omissionReason = binding.omissionReason { data["omission_reason"] = omissionReason.rawValue }
            if binding.isHeld { data["capture_held"] = true }
            if binding.isRevoked { data["scope_revoked"] = true }
        }
        if let observation { addObservationMetadata(observation, to: &data) }
        if let observation, let proof = observation.documentBlankness, let binding,
           authenticatedLocalSession, authority?.hasUnresolvedWrite == false,
           observation.bundleID == activeApp, observation.elements == elements,
           let wire = proof.wire(sessionID: sessionID, after: actionID, revision: authority?.activeRevision,
                                 observation: observation, binding: binding) {
            data["document_blankness"] = wire
        }
        if !appHints.isEmpty, allowsAppHints, actionID == nil, let observation,
           observation.bundleID == activeApp, observation.scanStatus == "complete", observation.layer == nil {
            data["app_hints"] = appHints.map(\.rawValue)
        }
        if screenAuthorized == true, windowShared, let windowText { data["window_text"] = windowText }
        lesson?.add(to: &data)
        let compared = observation?.draftReview != nil && observation?.bundleID == activeApp && observation?.elements == elements
            && lesson == nil && !windowShared && windowText == nil ? observation : nil
        motionScope = data["scope_id"] as? String
        try await sendEnvelope(type: "ax.elements", data: data, observation: compared, binding: binding)
    }

    public func sendObservationHeld(generation: UInt64, reason: CaptureInvalidationReason, scopeBundle: String? = nil) async throws {
        var data: [String: Any] = [
            "capture_generation": generation,
            "reason": reason.rawValue,
        ]
        if let scopeBundle { data["target_app"] = scopeBundle }
        try await sendEnvelope(type: "observation.held", data: data)
    }

    public func invalidateAXObservation() async throws {
        try await sendEnvelope(type: "ax.invalidated", data: [:])
    }

    static func selectionWire(_ observation: DesktopObservation) -> Any? {
        guard !observation.selections.isEmpty,
              let encoded = try? JSONEncoder().encode(observation.selections) else { return nil }
        return try? JSONSerialization.jsonObject(with: encoded)
    }

    private func addObservationMetadata(_ observation: DesktopObservation, to data: inout [String: Any]) {
        if let selections = Self.selectionWire(observation) { data["selections"] = selections }
        data["scope_id"] = observation.scopeID.uuidString
        data["scan_status"] = observation.scanStatus
        if let layer = observation.layer { data["transient_layer"] = layer }
        data["screen_text"] = observation.reading.wire
    }

    /// Release only the pending text observation for this voice query.
    public func confirmVoiceText(_ id: String) async throws {
        guard state == .connected, authority?.isActive == true, !Task.isCancelled else { throw CancellationError() }
        try await sendEnvelope(type: "ax.text.confirm", data: ["request_id": id])
    }

    /// A shared observation needs its exact frame or a final text confirmation.
    public func replyToVoiceQuery(_ id: String, observation: DesktopObservation?,
                                  frame: (seq: UInt32, jpeg: Data)? = nil,
                                  frameSequence: UInt32? = nil,
                                  guidanceRevision: UUID? = nil,
                                  binding: CaptureGrantBinding? = nil,
                                  micAuthorized: Bool? = nil,
                                  screenAuthorized: Bool? = nil,
                                  windowShared: Bool = false,
                                  sharing: SharingChoices = SharingChoices(),
                                  lesson: LessonEvidence? = nil,
                                  windowText: String? = nil) async throws {
        var data: [String: Any] = ["request_id": id]
        if let micAuthorized { data["mic_authorized"] = micAuthorized }
        if let screenAuthorized { data["screen_authorized"] = screenAuthorized }
        data["window_shared"] = windowShared
        data["sharing"] = sharing.wire
        if let binding {
            data["capture_generation"] = binding.captureGeneration
            data["media_requirement"] = binding.mediaRequirement.rawValue
            if let windowID = binding.windowID { data["window_id"] = windowID }
            if let displayID = binding.displayID { data["display_id"] = displayID }
            if let displayScale = binding.displayScale { data["display_scale"] = displayScale }
            if let windowBounds = binding.windowBounds { data["window_bounds"] = windowBounds }
            if let omissionReason = binding.omissionReason { data["omission_reason"] = omissionReason.rawValue }
            if binding.isHeld { data["capture_held"] = true }
            if binding.isRevoked { data["scope_revoked"] = true }
        }
        if let observation {
            if let guidanceRevision { data["guidance_revision"] = guidanceRevision.uuidString }
            data["active_app"] = observation.bundleID
            addObservationMetadata(observation, to: &data)
            data["elements"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(observation.elements))
            if let sequence = frame?.seq ?? frameSequence { data["frame_seq"] = sequence }
        }
        lesson?.add(to: &data)
        // A distinct type also keeps older helpers from treating unverified text as ready.
        let pending = screenAuthorized == true && observation != nil && frame == nil && frameSequence == nil
        if pending, windowShared, let windowText { data["window_text"] = windowText }
        try await sendEnvelope(type: pending ? "ax.text.pending" : "ax.result", data: data)
        if observation != nil, let frame, !Task.isCancelled {
            try await sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq)
        }
    }

    public func sendScreenFrame(jpeg: Data, seq: UInt32, timestamp: Double = Date().timeIntervalSince1970) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        guard !Task.isCancelled, authority?.isActive != false else { throw CancellationError() }
        let frame = BinaryMediaFrame(kind: .screenFrame, timestamp: timestamp, seq: seq, payload: jpeg)
        guard !isHistoryOnly else { throw CancellationError() }
        retireMotionCheck()
        retireDraftCheck()
        draftExchange = .idle
        try await task.send(.data(frame.encode()))
    }

    /// Replace the picture of the observation already sent. The description and the
    /// picture are one unit: the Brain drops either without the other.
    package func sendLaterFrame(_ frame: CapturedObservationFrame, replacing base: UInt32, scopeID: UUID,
                                binding: CaptureGrantBinding, command: String? = nil,
                                feedback: (@MainActor @Sendable (BrainServerEvent) async -> Bool)? = nil,
                                authorized: @MainActor @Sendable () -> Bool) async throws {
        guard supportsContinuousVision, state == .connected, authority?.isActive != false,
              binding.isActionable, binding.mediaRequirement == .imageRequired,
              let windowID = binding.windowID, let displayID = binding.displayID,
              await authorized() else { throw CancellationError() }
        var meta: [String: Any] = [
            "seq": frame.seq, "base_seq": base, "scope_id": scopeID.uuidString,
            "capture_generation": binding.captureGeneration, "window_id": windowID, "display_id": displayID,
        ]
        if let command {
            guard supportsActionVision, let feedback else { throw CancellationError() }
            meta["cmd_id"] = command
            actionFeedback = feedback
        }
        try await sendEnvelope(type: "media.frame.meta", data: meta)
        // Permission can be withdrawn while the description is on its way.
        guard await authorized() else { throw CancellationError() }
        try await sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq, timestamp: frame.timestamp)
    }

    package func drainControls(_ token: UUID) async throws {
        guard case .listening = voiceGate, authority?.allowsLiveAudio == true else { throw CancellationError() }
        try await sendEnvelope(type: "live.controls.drain", data: ["token": token.uuidString])
    }

    public func sendAudioPCM16(_ pcm: Data, seq: UInt32, timestamp: Double = Date().timeIntervalSince1970) async throws {
        // The queued result owns teardown. A late callback must neither send PCM
        // nor report a connection failure that would cancel result delivery.
        guard voiceGate != .endingAtBudgetLimit, voiceGate != .endingAtTaskStop else { return }
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        guard case .listening = voiceGate, state == .connected, !Task.isCancelled,
              authority?.allowsLiveAudio == true else { throw CancellationError() }
        let frame = BinaryMediaFrame(kind: .audioIn, timestamp: timestamp, seq: seq, payload: pcm)
        guard !isHistoryOnly else { throw CancellationError() }
        retireMotionCheck()
        retireDraftCheck()
        draftExchange = .idle
        try await task.send(.data(frame.encode()))
    }

    public func replyToReview(_ review: EditReview, approval: DesktopObservation?,
                              binding: CaptureGrantBinding? = nil, revision: UInt64? = nil,
                              deadline: ContinuousClock.Instant? = nil) async throws {
        if let revision, authority?.activeRevision != revision { throw CancellationError() }
        var reply: [String: Any] = ["review_id": review.reviewID, "approved": false]
        if let approval, approval.bundleID == review.targetApp,
           deadline.map({ ContinuousClock.now < $0 }) ?? true {
            reply["approved"] = true
            reply["target_app"] = approval.bundleID
            let bytes = try JSONEncoder().encode(approval.elements)
            reply["elements"] = try JSONSerialization.jsonObject(with: bytes)
            if let binding {
                reply["capture_generation"] = binding.captureGeneration
                reply["media_requirement"] = binding.mediaRequirement.rawValue
                if let windowID = binding.windowID { reply["window_id"] = windowID }
                if let displayID = binding.displayID { reply["display_id"] = displayID }
                if let displayScale = binding.displayScale { reply["display_scale"] = displayScale }
            }
        }
        if let revision, authority?.activeRevision != revision { throw CancellationError() }
        if let deadline, ContinuousClock.now >= deadline {
            reply = ["review_id": review.reviewID, "approved": false]
        }
        try await sendEnvelope(type: "confirm.reply", data: reply)
    }

    package func sendInterruptedEdit(_ receipt: InterruptedEdit.Receipt, session: String) async throws {
        guard state == .connected, sessionID == session, authority?.isRevoked == true,
              !Task.isCancelled else { throw CancellationError() }
        try await sendEnvelope(type: "action.readback", data: receipt.wire)
    }

    package func sendCreation(_ value: ReferenceCreation) async throws {
        guard authority?.isActive == true, !Task.isCancelled else { return }
        try await sendEnvelope(type: "reference.created", data: value.wire())
    }

    package func sendReferenceCheck(_ request: ReferenceRequest, valid: Bool) async throws {
        let current = valid && authority?.isActive == true && !Task.isCancelled
        try await sendEnvelope(type: "reference.checked", data: request.reply(valid: current))
    }

#if DEBUG
    private var probeClaimed = false
    private var approvalProbe: DeferredCommandProbe?

    /// One isolated owner for this connection. No negotiated capability or
    /// incoming message creates a probe.
    package func claimApprovalProbe(directory: URL, bundle: String, binding: CaptureGrantBinding)
        async throws -> DeferredCommandProbe {
        guard !probeClaimed, authenticatedLocalSession, let authority, let ownerToken, let sessionID
        else { throw CancellationError() }
        probeClaimed = true
        let probe = try await DeferredCommandProbe(directory: directory, authority: authority,
            token: ownerToken, session: sessionID, bundle: bundle, binding: binding)
        guard authenticatedLocalSession, self.sessionID == sessionID else {
            await probe.close()
            throw CancellationError()
        }
        approvalProbe = probe
        return probe
    }

    package func sendDeferredResult() async throws {
        guard authenticatedLocalSession, let approvalProbe,
              let receipt = await approvalProbe.takeReceipt(), receipt.session == sessionID,
              authenticatedLocalSession, !Task.isCancelled else { throw CancellationError() }
        var data = receipt.raw.wire(id: receipt.command)
        data["approved"] = false
        data["decision"] = "deferred"
        data["question_id"] = receipt.question.uuidString.lowercased()
        data["permit_id"] = receipt.permit
        try await sendEnvelope(type: "action.result", data: data)
    }
#endif

    public func sendActionResult(id: String, result: DesktopResult, declinedDraft: DesktopAction? = nil) async throws {
        try await sendEnvelope(type: "action.result", data: result.wire(id: id, declinedDraft: declinedDraft),
                               declined: declinedDraft)
    }

    package func pauseTask() async throws {
        try await sendEnvelope(type: "task.pause", data: [:])
    }

    public func setLive(_ enabled: Bool, route: VoiceRoute? = nil, reviewDraft: Bool = false,
                        liveCorrections: Bool = false, strokeRevisions: Bool = false, controlsOnly: Bool = false) async throws {
        guard !enabled || !voiceRefreshUnavailable else {
            throw BrainProtocolError.invalidEnvelope("Update Canopy Brain to confirm the voice route before listening")
        }
        guard enabled else {
            voiceGate = .closed
            return try await sendEnvelope(type: "live.stop", data: [:])
        }
        guard let route, VoiceRoute.allowedModels.contains(route.modelID), voiceGate == .idle, authority?.isActive == true else {
            throw BrainProtocolError.invalidEnvelope("A new authenticated voice session is required")
        }
        voiceGate = controlsOnly ? .pendingControls(route) : .pending(route)
        var data: [String: Any] = ["language_hint": route.language, "voice_route": route.wire]
        if controlsOnly {
            data["controls_only"] = true
            data["takeover_controls"] = true
        }
        if liveCorrections {
            data["live_corrections"] = true
            data["correction_sequences"] = true
            if strokeRevisions { data["stroke_revisions"] = true }
        }
        if reviewDraft && route.language == "en" && routeHandshake?.localOnly == true {
            data["review_draft"] = true
        }
        try await sendEnvelope(type: "live.start", data: data)
    }

    public func sendUndoRequest() async throws {
        try await sendEnvelope(type: "undo.request", data: [:])
    }

    /// Discard a candidate before installation. The replacement handshake
    /// uses the same live authority, so Stop remains effective between sockets.
    package func discardGeneralHandshake() throws {
        guard state == .connected, receiveLoopTask == nil, let task else { throw CancellationError() }
        closeTransportHealth()
        task.cancel(with: .normalClosure, reason: nil)
        self.task = nil
        state = .stopped
    }

    public func stopAndDisconnect(preservingTask: Bool = false) async {
        voiceGate = .closed
        authority?.revoke()
        closeTransportHealth()
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        if !preservingTask && !isHistoryOnly { try? await sendEnvelope(type: "task.dismiss", data: [:]) }
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .stopped
    }

#if DEBUG
    private(set) var loopbackEnvelopes: [Data]?
    func beginEnvelopeLoopback(session: String = "offline") {
        precondition(task == nil && sessionID == nil)
        sessionID = session
        loopbackEnvelopes = []
    }
#endif

    private func sendEnvelope(type: String, data: [String: Any], observation: DesktopObservation? = nil,
                              binding: CaptureGrantBinding? = nil, declined: DesktopAction? = nil) async throws {
        var data = data
        if type != "motion.check" && type != "motion.move" { retireMotionCheck() }
        if type != "draft.correction.check" { retireDraftCheck() }
        if draftExchange.pending {
            draftExchange.outgoing(type: type, data: &data, observation: observation, binding: binding,
                                   declined: declined, session: sessionID, revision: draftRevision)
        }
        var sent = false
        defer { if !sent { draftExchange = .idle } }
#if DEBUG
        guard task != nil || loopbackEnvelopes != nil else { throw BrainProtocolError.invalidEnvelope("Not connected") }
#else
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
#endif
        let env: [String: Any] = [
            "type": type,
            "id": UUID().uuidString.prefix(16).lowercased(),
            "session": sessionID as Any,
            "ts": Date().timeIntervalSince1970,
            "data": data
        ]
        let bytes = try JSONSerialization.data(withJSONObject: env)
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw BrainProtocolError.invalidEnvelope("UTF-8 encoding failed")
        }
        // Stop can revoke native authority before the disconnect reaches this actor.
        // Keep the pause, readback and result channels available for settlement.
        let scopedInput = authority != nil && (type == "input.text.append" || type == "task.resume")
        if scopedInput || supportsLocalPlanner && ["input.text.append", "undo.request", "task.resume", "confirm.reply",
                                                   "ax.elements", "ax.result", "ax.text.pending", "ax.text.confirm"].contains(type) {
            guard authority?.isActive == true, !Task.isCancelled else { throw CancellationError() }
        }
        if isHistoryOnly && type != "task.dismiss" && type != "history.checked" { throw CancellationError() }
#if DEBUG
        if loopbackEnvelopes != nil {
            loopbackEnvelopes?.append(bytes)
            return
        }
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
#endif
        try await task.send(.string(text))
        sent = true
    }
}

extension BrainConnection {
    /// Dedicated one-turn connection. No eventStream, authority, AX, media or task requests.
    package func googleWrittenHint(question: String, cap: Double,
                                   reserve: @escaping @MainActor @Sendable () -> Bool = { true },
                                   authorized: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        let unavailable = BrainProtocolError.invalidEnvelope("Written hints unavailable")
        guard state == .disconnected, authority == nil, let ownerToken, ownerToken.count >= 32,
              url.scheme == "ws", url.host == "127.0.0.1", cap.isFinite, cap > 0, cap <= 0.25,
              WrittenHint.validQuestion(question), await authorized() else { throw unavailable }
        try Task.checkCancellation()
        try await connect(maxSpendUSD: cap, localOnly: false, writtenHintOnly: true)
        guard let socket = task, let sessionID else { throw unavailable }
        let timer = Task {
            try await Task.sleep(for: .seconds(30))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timer.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            state = .stopped
        }
        return try await withTaskCancellationHandler {
            var decoder = WrittenHint(session: sessionID)
            guard await authorized() else { throw CancellationError() }
            try Task.checkCancellation()
            guard await reserve() else { throw CancellationError() }
            try await sendEnvelope(type: "realtime.hints.start", data: [
                "provider": WrittenHint.provider, "explicit_consent": true, "allow_cloud": true
            ])
            while !Task.isCancelled {
                guard case .string(let line) = try await socket.receive(), await authorized() else {
                    throw unavailable
                }
                try Task.checkCancellation()
                switch try decoder.receive(line) {
                case .connecting: continue
                case .ready:
                    try await sendEnvelope(type: "realtime.hints.text", data: ["text": question])
                case .text(let text, let final):
                    guard final else { continue }
                    try await sendEnvelope(type: "realtime.hints.stop", data: [:])
                    return text
                }
            }
            throw CancellationError()
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}
