import CanopyBrainClient
import AppKit
import CanopyBrowser
import CanopyDesktop
import CanopyEngine

@MainActor
final class AutonomousGoal: Goal {
    private let step: Intent
    private let workspace: Workspace
    private var result: String?
    private var delivered = false
    private var payload: String?
    private var activated = false
    private var target: (AccessibleSession, Control)?
    private let document = DocumentSession()
    private let pdf = PDFSession()
    private weak var prior: AutonomousGoal?
    private var excerpt: String?
    private let web = WebTask()

    private let grant: ExecutionBroker.Grant
    private let occurrence = UUID().uuidString

    init(_ step: Intent, grant: ExecutionBroker.Grant, workspace: Workspace, prior: AutonomousGoal? = nil) {
        self.grant = grant
        self.prior = prior
        self.step = step
        self.workspace = workspace
    }

    var title: String { step.summary }
    var timeout: Duration { job == nil ? .seconds(15) : .seconds(45) }
    private var job: WebJob? {
        switch step {
        case .trains: .trains
        case .weather(let city): .weather(city)
        case .route(let origin): .route(origin)
        case .video(let query): .video(query)
        default: nil
        }
    }

    private var destination: SectionName {
        step == .game ? .camera : (step == .poster ? .poster : .browser)
    }

    func observe(previousEvidence: String?) async throws -> CanopyEngine.Observation {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        switch step {
        case .read(let app):
            let text = try await WindowReader.read(app)
            try Task.checkCancellation()
            excerpt = text
            workspace.previousApp = app
            workspace.localExcerpt = text
            return .satisfied("Read a local excerpt from " + app.rawValue + ". See Document text.")
        case .pdf, .savePDF:
            if pdf.filename == nil {
                if case .pdf(let body) = step { payload = body }
                else { payload = try await handoff(previousEvidence) }
                guard payload != nil else { return .blocked("No verified content to export.") }
                return .ready(id: "render", label: "Create a private PDF")
            }
            if !delivered { return .ready(id: "preview", label: "Open PDF in Preview") }
            if try await pdf.verified() {
                workspace.previousApp = .preview
                return .satisfied(pdf.evidence)
            }
            return .waiting(pdf.evidence)
        case .inspect(let app):
            let evidence = try await WindowInspection.inspect(app)
            workspace.previousApp = app
            return .satisfied(evidence)
        case .open(let app, let placement):
            if front == app.bundle && (placement == nil || result != nil) {
                workspace.previousApp = app
                return .satisfied(result ?? app.rawValue + " already active")
            }
            if result != nil { return .blocked("Focus changed after activation.") }
            if placement != nil && !AXIsProcessTrusted() { throw DesktopError.permission }
        case .minimize(let app):
            if let result {
                workspace.previousApp = app
                return .satisfied(result)
            }
            if !AXIsProcessTrusted() { throw DesktopError.permission }
        case .browser, .poster, .game:
            if workspace.section == destination && NSApp.isActive {
                workspace.previousApp = nil
                return .satisfied("Opened " + destination.rawValue)
            }
            if activated { return .waiting("Waiting for Canopy") }
        case .trains, .weather, .video, .route:
            if !activated { return .ready(id: "present", label: "Show Web") }
            guard workspace.section == .browser else { throw WebTaskError.navigationChanged }
            if delivered {
                if let evidence = try web.poll() {
                    workspace.previousApp = nil
                    return .satisfied(evidence)
                }
                return .waiting("Reading matching page values…")
            }
        case .saveResult, .draft:
            if document.filename == nil {
                if case .draft(let text) = step { payload = text } else { payload = try await handoff(previousEvidence) }
                guard payload != nil else { return .blocked("No verified lookup to save.") }
                return .ready(id: "create", label: "Create a private draft")
            }
            if !delivered { return .ready(id: "deliver", label: "Open draft in TextEdit") }
            if try await document.verified() {
                workspace.previousApp = .textEdit
                return .satisfied(document.evidence)
            }
            return .waiting(document.evidence)
        case .native(let app, let operation, let label):
            guard AXIsProcessTrusted() else { throw DesktopError.permission }
            if front != app.bundle {
                guard !activated && target == nil else { throw DesktopError.focus }
                return .ready(id: "activate", label: "Activate " + app.rawValue)
            }
            if let (session, control) = target {
                if try await background({ try session.verified(operation, on: control) }) {
                    workspace.previousApp = app
                    return .satisfied("Verified control change · " + title)
                }
                return .waiting("Waiting for control change")
            }
            target = try await background {
                let session = try AccessibleSession(app: app)
                return (session, try AccessibleSession.resolve(operation, label: label, in: session.observe()))
            }
        }
        return .ready(id: "perform", label: title)
    }

    private func handoff(_ evidence: String?) async throws -> String? {
        guard let prior, let evidence else { return nil }
        switch prior.step {
        case .trains, .route, .weather, .video: return evidence
        case .read: return prior.excerpt
        case .draft, .saveResult: return try await prior.document.verifiedText()
        default: return nil
        }
    }

    nonisolated private func background<T: Sendable>(_ work: @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try work()
    }

    func dispatch(_ id: String) async throws {
        try Task.checkCancellation()
        guard let broker = ExecutionBroker.shared else { throw ControlError.blocked }
        try broker.consume(grant, command: occurrence + id, body: Data((occurrence + id + ":" + step.summary).utf8))
        var completed = false
        defer { broker.returned(grant, verified: completed) }
        try await perform(id)
        completed = true
    }

    private func perform(_ id: String) async throws {
        switch step {
        case .inspect, .read: throw ControlError.blocked
        case .pdf, .savePDF:
            if id == "render", let payload { try await pdf.prepare(text: payload) }
            else if id == "preview" { try await pdf.open(); delivered = true }
            else { throw ControlError.blocked }
        case .open(let app, let placement):
            result = try await Desktop.perform(app, placement: placement, display: workspace.displayID) { [workspace] frame in
                guard !Task.isCancelled else { return }
                workspace.cursor.show(axFrame: frame, label: app.rawValue)
                defer { workspace.cursor.hide() }
                try? await Task.sleep(for: .milliseconds(420))
            }
        case .minimize(let app): result = try await Desktop.minimize(app)
        case .draft, .saveResult:
            if id == "create", let payload { try document.prepare(text: payload) }
            else { try await document.open(); delivered = true }
        case .native(let app, let operation, _):
            if id == "activate" {
                _ = try await Desktop.perform(app, placement: nil)
                activated = true
                try await Task.sleep(for: .milliseconds(250))
                return
            }
            guard let (session, control) = target else { throw ControlError.stale }
            workspace.cursor.show(axFrame: control.frame, label: app.rawValue)
            defer { workspace.cursor.hide() }
            try await Task.sleep(for: .milliseconds(350))
            try await background { try session.dispatch(operation, to: control) }
        default:
            if activated, let job {
                try web.start(job)
                delivered = true
            } else {
                NSApp.activate(ignoringOtherApps: true)
                workspace.section = destination
                activated = true
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func close() { web.cancel(); workspace.cursor.hide() }
}
