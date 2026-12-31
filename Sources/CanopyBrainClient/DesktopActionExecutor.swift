import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The address bar and the page belong to the same browser document.
/// Stop at the outer web area so a nested frame cannot become the task target.
enum BrowserPage {
    /// Part of the short-lived execution scope only. Moving from the toolbar
    /// into a form needs a fresh observation, not a different task document.
    struct Frame<Node: Equatable>: Equatable {
        let area: Node?
        let url: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.area == rhs.area && lhs.url.utf8.elementsEqual(rhs.url.utf8)
        }
    }

    static func resolve<Node: Equatable>(window: Node, withinBudget: () -> Bool,
        role: (Node) -> String, hidden: (Node) -> Bool,
        children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Node? {
        var pages: [Node] = []
        let tree = AXTraversal.scan([window], limit: 160, withinBudget: withinBudget) { node, limit in
            guard withinBudget(), !hidden(node) else { return ([], .complete) }
            if role(node) == "AXWebArea" {
                pages.append(node)
                return ([], .complete)
            }
            return children(node, limit)
        }
        guard withinBudget(), tree.status == .complete, pages.count == 1 else { return nil }
        return pages.first
    }
}

/// Kept on the Mac. A window title alone cannot distinguish two open files,
/// and an app can reuse a native window when the selected document changes.
package struct EditDestination<Window: Equatable>: Equatable {
    package let pid: pid_t
    package let window: Window
    package let title: String
    package let document: String
    private let webArea: Window?
    private let url: String

    package init(pid: pid_t, window: Window, title: String, document: String,
                 webArea: Window? = nil, url: String = "") {
        self.pid = pid
        self.window = window
        self.title = title
        self.document = document
        self.webArea = webArea
        self.url = url
    }

    package var name: String? {
        if let file = URL(string: document), file.isFileURL, !file.lastPathComponent.isEmpty {
            return file.path
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : title
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && lhs.window == rhs.window &&
            lhs.title.utf8.elementsEqual(rhs.title.utf8) && lhs.document.utf8.elementsEqual(rhs.document.utf8) &&
            lhs.webArea == rhs.webArea && lhs.url.utf8.elementsEqual(rhs.url.utf8)
    }
}

/// A retained AX handle for read-only comparison off the main actor.
package struct WindowReadTarget: @unchecked Sendable {
    package let pid: pid_t
    fileprivate let window: AXUIElement

    package func matches(_ candidate: AXUIElement) -> Bool { CFEqual(window, candidate) }
}

/// Verified, read-only identity of one live, enabled, non-sensitive Guide control.
/// Holds only local AX identity checks (never a write permit, authority, or model prose) so
/// post-stage Start and dispatch can prove the exact same control is still live and unchanged.
package struct GroundedGuideControl {
    package let target: DesktopTarget
    package let label: String
    package let role: String
    package let frame: CGRect
    private let verifier: @MainActor (DesktopTarget) -> Bool
    private let handleMatcher: @MainActor (AXUIElement) -> Bool

    package init(
        target: DesktopTarget,
        label: String,
        role: String,
        frame: CGRect,
        verifier: @escaping @MainActor (DesktopTarget) -> Bool,
        handleMatcher: @escaping @MainActor (AXUIElement) -> Bool = { _ in true }
    ) {
        self.target = target
        self.label = label
        self.role = role
        self.frame = frame
        self.verifier = verifier
        self.handleMatcher = handleMatcher
    }

    @MainActor package func isCurrent(in currentTarget: DesktopTarget) -> Bool {
        currentTarget == target && verifier(currentTarget)
    }

    @MainActor package func matchesHandle(_ candidate: AXUIElement) -> Bool {
        handleMatcher(candidate)
    }
}

/// A submission binds to a process and an AX window, never just a bundle name.
/// A missing window can identify an app for Open but cannot authorize field edits.
public struct DesktopTarget: Equatable {
    public let pid: pid_t
    public let bundle: String
    public let window: AXUIElement?

    public init?(pid: pid_t, bundle: String, window: AXUIElement?) {
        guard pid > 0, pid != getpid(), bundle != Bundle.main.bundleIdentifier,
              bundle.caseInsensitiveCompare("dev.canopy.Canopy") != .orderedSame,
              CapturePrivacyFilter().allowsWindow(bundleID: bundle) else { return nil }
        self.pid = pid
        self.bundle = bundle
        self.window = window
    }

    package var readTarget: WindowReadTarget? { window.map { WindowReadTarget(pid: pid, window: $0) } }

    package func matchesDocument(_ required: URL) -> Bool {
        guard let window else { return false }
        return AXEditorEvidence.matchesDocument(window.read(kAXDocumentAttribute), required: required)
    }

    @MainActor public static func foreground() -> Self? {
        foreground { root in
            if let deadline = MotionComparison.deadline {
                let reader = MotionAXReader(budget: .init(deadline: deadline))
                // A main window can remain onscreen after losing focus.
                return reader.element(root, kAXFocusedWindowAttribute)
            }
            return root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)
        }
    }

    /// Read exactly the requested window attribute, without substituting the main window.
    @MainActor package static func foregroundWindow(_ attribute: String) -> Self? {
        foreground { $0.element(attribute) }
    }

    @MainActor private static func foreground(window: (AXUIElement) -> AXUIElement?) -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.isActive, !app.isTerminated,
              let bundle = app.bundleIdentifier,
              let identity = Self(pid: app.processIdentifier, bundle: bundle, window: nil) else { return nil }
        guard AXIsProcessTrusted() else { return identity }
        let root = AXUIElementCreateApplication(identity.pid)
        guard AXUIElementSetMessagingTimeout(root, 0.2) == .success else { return nil }
        return Self(pid: identity.pid, bundle: bundle, window: window(root))
    }
}

extension WindowCaptureScope {
    /// AX does not report ScreenCaptureKit IDs. Retain one only after a
    /// fresh native observation independently matches the original target.
    func revalidatedAXScope(previous: Self?, sameWindow: Bool, sameSurface: Bool) -> Self {
        guard sameWindow, sameSurface, windowID == 0, let previous, previous.windowID != 0,
              previous.invalidationReason(comparedTo: self) == nil else { return self }
        return Self(pid: pid, bundle: bundle, windowID: previous.windowID, bounds: bounds, display: display)
    }
}

public struct DesktopObservation: Sendable {
    public let bundleID: String
    public let elements: [AXElementSnapshot]
    public let scopeID: UUID
    public let scanStatus: String
    public let layer: String?
    /// Visible text and how complete it is. Off unless the user shares text.
    public let reading: ScreenReading
    /// Set only in general sessions. Untrusted text, never an input target.
    public private(set) var selections: [AXSelection]
    // Kept separate from AX elements and approval state.
    fileprivate(set) var documentBlankness: DocumentBlankness?
    var draftReview: DraftReview?

    #if DEBUG
    func withSyntheticBlankness(_ evidence: DocumentBlankness) -> Self {
        var copy = self
        copy.documentBlankness = evidence
        return copy
    }
    #endif

    init(bundleID: String, elements: [AXElementSnapshot], scopeID: UUID = UUID(),
         scanStatus: String = AXScanStatus.complete.rawValue, layer: String? = nil,
         reading: ScreenReading = .off, selections: [AXSelection] = []) {
        self.bundleID = bundleID
        self.elements = elements
        self.scopeID = scopeID
        self.scanStatus = scanStatus
        self.layer = layer
        self.reading = reading
        self.selections = selections
    }

    package func selecting(_ selections: [AXSelection]) -> Self {
        var copy = self
        copy.selections = selections
        return copy
    }

    package var selectionText: String {
        selections.flatMap { [$0.label] + $0.items.flatMap(\.text) }.joined(separator: "\n")
    }

    var focusedEditor: AXElementSnapshot? {
        let focused = elements.filter(\.focused)
        guard focused.count == 1, let editor = focused.first, editor.enabled, !editor.secure, editor.ambiguous != true,
              ["AXTextField", "AXTextArea", "AXComboBox"].contains(editor.role) else { return nil }
        return editor
    }
}

/// AX handles stay on the Mac. Each wire reference binds to one observed process, window
/// and element. An ordinal in a fresh accessibility tree is never a substitute.
@MainActor
public final class DesktopActionExecutor {
    private let authority: LiveExecutionAuthority?
    private let ownerToken: String
    private let requiredPID: pid_t?
    private let requiredDocument: URL?
    private let filter = PromptInjectionFilter()
    #if DEBUG
    var windowHistory = WindowHistory()
    #else
    private let windowHistory = WindowHistory()
    #endif
    // Native readback settles before Brain journals the receipt. Keep older
    // placements unavailable until the same turn confirms the restore.
    private var pendingRestore: (grant: ExecutionBroker.Grant, button: Bool, command: String)?
    package var awaitingWindowRestore: Bool { pendingRestore != nil }
    package var hasRecordedWindowPlacement: Bool {
        pendingRestore == nil && windowHistory.hasRecordedPlacement
    }

    @discardableResult
    package func finishWindowRestore(grant: ExecutionBroker.Grant?, status: String?, command: String? = nil) -> Bool {
        guard let pending = pendingRestore else { return false }
        pendingRestore = nil
        // Only a normal typed or spoken task wraps verification in "completed".
        let accepted = pending.button
            ? status == "verified" && command == pending.command
            : command == nil && (status == "verified" || status == "completed")
        guard pending.grant == grant, accepted else {
            windowHistory.invalidate()
            return false
        }
        return true
    }

    private var permits = LocalPermitGuard()
    private var nextReference = 1
    private var requiresHuman = false
    private var app: NSRunningApplication?
    private var window: AXUIElement?
    private var focused: AXUIElement?
    private var manipulationDestination: DesktopTarget?
    package var partialInkReview: PartialInkEvidence?
    package var paragraphWrite: ParagraphWrite?
    package var paragraphBold: ParagraphBold?
    package var paragraphSelection: ReviewedParagraphSelection?
    private var approvedActionID: String?
    /// Tests only. The shared broker owns the user's real writer lock and journal.
    var isolatedBroker: ExecutionBroker?
    var isolatedManipulation: ManipulationBoundary?
    var isolatedMail: MailWorkflow<Int>?
    private let mailReview = MailWorkflow<AXUIElement>.ReviewState()
    private var isolatedMailBundle: String? {
        isolatedBroker != nil && isolatedMail != nil ? "com.apple.mail" : nil
    }
    private var inputTargets: (grant: ExecutionBroker.Grant?, controls: [AXUIElement]) = (nil, [])
    private var documentOrigin: DocumentBlankness.Origin?
    private typealias DocumentEditor = (window: AXUIElement, field: AXUIElement)
    private var documentRefusal: DocumentBlankness.Pending<AXUIElement>?
    private var createdDocument: DocumentEditor? {
        didSet {
            documentOrigin = nil
            documentRefusal = nil
        }
    }
    /// The document this task made, for as long as every step in it could be read back.
    // An untitled editor has no durable file identity. Never restore its AX handles.
    private var untitledEdit: (window: AXUIElement, field: AXUIElement, id: UUID)?
    private var madeDocument: (pid: pid_t, window: AXUIElement, field: AXUIElement)?
    private var madeFolder: (pid: pid_t, window: AXUIElement, field: AXUIElement, folder: MadeFolder)?
    /// The compose window this task made with File > New Message in Mail.
    private var madeMailDraft: (pid: pid_t, window: AXUIElement)?
    /// Active one-time grant for a visible list of 2..5 steps (Section 7) or Finder rename (Section 2).
    private var activeListGrant: StepListGrant?
    private var activeListTaskID = UUID()
    private var signedByApple: (pid: pid_t, launched: Date?, bundle: String, valid: Bool)?
    /// In-memory restore snapshots for silent plain-text replacements in TextEdit.
    package let textEditRestore = TextEditRestoreStore()
    private var approvedEdits: (revision: UInt64, keys: Set<ApprovedEditEntry>) = (0, [])
    private var approvedSaves: (revision: UInt64, keys: Set<ApprovedSaveEntry>) = (0, [])

    private struct ApprovedEditEntry: Hashable {
        let scope: GeneralAction.ApprovedEditScope
        let window: AXUIElement
        let field: AXUIElement
    }

    private struct ApprovedSaveEntry: Hashable {
        let scope: GeneralAction.ApprovedSaveScope
        let window: AXUIElement
    }

    private static func documentURLString(for window: AXUIElement) -> String {
        if let url = window.read(kAXDocumentAttribute) as? URL { return url.absoluteString }
        if let text = window.read(kAXDocumentAttribute) as? String { return text }
        return ""
    }

    private func editEntry(bundle: String, window: AXUIElement, field: AXUIElement, facts: RiskControl) -> ApprovedEditEntry {
        ApprovedEditEntry(
            scope: GeneralAction.ApprovedEditScope(
                bundle: bundle,
                scope: scopeID.uuidString,
                windowTitle: window.string(kAXTitleAttribute),
                documentURL: Self.documentURLString(for: window),
                pageURL: facts.page ?? "",
                role: facts.role,
                label: facts.label,
                identifier: facts.identifier
            ),
            window: window,
            field: field
        )
    }

    private func saveEntry(bundle: String, window: AXUIElement) -> ApprovedSaveEntry {
        ApprovedSaveEntry(
            scope: GeneralAction.ApprovedSaveScope(
                bundle: bundle,
                scope: scopeID.uuidString,
                windowTitle: window.string(kAXTitleAttribute),
                documentURL: Self.documentURLString(for: window)
            ),
            window: window
        )
    }

    private func isApprovedSave(revision: UInt64, bundle: String, window: AXUIElement) -> Bool {
        approvedSaves.revision == revision &&
            approvedSaves.keys.contains(saveEntry(bundle: bundle, window: window))
    }

    private func recordApprovedEdit(_ entry: ApprovedEditEntry, revision: UInt64, web: Bool) {
        if approvedEdits.revision != revision {
            approvedEdits = (revision, [])
        }
        approvedEdits.keys.insert(entry)
        if !web, ["com.apple.textedit", "com.apple.mail"].contains(entry.scope.bundle.lowercased()) {
            if approvedSaves.revision != revision {
                approvedSaves = (revision, [])
            }
            approvedSaves.keys.insert(ApprovedSaveEntry(scope: entry.scope.saveScope, window: entry.window))
        }
    }
    private var handles: [Int: AXUIElement] = [:]
    private var states: [Int: Int] = [:]
    private var presentationStates: [Int: AXPresentationControls.State] = [:]
    private var snapshots: [Int: AXElementSnapshot] = [:]
    // The display label sent to the helper is clipped. Keep the full local
    // identity so a changed suffix cannot inherit a previous observation.
    private var fullNames: [Int: String] = [:]
    public private(set) var captureGeneration: UInt64 = 0 {
        didSet { pendingMotionVeto = nil }
    }
    public private(set) var captureHeld = false
    public private(set) var scopeRevoked = false
    public private(set) var hasSecureControl = false
    /// A control mentions a password or private content. The window stays
    /// usable, but no image, voice context or note may be taken from it.
    private var hasSensitiveWord = false
    public var hasSensitiveContent: Bool { hasSecureControl || hasSensitiveWord }
    private var sameLabel: [Int: AXWindowScan<AXUIElement>.Group] = [:]
    public private(set) var mediaRequirement: MediaRequirement = .axSufficient
    public private(set) var boundScope: WindowCaptureScope?

    private struct Display: Equatable {
        let id: NSNumber?
        let frame: CGRect
        let scale: CGFloat
    }

    private struct Surface: Equatable {
        let pid: pid_t
        let window: AXUIElement
        let document: String
        let profile: [String]
        let webArea: AXUIElement?
        let url: String
        let focusedFrame: BrowserPage.Frame<AXUIElement>
        let displays: [Display]
    }

    private var surface: Surface?
    private var scopeID = UUID()
    private var activeLayer: AXUIElement?
    private var layerPath: [AXUIElement]?
    private var layerFrame: CGRect?
    private var layerStatus = AXScanStatus.unavailable
    private var scanStatus = AXScanStatus.unavailable
    // Keep every collection, including ones that are not interactive controls.
    private var selectionContainers: [AXUIElement] = []
    private var selectedTabs: [AXUIElement: Bool] = [:]
    package var interruptedEdit: InterruptedEdit?
    private var invalidated = false
    /// Notices for the window pinned to the active task. A notice only marks references stale.
    private var pinnedWatch: PinnedWindowWatch? {
        didSet { visualStream?.localPinnedWatch = pinnedWatch }
    }
    private var visualHold = false
    private var sampleOffset = 0
    private var webFrames = WebFrameReferences()
    private var ancestry: [Int: [AXUIElement]] = [:]

    public init(ownerToken: String, requiredPID: pid_t? = nil, requiredDocument: URL? = nil,
                authority: LiveExecutionAuthority? = nil) {
        self.authority = authority
        self.ownerToken = ownerToken
        self.requiredPID = requiredPID
        self.requiredDocument = requiredDocument
    }

    deinit { pinnedWatch?.stop() }

    private struct LessonReview {
        let control: AXElementSnapshot
        let handle: AXUIElement
        let workflow: LessonWorkflow
        let scope: WindowCaptureScope
        let identity, observation: UUID
        let document, expected, nonce: String
        let generation, revision: UInt64
        let expires: ContinuousClock.Instant
    }
    private var preparedLesson: LessonReview? {
        didSet {
            if let review = preparedLesson {
                visualStream?.trackLocalTarget(id: review.nonce, element: review.control)
            } else if approvedLesson == nil {
                visualStream?.clearLocalTarget()
            }
        }
    }
    private var approvedLesson: (LessonReview, DesktopAction)? {
        didSet {
            if approvedLesson == nil, preparedLesson == nil {
                visualStream?.clearLocalTarget()
            }
        }
    }
    private var usedReviews = Set<String>()
    private var pointing = PointingHistory()
    private var referenceSession: UUID?
    private var visualFrame: (VisualFrameBinding, UInt64)? {
        didSet { if visualFrame == nil { clearReferences() } }
    }
    private weak var visualStream: WindowFrameStream?
    private var lastObservation: DesktopObservation?
    private var lastObservationScope: WindowCaptureScope?
    package private(set) var lessonStatusVerified = false

    package var editDestination: EditDestination<AXUIElement>? {
        guard !hasSecureControl, !invalidated, let app, !app.isTerminated,
              let window, let surface, surface.window == window else { return nil }
        let title = window.string(kAXTitleAttribute)
        let document = window.documentReference
        guard surface.document == document, surface.profile.last == title,
              !ActionRisk.isBrowser(app.bundleIdentifier ?? "") || surface.webArea != nil else { return nil }
        return EditDestination(pid: app.processIdentifier, window: window, title: title, document: document,
                               webArea: surface.webArea, url: surface.url)
    }

    package var observedDocument: String? {
        guard let document = surface?.document, !document.isEmpty else { return nil }
        return document
    }

    package var lessonDocumentID: String? {
        guard let boundScope else { return nil }
        return VerifiedTarget.lessonIdentity(document: observedDocument, scope: boundScope)
    }

    /// Attach the notice source for a read-only picture without binding an input target.
    package func bindAdvisoryScope(_ scope: WindowCaptureScope, stream: WindowFrameStream) {
        visualFrame = nil
        visualHold = true
        clearReview()
        visualStream = stream
        stream.localPinnedWatch = pinnedWatch
        bindObservationScope(scope, mediaRequirement: .imageRequired, hasSecureControl: hasSecureControl)
    }

    package func advisoryScopeIsCurrent(_ scope: WindowCaptureScope, stream: WindowFrameStream) -> Bool {
        visualHold && visualFrame == nil && visualStream === stream && verifiedWindowScope() == scope
    }

    /// The local request names the destination. No AX element, picture or planner
    /// suggestion supplies an app name. The ordinary permit and launch checks still apply.
    package func standaloneOpenBundle(_ action: DesktopAction, request: String?) -> String? {
        guard visualHold, visualFrame == nil, !invalidated, !requiresHuman, !hasSensitiveContent,
              !scopeRevoked, !captureHeld, !worksBehind, requiredPID == nil, requiredDocument == nil,
              activeLayer == nil, lastObservation?.scanStatus == "truncated",
              action.kind == "open", action.element == nil, !action.id.hasPrefix("review-"),
              action.args.review == nil, !action.args.hasRepeat, !action.args.hasExtendedManipulation,
              action.args.everydayFields.allSatisfy({ $0 == nil }),
              [action.args.text, action.args.value, action.args.keys, action.args.app, action.args.position,
               action.args.button, action.args.expect].allSatisfy({ $0 == nil }),
              [action.args.x, action.args.y, action.args.dx, action.args.dy, action.args.count, action.args.ms]
                .allSatisfy({ $0 == nil }),
              let name = action.args.target?.lowercased(), let request,
              request.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "open " + name,
              let stream = visualStream, stream.consentIsCurrent, !stream.hasPendingLocalNotice,
              let frame = stream.latest(), frame.scope == boundScope, stream.isCurrent(frame),
              action.permit?.frameSeq == Int(frame.seq), authority?.hasUnresolvedWrite == false else { return nil }
        return DesktopAppLauncher.applications[name]
    }

    package func bindVisualFrame(_ frame: CapturedObservationFrame, stream: WindowFrameStream) {
        referenceSession = UUID()
        pointing.bind(frame, layout: stream.currentLayoutRevision, sameStream: visualStream === stream)
        let generation = bindObservationScope(frame.scope, mediaRequirement: .imageRequired,
                                              hasSecureControl: hasSecureControl)
        visualFrame = (VisualFrameBinding(frame, layoutRevision: stream.currentLayoutRevision), generation)
        visualStream = stream
        stream.localPinnedWatch = pinnedWatch
        gestureAppearance = GestureAppearance(frame, revision: stream.currentLayoutRevision)
    }

    // Invalidating a frame must never turn a restricted turn into an unrestricted one.
    private var spokenGrantID: UUID?
    private var spokenBinding: SpokenBinding?
    private var executingSpoken: SpokenBinding?
    private var resolvingSpoken: [SpokenPoint] = []

    private var spokenHints: [SpokenPoint] {
        executingSpoken?.hints ?? spokenBinding?.hints ?? resolvingSpoken
    }

    /// Rows are separate from the controls-only image scan. Only include rows
    /// already released by readScreen, and re-read the touched row on every hit.
    private func includingFinderRows(_ scan: DesktopObservation) -> DesktopObservation {
        guard scan.bundleID == "com.apple.finder", !spokenHints.isEmpty, readsText,
              readGate?.isConnected(to: self) == true else { return scan }
        let rows = snapshots.values.filter { $0.role == kAXRowRole }.sorted { $0.ref < $1.ref }
        return DesktopObservation(bundleID: scan.bundleID, elements: scan.elements + rows,
                                  scopeID: scan.scopeID, scanStatus: scan.scanStatus, layer: scan.layer)
    }

    package func resetSpokenTurn() {
        clearReferences()
        spokenGrantID = nil
    }

    /// The four-point sampling tolerance may straddle two adjacent controls.
    /// Only a unique, unchanged AX hit may be confirmed. Never select the nearest.
    package func clarification(for hint: SpokenPoint) -> SpokenCandidate? {
        guard let revision = referenceRevision, hint.expires > .now else { return nil }
        let saved = resolvingSpoken
        resolvingSpoken = [hint]
        defer { resolvingSpoken = saved }
        return try? withReferenceScan(revision) { _, scan, frame in
            let scope = frame.scope
            guard scope.pid == hint.pid, hint.window == scope.windowID, hint.display == scope.display?.id,
                  scope.pid != getpid(), scan.layer == nil else { return nil }
            let near = scan.elements.filter { $0.pointingBounds?.insetBy(dx: -4, dy: -4).contains(hint.point) == true }
            let hits = near.filter { $0.pointingBounds?.contains(hint.point) == true }
            guard let item = hits.first(where: { referenceHit($0.ref, at: hint.point) }),
                  let rect = item.pointingBounds, scope.bounds.contains(rect),
                  item.enabled, !item.secure, !item.label.isEmpty, item.label.count < 96,
                  WindowCaptureScope.allowsText(item.label), !AXControlPolicy.humanCheck(in: item.label)
            else { return nil }
            let intact = hint.identity?.matches(item, scope: scope, handle: handles[item.ref], window: window) == true
            let unique = (try? VerifiedTarget.reidentify(ref: item.ref, from: scan, in: scan,
                originalScope: scope, currentScope: scope).get()) != nil && hits.count == 1
            guard near.count > 1 || !intact || !unique else { return nil }
            return SpokenCandidate(name: item.label, mark: rect, canConfirm: intact && unique)
        }
    }

    package func bindSpoken(_ hints: [SpokenPoint], grantID: UUID,
                            confirmed: [Int: SpokenCandidate] = [:]) throws -> SpokenBinding {
        // A failed retry must also retire the prior proposal.
        spokenBinding = nil
        guard let revision = referenceRevision, let frame = visualFrame?.0,
              (1...2).contains(hints.count), let expires = hints.map(\.expires).min(),
              expires > .now else { throw TargetRefusal.staleFrame }
        let scope = frame.scope
        pointing = PointingHistory()
        resolvingSpoken = hints
        defer { pointing = PointingHistory(); resolvingSpoken = [] }
        for (index, hint) in hints.enumerated() {
            if let candidate = clarification(for: hint) {
                guard candidate.canConfirm, confirmed[index] == candidate else { throw TargetRefusal.ambiguous }
            }
            guard hint.pid != getpid(), hint.pid == scope.pid, hint.window == scope.windowID,
                  hint.display == scope.display?.id else { throw TargetRefusal.windowChanged }
            // This is a new, local hit against the bound frame, never a backdated event.
            try recordPoint(hint.point, at: .now, revision: revision)
        }
        let evidence = try resolveReference(hints.count == 1 ? .that : .moveItHere, at: .now, revision: revision)
        let targets = [evidence.source] + (evidence.destination.map { [$0] } ?? [])
        var pixels: [Int] = []
        for (hint, target) in zip(hints, targets) {
            guard let item = snapshots[target.ref] ?? lastObservation?.elements.first(where: { $0.ref == target.ref }),
                  item.ambiguous != true, item.sameLabel == nil,
                  hint.identity?.matches(item, scope: scope, handle: handles[item.ref], window: window) == true
            else { throw TargetRefusal.replaced }
            if hints.count == 2 {
                let size = frame.imageSizePx
                let x = (target.point.x - scope.bounds.minX) * size.width / scope.bounds.width
                let y = (target.point.y - scope.bounds.minY) * size.height / scope.bounds.height
                guard (0..<4096.0).contains(x), (0..<4096.0).contains(y),
                      let mapped = scope.axPoint(fromImagePixel: CGPoint(x: floor(x), y: floor(y)), imageSizePx: size),
                      referenceHit(item.ref, at: mapped) else { throw TargetRefusal.covered }
                pixels += [Int(x), Int(y)]
            }
        }
        guard referenceRevision == revision, expires > .now else { throw TargetRefusal.staleFrame }
        let result = SpokenBinding(revision: revision, refs: targets.map(\.ref), pixels: pixels,
                                   expires: expires, targets: targets, hints: hints)
        spokenGrantID = grantID
        spokenBinding = result
        return result
    }

    func acceptsSpoken(_ action: DesktopAction) -> Bool {
        guard let spokenBinding, spokenBinding.expires > .now else { return false }
        return (try? withReferenceScan(spokenBinding.revision) { _, scan, _ in
            spokenBinding.matches(action, scan: scan) &&
                spokenBinding.targets.allSatisfy { referenceHit($0.ref, at: $0.point) }
        }) == true
    }

    private func spokenTargetsCurrent() -> Bool {
        guard let executingSpoken else { return true }
        guard executingSpoken.expires > .now, let scope = boundScope else { return false }
        return zip(executingSpoken.targets, executingSpoken.hints).allSatisfy { endpoint, hint in
            guard let control = handles[endpoint.ref], let item = snapshots[endpoint.ref] else { return false }
            return Self.recordedFrame(control) == item.frame && control.string(kAXRoleAttribute) == item.role &&
                hint.identity?.matches(item, scope: scope, handle: control, window: window) == true &&
                (item.role == kAXRowRole || label(control) == item.label) && referenceHit(item.ref, at: endpoint.point)
        }
    }

    /// Retire queued events as well as resolved points until the next observation.
    package func clearReferences() {
        spokenBinding = nil
        referenceSession = nil
        pointing = PointingHistory()
    }

    /// Snapshot this when the user points. An event queued against an earlier picture
    /// must never be hit-tested against a newer one.
    package var referenceRevision: ReferenceRevision? {
        guard !Task.isCancelled, let referenceSession, let (frame, generation) = visualFrame,
              generation == captureGeneration,
              let authority, let turn = authority.activeRevision, !authority.hasUnresolvedWrite,
              !invalidated, !visualHold, !requiresHuman, !hasSensitiveContent, !captureHeld, !scopeRevoked,
              frame.scope == boundScope, mediaRequirement == .imageRequired else { return nil }
        return .init(observation: referenceSession, generation: generation, sequence: frame.seq, turn: turn)
    }

    package func recordPoint(_ point: CGPoint, at time: ContinuousClock.Instant,
                             revision: ReferenceRevision) throws {
        try withReferenceScan(revision) { history, scan, frame in
            guard time >= frame.boundAt else { throw TargetRefusal.staleFrame }
            let ref = try history.record(point, at: time, now: .now, revision: revision, scan: scan, scope: frame.scope)
            guard referenceHit(ref, at: point) else { throw TargetRefusal.covered }
        }
    }

    /// Use the current revision for re-projection and the time of the cue, not transcription completion.
    package func resolveReference(_ cue: PointingReference, at time: ContinuousClock.Instant,
                                  revision: ReferenceRevision) throws -> ReferenceEvidence {
        try withReferenceScan(revision) { history, scan, _ in
            let evidence = try history.resolve(cue, at: time, now: .now, revision: revision, scan: scan)
            for target in [evidence.source, evidence.destination].compactMap({ $0 }) {
                guard referenceHit(target.ref, at: target.point) else { throw TargetRefusal.covered }
            }
            return evidence
        }
    }

    private func referenceHit(_ ref: Int, at point: CGPoint) -> Bool {
        #if DEBUG
        if let syntheticWindow { return syntheticWindow.hitTest?(ref, point) ?? true }
        #endif
        guard let element = handles[ref] else { return false }
        if let item = snapshots[ref], item.role == kAXRowRole, !spokenHints.isEmpty {
            guard readsText, readGate?.isConnected(to: self) == true, let window,
                  element.element(kAXWindowAttribute) == window, element.bool(kAXEnabledAttribute) != false,
                  Self.recordedFrame(element) == item.frame, currentName(element, role: item.role) == item.label,
                  path(element, through: window) == ancestry[ref] else { return false }
            return spokenHints.contains { hint in
                guard let leaf = hint.identity?.leaf(in: element) else { return false }
                return hit(leaf, point: point)
            }
        }
        return hit(element, point: point)
    }

    private func withReferenceScan<T>(_ revision: ReferenceRevision,
        _ body: (inout PointingHistory, DesktopObservation, VisualFrameBinding) throws -> T) throws -> T {
        // An event queued for a retired observation cannot invalidate the current points.
        guard referenceRevision == revision else { throw TargetRefusal.staleFrame }
        do {
            guard let (frame, _) = visualFrame, let stream = visualStream,
                  let scan = lastObservation, let display = frame.scope.display,
                  display.bounds.contains(frame.scope.bounds), display.scale.isFinite, display.scale > 0,
                  observedTarget == stream.target, stream.matches(frame, exactRevision: true) else {
                throw TargetRefusal.staleFrame
            }
            guard let scope = captureScope(), scope.invalidationReason(comparedTo: frame.scope) == nil,
                  scope.bounds == frame.scope.bounds, scope.display == display else { throw TargetRefusal.windowChanged }
            guard !WindowCaptureScope.containsSecureControl(in: scan.elements),
                  let fresh = currentControls(), !fresh.sensitive else { throw TargetRefusal.protectedContent }
            guard Self.describesSameControls(scan, fresh.observation) else { throw TargetRefusal.incompleteScan }
            var candidate = pointing
            let result = try body(&candidate, includingFinderRows(scan), frame)
            guard stream.matches(frame, exactRevision: true), referenceRevision == revision else {
                throw TargetRefusal.staleFrame
            }
            pointing = candidate
            return result
        } catch {
            pointing = PointingHistory()
            throw error
        }
    }

    /// Recovery does not carry forward a target from an incomplete scan.
    /// Check the new plan's button against its own complete scan and native hit test.
    package func recoveredButtonIsCurrent(_ ref: Int) -> Bool {
        guard let revision = referenceRevision else { return false }
        return (try? withReferenceScan(revision) { _, scan, frame in
            self.buttonHit(ref, in: scan, scope: frame.scope)
        }) == true
    }

    private func buttonHit(_ ref: Int, in scan: DesktopObservation, scope: WindowCaptureScope) -> Bool {
        let matches = scan.elements.filter { $0.ref == ref }
        guard matches.count == 1, let item = matches.first, item.enabled,
              item.ambiguous != true, !item.secure, item.frame.count == 4,
              item.frame.allSatisfy(\.isFinite), item.frame[2] > 0, item.frame[3] > 0 else { return false }
        let rect = CGRect(x: item.frame[0], y: item.frame[1], width: item.frame[2], height: item.frame[3])
        return scope.bounds.contains(rect) && referenceHit(ref, at: CGPoint(x: rect.midX, y: rect.midY))
    }

    /// Identifies the observation that a later picture belongs to.
    package var visualScopeID: UUID? { visualFrame?.1 == captureGeneration ? lastObservation?.scopeID : nil }

    /// A verified button press consumes its input frame. Sharing remains bound to the
    /// observed window and capture generation while that press is being verified.
    package var sharingObservationID: UUID? {
        guard !invalidated, !captureHeld, !scopeRevoked, !hasSensitiveContent else { return nil }
        return lastObservation?.scopeID
    }

    /// A later picture may stand in for the bound one only while the window still has the same
    /// controls and nothing private. Looks at Accessibility again without changing any reference.
    package func canReplaceVisualFrame(with frame: CapturedObservationFrame, stream: WindowFrameStream) -> Bool {
        let localRead = stream.beginLocalAXRead()
        var finished = false
        let ok = canShare(frame, stream: stream, baseline: visualFrame) { observation in
            finished = true
            stream.finishLocalAXRead(observation, read: localRead, frame: frame)
        }
        if !finished { stream.discardLocalAXRead(localRead) }
        return ok
    }

    /// A committed input can consume visualFrame. Keep only a read-only check against
    /// the original picture, without ever restoring it as an input target.
    package func actionFrameCheck(stream: WindowFrameStream) -> @MainActor (CapturedObservationFrame) -> Bool {
        let baseline = visualFrame
        return { [weak self] frame in
            self?.canShare(frame, stream: stream, baseline: baseline) == true
        }
    }

    private func canShare(_ frame: CapturedObservationFrame, stream: WindowFrameStream,
                          baseline: (VisualFrameBinding, UInt64)?,
                          onControls: ((DesktopObservation) -> Void)? = nil) -> Bool {
        func scopeIsCurrent() -> Bool {
            captureScope()?.invalidationReason(comparedTo: frame.scope) == nil && captureScope() != nil
        }
        guard canAdvance(to: frame, stream: stream, baseline: baseline), scopeIsCurrent(), let before = lastObservation,
              let fresh = currentControls() else { return false }
        onControls?(fresh.observation)
        guard !fresh.sensitive else { return false }
        return Self.describesSameControls(before, fresh.observation) && scopeIsCurrent()
            && canAdvance(to: frame, stream: stream, baseline: baseline)
    }

    private let taskReference = NativeTaskReference()

    package func dropTaskReference() { taskReference.revoke() }

    package func consumeReference(_ request: ReferenceRequest) -> Bool {
        taskReference.consume(request)
    }

    package func issueReference(_ action: DesktopAction, result: DesktopResult,
                                sharingCurrent: @escaping @MainActor () -> Bool) -> ReferenceCreation? {
        dropTaskReference()
        guard result.ok, result.verified, !result.partialChange, result.dispatchCertainty == .observedEffect,
              let owner = action.referenceOwner, let consent = generalConsent,
              let authority, authority.mode == .drive, let revision = authority.activeRevision,
              let scope = boundScope, let observation = lastObservation,
              observation.bundleID == scope.bundle, observation.scanStatus == "complete",
              !ActionRisk.isBrowser(scope.bundle) else { return nil }
        authority.taskReference = taskReference
        let surface = self.surface, app = self.app, window = self.window
        let live = VolatileLiveScope(appID: scope.bundle, windowID: scope.windowID, taskID: owner.task_id,
                                     scopeID: observation.scopeID, displayID: scope.display?.id, provider: owner.provider)
        let ref = action.element
        let element = ref.flatMap { handles[$0] }
        let chain = ref.flatMap { ancestry[$0] }
        let snapshot = ref.flatMap { snapshots[$0] }
        return taskReference.issue(owner, command: action.id, scope: live) {
            [weak self, binding, activeListTaskID, captureGeneration] in
            guard let self, !Task.isCancelled, authority.activeRevision == revision,
                  !authority.hasUnresolvedWrite, self.activeListTaskID == activeListTaskID,
                  self.binding == binding, self.captureGeneration == captureGeneration,
                  self.boundScope == scope, self.generalActions, consent(), sharingCurrent(),
                  !self.captureHeld, !self.scopeRevoked, !self.hasSensitiveContent,
                  !self.invalidated, !self.visualHold, !self.requiresHuman else { return false }
            #if DEBUG
            if let fixture = self.syntheticWindow {
                return fixture.scope == scope && !fixture.sensitive &&
                    Self.describesSameControls(observation, fixture.observation)
            }
            #endif
            guard let surface, surface.webArea == nil, let app, let window,
                  self.scopeID == live.scopeID, self.surface == surface,
                  self.window == window, self.app == app, app.isActive, app.processIdentifier == scope.pid,
                  app.bundleIdentifier == scope.bundle, AXIsProcessTrusted(),
                  self.scanStatus == .complete, self.activeLayer == nil, VerifiedTarget.resolve(scope) == scope,
                  self.bindingMatches(root: AXUIElementCreateApplication(scope.pid), window: window),
                  let fresh = self.rescanForReidentification(target: app, window: window, bundle: scope.bundle),
                  fresh.scope == scope, !fresh.sensitive, fresh.observation.scanStatus == "complete",
                  authority.activeRevision == revision, !authority.hasUnresolvedWrite else { return false }
            guard let ref else { return true }
            guard let element, let chain, !chain.isEmpty, let snapshot, snapshot.enabled,
                  !snapshot.secure, snapshot.ambiguous != true, !self.webFrames.contains(element),
                  self.handles[ref] == element, fresh.ancestries[ref] == chain,
                  fresh.unshaped[ref] == snapshot else { return false }
            return fresh.observation.elements.filter {
                $0.role == snapshot.role && $0.label == snapshot.label
            }.map(\.ref) == [ref]
        }
    }

    private func currentControls() -> (observation: DesktopObservation, sensitive: Bool)? {
        #if DEBUG
        if let syntheticWindow { return (syntheticWindow.observation, syntheticWindow.sensitive) }
        #endif
        guard let app, let window, let bundle = app.bundleIdentifier,
              let fresh = rescanForReidentification(target: app, window: window, bundle: bundle) else { return nil }
        return (fresh.observation, fresh.sensitive)
    }

    #if DEBUG
    /// Stands in for Accessibility in controller tests. Release builds always read the real window.
    struct SyntheticWindow {
        let target: DesktopTarget
        let scope: WindowCaptureScope
        var observation: DesktopObservation
        var sensitive = false
        var readScope: (@MainActor () -> WindowCaptureScope)?
        var motionReader: AXNodeReader<AXUIElement>?
        var motionScopeRead: ((AXUIElement, String) -> (AXError, CFTypeRef?))?
        var hitTest: (@MainActor (Int, CGPoint) -> Bool)?
        var openApp: (@MainActor (String) -> DesktopResult)?
        var reviewPress: (@MainActor (DesktopAction) async -> Bool)?
        /// Takes the place of the final input, once the permit, grant and authority have allowed it.
        var press: (@MainActor (DesktopAction) async -> DesktopResult)?
        var place: (@MainActor (DesktopAction, WindowHistory) -> DesktopResult)?
    }
    var syntheticWindow: SyntheticWindow?
    #endif

    static func describesSameControls(_ before: DesktopObservation, _ after: DesktopObservation) -> Bool {
        before.bundleID == after.bundleID && before.scopeID == after.scopeID
            && before.scanStatus == AXScanStatus.complete.rawValue && after.scanStatus == before.scanStatus
            && before.layer == after.layer && before.elements == after.elements
    }

    /// Keep the capture generation: the Brain accepted this picture for the same binding.
    package func replaceVisualFrame(with frame: CapturedObservationFrame, stream: WindowFrameStream) -> Bool {
        guard canAdvance(to: frame, stream: stream, baseline: visualFrame) else { return false }
        visualFrame = (VisualFrameBinding(frame, layoutRevision: stream.currentLayoutRevision), captureGeneration)
        gestureAppearance = GestureAppearance(frame, revision: stream.currentLayoutRevision)
        return true
    }

    private func canAdvance(to frame: CapturedObservationFrame, stream: WindowFrameStream,
                            baseline: (VisualFrameBinding, UInt64)?) -> Bool {
        guard let (bound, generation) = baseline, generation == captureGeneration, visualStream === stream,
              !captureHeld, !scopeRevoked, !invalidated, !visualHold, !requiresHuman, !hasSensitiveContent,
              mediaRequirement == .imageRequired, frame.scope == boundScope else { return false }
        return bound.canAdvance(to: frame, layoutRevision: stream.currentLayoutRevision)
    }

    /// Poll for an effect, never repeat the input. A missing or changed
    /// document, transient layer or unsafe scan ends the wait immediately.
    package func waitForLessonEffect(_ expected: String, replacing prior: String? = nil) async -> DesktopObservation? {
        await waitForLessonObservation { fresh in
            if let prior, fresh.bundleID != VerifiedTarget.photoshop {
                return !fresh.elements.contains(where: { $0.label == prior }) &&
                    VerifiedTarget.button(expected, in: fresh.elements).map { lessonGuidanceFrame(ref: $0.ref) != nil } == true
            }
            return fresh.elements.contains(where: { $0.label == expected })
        }
    }

    package func waitForLessonObservation(
        matching effect: (DesktopObservation) -> Bool
    ) async -> DesktopObservation? {
        guard let target = observedTarget, let document = lessonDocumentID, let scope = boundScope,
              let authority, let revision = authority.activeRevision else { return nil }
        let identity = scopeID
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return nil }
            guard authority.activeRevision == revision, DesktopTarget.foreground() == target,
                  let fresh = observe(matching: target, adaptiveLesson: scope.bundle != VerifiedTarget.photoshop),
                  fresh.scanStatus == AXScanStatus.complete.rawValue,
                  fresh.scopeID == identity, lessonDocumentID == document, boundScope == scope,
                  !hasSecureControl, !requiresHuman, activeLayer == nil,
                  DesktopTarget.foreground() == target, authority.activeRevision == revision else { return nil }
            if effect(fresh) { return fresh }
        } while .now < deadline
        return nil
    }

    package func prepareLessonPress(ref: Int, target: String, expect: String, reviewID: String,
                                    workflow: LessonWorkflow = .photoshop) -> Bool {
        preparedLesson = nil
        approvedLesson = nil
        guard authority?.mode == .drive, let revision = authority?.activeRevision,
              let scope = boundScope, let document = lessonDocumentID,
              VerifiedTarget.lesson(target: target, expect: expect, nonce: reviewID,
                                    workflow: workflow, bundle: scope.bundle),
              scanStatus == .complete, currentCaptureBinding.isActionable, activeLayer == nil,
              !visualHold, !invalidated, !requiresHuman, app?.isActive == true,
              let control = VerifiedTarget.button(target, in: Array(snapshots.values)),
              control.ref == ref, let handle = handles[ref],
              !snapshots.values.contains(where: { $0.label == expect }),
              workflow == .photoshop || nativeLessonControl(ref: ref),
              usedReviews.insert(reviewID).inserted else { return false }
        preparedLesson = LessonReview(control: control, handle: handle, workflow: workflow,
                                      scope: scope, identity: scopeID,
                                      observation: binding, document: document, expected: expect, nonce: reviewID,
                                      generation: captureGeneration, revision: revision, expires: .now + .seconds(60))
        return true
    }

    private func lessonMatches(_ review: LessonReview, _ action: DesktopAction) -> Bool {
        let ref = review.control.ref
        return review.expires > .now && review.revision == authority?.activeRevision &&
            review.observation != binding && review.generation < captureGeneration && review.scope == boundScope &&
            review.identity == scopeID && review.document == lessonDocumentID &&
            snapshots[ref] == review.control && handles[ref] == review.handle &&
            !snapshots.values.contains(where: { $0.label == review.expected }) &&
            (review.workflow == .photoshop || nativeLessonControl(ref: ref)) &&
            VerifiedTarget.matches(action, ref: ref, target: review.control.label,
                                   expect: review.expected, nonce: review.nonce,
                                   workflow: review.workflow, bundle: review.scope.bundle)
    }

    package func nativeLessonControl(ref: Int) -> Bool {
        guard lessonGuidanceFrame(ref: ref) != nil, let chain = ancestry[ref] else { return false }
        return VerifiedTarget.nativeLessonAncestry(chain.map { $0.string(kAXRoleAttribute) })
    }

    private func adaptiveLessonControl(ref: Int, in scope: WindowCaptureScope, manual: LessonWorkflow? = nil) -> Bool {
        guard scanStatus == .complete, let app, let window,
              let handle = handles[ref], let snapshot = snapshots[ref],
              handle.rawLabel == snapshot.label, handle.element(kAXWindowAttribute) == window,
              AXTreeCrawler.frameAttribute(window) == scope.bounds,
              let chain = path(handle, through: window), chain == ancestry[ref],
              VerifiedTarget.lessonGuidanceAncestry(chain.map { $0.string(kAXRoleAttribute) },
                                                    workflow: manual, bundle: scope.bundle) else { return false }
        if manual != nil {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            guard snapshot.focused == (root.element(kAXFocusedUIElementAttribute) == handle),
                  handle.bool(kAXEnabledAttribute) != false else { return false }
        }
        return chain.allSatisfy { element in
            var pid: pid_t = 0
            return AXUIElementGetPid(element, &pid) == .success && pid == app.processIdentifier &&
                !element.sensitive && !isTransient(element) && element.bool("AXHidden") != true
        }
    }

    package func approveLessonPress(_ action: DesktopAction) -> Bool {
        defer { preparedLesson = nil }
        approvedLesson = nil
        guard let review = preparedLesson, lessonMatches(review, action) else { return false }
        approvedLesson = (review, action)
        return true
    }

    private func visualTarget(_ action: DesktopAction) -> (AXElementSnapshot, CGPoint)? {
        guard let (frame, generation) = visualFrame, generation == captureGeneration,
              mediaRequirement == .imageRequired, frame.scope == boundScope, frame.scope.windowID > 0,
              let display = frame.scope.display, display.bounds.contains(frame.scope.bounds),
              action.permit?.frameSeq == Int(frame.seq), frame.seq > 0,
              let x = action.args.x, let y = action.args.y,
              let point = frame.scope.axPoint(fromImagePixel: CGPoint(x: x, y: y), imageSizePx: frame.imageSizePx),
              let button = VerifiedTarget.visual(action, at: point, elements: Array(snapshots.values))
        else { return nil }
        return (button, point)
    }

    private func hit(_ control: AXUIElement, point: CGPoint) -> Bool {
        var found: AXUIElement?
        return AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                                &found) == .success && found == control
    }

    /// Drive write to a referenced control whose frame has not moved.
    /// Returns a refresh refusal when something else is at the midpoint.
    private func refuseIfUnmovedCovered(
        _ element: AXUIElement, role: String, observed: [Double], kind: String,
        mode: BrainExecutionMode, window: AXUIElement
    ) -> DesktopResult? {
        let raw = AXTreeCrawler.frameAttribute(element)
        let frame = raw ?? .zero
        let boundsChanged = ReferenceCovering.boundsChanged(observed: observed, current: raw)
        let windowFrame = AXTreeCrawler.frameAttribute(window)
        guard ReferenceCovering.needsMidpoint(
            drive: mode == .drive, kind: kind, role: role, frame: frame,
            windowFrame: windowFrame, boundsChanged: boundsChanged
        ) else { return nil }
        guard !hit(element, point: CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
        return .refused(TargetRefusal.covered.message, refresh: true)
    }

    /// Four numbers when position and size both exist. A missing attribute is an
    /// empty list for every role. menuGeneral and shortcutGeneral record an
    /// enabled command in a closed menu this way, and the last read uses the same list.
    nonisolated static func recordedFrame(_ element: AXUIElement) -> [Double] {
        AXTreeCrawler.frameAttribute(element).map {
            [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)]
        } ?? []
    }

    /// After approval and pacing, before input. A stale notice or a cover refuses with a fresh look.
    private func coverHold(
        _ element: AXUIElement, role: String, observed: [Double], kind: String,
        mode: BrainExecutionMode, window: AXUIElement
    ) -> DesktopResult? {
        let stale = applyPinnedStale()
        let raw = AXTreeCrawler.frameAttribute(element)
        let frame = raw ?? .zero
        let boundsChanged = ReferenceCovering.boundsChanged(observed: observed, current: raw)
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let webControl = webFrames.contains(element)
        let frameChanged = !webFrames.matches(
            element, chain: path(element, through: window),
            tabs: selectedTabs, selected: { self.tabSelection($0, role: $0.string(kAXRoleAttribute)) },
            page: surface?.webArea, browser: ActionRisk.isBrowser(app?.bundleIdentifier ?? ""), children: children)
        if frameChanged { invalidated = true }
        let covered = !hit(element, point: point) || webFrames.clips(element, point: point)
        let staleDuringRead = webControl && applyPinnedStale()
        return ReferenceCovering.hold(
            stale: stale || frameChanged || staleDuringRead, drive: mode == .drive, kind: kind, role: role, frame: frame,
            windowFrame: AXTreeCrawler.frameAttribute(window), boundsChanged: boundsChanged,
            midpointCovered: covered, webControl: webControl
        )
    }

    private static func canopyOverlayPIDs() -> Set<pid_t> {
        Set(["dev.canopy.Canopy", "dev.canopy.FieldNotes"].flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier)
        })
    }

    private func releasePinnedWatch() {
        pinnedWatch?.stop()
        pinnedWatch = nil
    }

    /// One observer for the current task window. Re-arming clears stale without adding another.
    private func armPinnedWatch() {
        guard authority?.isActive == true, let app, let window, !app.isTerminated else {
            releasePinnedWatch()
            return
        }
        let pid = app.processIdentifier
        if pinnedWatch?.pinnedPID == pid, pinnedWatch?.isWatching(window) == true {
            pinnedWatch?.rearm()
            return
        }
        releasePinnedWatch()
        let authority = authority
        pinnedWatch = PinnedWindowWatch.install(
            pid: pid, window: window, browser: ActionRisk.isBrowser(app.bundleIdentifier ?? ""),
            overlayPIDs: Self.canopyOverlayPIDs(),
            ownAction: { authority?.hasUnresolvedWrite == true }
        )
    }

    /// Apply one coalesced notice. Own writes stay deferred so the task does not refresh itself forever.
    private func applyPinnedStale() -> Bool {
        guard authority?.isActive == true else {
            releasePinnedWatch()
            return false
        }
        guard let stamp = pinnedWatch?.takeStaleTimestamp(ownAction: authority?.hasUnresolvedWrite == true) else { return false }
        visualStream?.noteLocalWindowChange(at: stamp)
        invalidated = true
        clearReview()
        clearNewDocumentBinding()
        return true
    }

    public var currentCaptureBinding: CaptureGrantBinding {
        let omission: CaptureInvalidationReason?
        if scopeRevoked {
            omission = .scopeRevoked
        } else if captureHeld {
            omission = .captureHeld
        } else if hasSecureControl {
            omission = .secureControlDetected
        } else {
            omission = nil
        }
        let boundsArray = boundScope.map {
            [Double($0.bounds.minX), Double($0.bounds.minY), Double($0.bounds.width), Double($0.bounds.height)]
        }
        return CaptureGrantBinding(
            captureGeneration: captureGeneration,
            windowID: boundScope?.windowID == 0 ? nil : boundScope?.windowID,
            displayID: boundScope?.display?.id,
            displayScale: boundScope?.display?.scale,
            windowBounds: boundsArray,
            isHeld: captureHeld,
            isRevoked: scopeRevoked,
            hasSecureControl: hasSecureControl,
            mediaRequirement: mediaRequirement,
            omissionReason: omission
        )
    }

    @discardableResult
    public func bindObservationScope(
        _ scope: WindowCaptureScope,
        mediaRequirement: MediaRequirement = .axSufficient,
        hasSecureControl: Bool = false
    ) -> UInt64 {
        dropTaskReference()
        captureGeneration &+= 1
        boundScope = scope
        self.mediaRequirement = mediaRequirement
        self.hasSecureControl = hasSecureControl
        captureHeld = false
        scopeRevoked = false
        return captureGeneration
    }

    @discardableResult
    public func holdCapture() -> UInt64 {
        dropTaskReference()
        visualFrame = nil
        captureGeneration &+= 1
        captureHeld = true
        return captureGeneration
    }

    @discardableResult
    public func releaseCaptureHold(freshScope: WindowCaptureScope? = nil) -> UInt64 {
        captureGeneration &+= 1
        captureHeld = false
        if let freshScope {
            boundScope = freshScope
        }
        return captureGeneration
    }

    @discardableResult
    public func revokeCaptureScope() -> UInt64 {
        dropTaskReference()
        clearMailReview()
        requestedView.clear()
        visualFrame = nil
        captureGeneration &+= 1
        scopeRevoked = true
        boundScope = nil
        return captureGeneration
    }

    public func invalidateIfScopeChanged(currentScope: WindowCaptureScope) -> CaptureInvalidationReason? {
        guard let boundScope else { return .scopeRevoked }
        if let reason = boundScope.invalidationReason(comparedTo: currentScope) {
            clearMailReview()
            requestedView.clear()
            captureGeneration &+= 1
            if reason == .scopeRevoked {
                scopeRevoked = true
            }
            self.boundScope = nil
            return reason
        }
        return nil
    }

    public func captureScope() -> WindowCaptureScope? {
        visualHold ? nil : verifiedWindowScope()
    }

    private func verifiedWindowScope() -> WindowCaptureScope? {
        #if DEBUG
        if let syntheticWindow { return captureHeld || scopeRevoked || invalidated ? nil : syntheticWindow.scope }
        #endif
        guard !requiresHuman, !captureHeld, !scopeRevoked, !hasSensitiveContent, !invalidated, let app, let window, let bundle = app.bundleIdentifier, !app.isTerminated,
              documentMatches(window), bindingMatches(root: AXUIElementCreateApplication(app.processIdentifier), window: window)
        else { return nil }
        return WindowCaptureScope.focused(pid: app.processIdentifier, bundle: bundle, observedWindow: window)
    }

    // A fresh local identity on every binding also retires guidance when an
    // editor reuses a window for another document. Never put this on the wire.
    private var binding = UUID()

    /// Passive checks only validate the observed handle. They must never call
    /// observe(), rebind action references or satisfy interruption recovery.
    public func overlayTarget(background: Bool) -> (identity: UUID, frame: CGRect)? {
        guard let app, let window, !app.isTerminated, !app.isHidden,
              background || app.isActive else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        guard let current = root.element(kAXFocusedWindowAttribute), current == window else { return nil }
        AXUIElementSetMessagingTimeout(current, 0.04)
        guard current.bool(kAXMinimizedAttribute) == false,
              let frame = AXTreeCrawler.frameAttribute(current) else { return nil }
        return (binding, frame)
    }

    /// Polling must keep working while an edit review holds capture.
    private func statusFrame(_ snapshot: AXElementSnapshot, handle: AXUIElement, window: AXUIElement) -> CGRect? {
        guard !handle.sensitive, let chain = path(handle, through: window), chain == ancestry[snapshot.ref],
              chain.allSatisfy({ $0.bool("AXHidden") != true }),
              let frame = AXTreeCrawler.frameAttribute(handle),
              AXTreeCrawler.frameAttribute(window)?.intersects(frame) == true,
              VerifiedTarget.status(snapshot, value: handle.string(kAXValueAttribute),
                                    roles: chain.map { $0.string(kAXRoleAttribute) }, frame: frame) else { return nil }
        return frame
    }

    /// Reject a control that moved or changed while the planner was running.
    public func guidanceFrame(ref: Int) -> CGRect? {
        guard !invalidated, !visualHold, let handle = handles[ref], let snapshot = snapshots[ref],
              snapshot.ambiguous != true, let app, let window,
              bindingMatches(root: AXUIElementCreateApplication(app.processIdentifier), window: window) else { return nil }
        if snapshot.role == kAXStaticTextRole {
            guard lessonStatusVerified, lessonDocumentID != nil, app.isActive, activeLayer == nil,
                  currentCaptureBinding.isActionable, let scope = boundScope,
                  VerifiedTarget.resolve(scope) == scope, AXTreeCrawler.frameAttribute(window) == scope.bounds,
                  let frame = statusFrame(snapshot, handle: handle, window: window),
                  scope.bounds.intersects(frame) else { return nil }
            return frame
        }
        guard let chain = path(handle, through: activeLayer ?? window), chain == ancestry[ref],
              !handle.sensitive, handle.string(kAXRoleAttribute) == snapshot.role,
              let frame = AXTreeCrawler.frameAttribute(handle),
              snapshot.frame == [frame.minX, frame.minY, frame.width, frame.height],
              displayLabel(currentName(handle, role: snapshot.role)) == snapshot.label else { return nil }
        if app.bundleIdentifier == VerifiedTarget.photoshop, snapshot.role == kAXButtonRole {
            guard app.isActive, let scope = boundScope, VerifiedTarget.resolve(scope) == scope,
                  AXTreeCrawler.frameAttribute(window) == scope.bounds, scope.bounds.contains(frame),
                  handle.bool(kAXEnabledAttribute) == true, chain.allSatisfy({ $0.bool("AXHidden") != true })
            else { return nil }
        }
        return frame
    }

    /// Verified live control identity for an enabled, non-sensitive Guide highlight.
    /// Returns nil if the control moved, changed, is obscured/ambiguous, or cannot be read safely.
    package func guidanceControl(ref: Int) -> GroundedGuideControl? {
        guard activeLayer == nil,
              let target = observedTarget, let window, target.window != nil,
              let frame = guidanceFrame(ref: ref),
              let handle = handles[ref], let snapshot = snapshots[ref],
              let chain = ancestry[ref],
              snapshot.enabled, !snapshot.secure, snapshot.ambiguous != true,
              snapshot.role != kAXStaticTextRole,
              handle.bool(kAXEnabledAttribute) == true,
              !ActionRisk.disguised(snapshot.label),
              !AXControlPolicy.humanCheck(in: snapshot.label),
              !ScreenSecrets.blocksLabel(snapshot.label, words: true) else { return nil }
        let label = snapshot.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        let fullName = fullNames[ref] ?? handle.rawLabel
        let expectedRole = snapshot.role
        let expectedLabel = snapshot.label
        let expectedGroup = sameLabel[ref]
        let filter = self.filter
        let bundle = target.bundle
        return GroundedGuideControl(
            target: target,
            label: label,
            role: expectedRole,
            frame: frame,
            verifier: { currentTarget in
                guard currentTarget == target,
                      let liveWindow = currentTarget.window,
                      CFEqual(liveWindow, window),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return false }
                let appElement = AXUIElementCreateApplication(target.pid)
                guard let focused = appElement.element(kAXFocusedWindowAttribute),
                      CFEqual(focused, window) else { return false }
                guard !handle.sensitive,
                      handle.bool(kAXEnabledAttribute) == true,
                      handle.string(kAXRoleAttribute) == expectedRole,
                      AXTreeCrawler.frameAttribute(handle) == frame,
                      handle.rawLabel == fullName else { return false }
                var liveChain: [AXUIElement] = []
                var cursor: AXUIElement? = handle
                while let node = cursor, liveChain.count < AXAncestry.limit, !liveChain.contains(node) {
                    AXUIElementSetMessagingTimeout(node, 0.04)
                    guard node.bool("AXHidden") != true else { return false }
                    liveChain.append(node)
                    if CFEqual(node, window) { break }
                    cursor = node.element(kAXParentAttribute)
                }
                guard liveChain == chain else { return false }
                let deadline = ContinuousClock.now + .milliseconds(700)
                let budget = AXReadBudget(deadline: deadline)
                let cache = AXReadCache<AXUIElement>.window()
                let scan = AXWindowScan.again(
                    window,
                    bundle: bundle,
                    limit: Self.generalScanLimit,
                    reader: budget.limiting(Self.liveReader(cache)),
                    label: { budget.available ? filter.axDisplayLabel(cache.rawLabel($0)) : "" },
                    withinBudget: { budget.available }
                )
                return budget.available && scan.keepsGuide(handle, named: expectedLabel, group: expectedGroup)
            },
            handleMatcher: { candidate in
                CFEqual(candidate, handle)
            }
        )
    }

    package func matchesGroundedControl(ref: Int, control: GroundedGuideControl) -> Bool {
        guard let live = handles[ref] else { return false }
        return control.matchesHandle(live)
    }

    package func lessonObservation(_ observation: DesktopObservation, workflow: LessonWorkflow?) -> DesktopObservation {
        guard workflow == .formField, !hasSecureControl, !requiresHuman else { return observation }
        let elements = observation.elements.filter { element in
            guard element.role == "AXTextField", !element.secure else { return true }
            return ancestry[element.ref]?.contains(where: { $0.string(kAXRoleAttribute) == "AXWebArea" }) == true
        }
        return DesktopObservation(bundleID: observation.bundleID, elements: elements, scopeID: observation.scopeID,
                                  scanStatus: observation.scanStatus, layer: observation.layer)
    }

    package func lessonGuidanceFrame(ref: Int, workflow: LessonWorkflow? = nil) -> CGRect? {
        guard let frame = guidanceFrame(ref: ref), let scope = boundScope,
              app?.isActive == true, activeLayer == nil, !requiresHuman,
              currentCaptureBinding.isActionable, scope.bounds.contains(frame) else { return nil }
        if snapshots[ref]?.role == kAXButtonRole {
            guard let handle = handles[ref], handle.bool(kAXEnabledAttribute) == true else { return nil }
        }
        guard scope.bundle == VerifiedTarget.photoshop ||
                adaptiveLessonControl(ref: ref, in: scope, manual: workflow?.isManualPack == true ? workflow : nil)
        else { return nil }
        return frame
    }

    public var observedTarget: DesktopTarget? {
        #if DEBUG
        if let syntheticWindow { return syntheticWindow.target }
        #endif
        guard let app, !app.isTerminated, let bundle = app.bundleIdentifier else { return nil }
        return DesktopTarget(pid: app.processIdentifier, bundle: bundle, window: window)
    }

    /// Passive identity only. Opening Diagnostics must not query AX or renew an invalidated observation.
    package func diagnosticObservation(background: Bool) -> DesktopTarget? {
        guard !invalidated, !visualHold, !scopeRevoked, window != nil,
              let app, background || app.isActive else { return nil }
        return observedTarget
    }

    public func targetAfter(_ action: DesktopAction, result: DesktopResult) -> DesktopTarget? {
        if action.kind == "display_focus", result.verified {
            return manipulationDestination
        }
        if action.kind == "new_document", result.verified {
            guard let createdDocument, let app, let bundle = app.bundleIdentifier else { return nil }
            return DesktopTarget(pid: app.processIdentifier, bundle: bundle, window: createdDocument.window)
        }
        guard action.kind == "open", result.verified else { return observedTarget }
        guard let name = action.args.target, let next = DesktopTarget.foreground(),
              DesktopAppLauncher.applications[name.lowercased()] == next.bundle else { return nil }
        return next
    }

    public func observe(bundleID: String? = nil, mediaRequirement: MediaRequirement = .axSufficient,
                        matching expected: DesktopTarget? = nil, allowWindowChange: Bool = false,
                        adaptiveLesson: Bool = false, sessionID: String? = nil,
                        after commandID: String? = nil) -> DesktopObservation? {
        // Even a failed or incomplete first scan consumes the opportunity.
        let pendingDocument = DocumentBlankness.Pending.take(&documentRefusal)
        let previousMailWindow = window
        defer { refreshMailReview(previousWindow: previousMailWindow) }
        // Losing a visual binding normally retires every point. Only a complete
        // same-surface rescan followed by a newer bound frame can carry it forward.
        let before = lastObservation
        let prior = visualFrame?.0
        var pending = pointing
        defer {
            if !pending.isEmpty, mediaRequirement == .imageRequired, !allowWindowChange,
               !hasSensitiveContent, !visualHold, !requiresHuman {
                let current = lastObservationScope?.revalidatedAXScope(
                    previous: prior?.scope, sameWindow: visualStream?.target == observedTarget,
                    sameSurface: before?.scopeID == lastObservation?.scopeID)
                pending.rescan(from: before, to: lastObservation, frame: prior, currentScope: current)
                pointing = pending
            }
        }
        self.mediaRequirement = mediaRequirement
        visualFrame = nil
        lessonStatusVerified = false
        requestedView.clear()
        dropTaskReference()
        binding = UUID()
        captureGeneration &+= 1
        // A web reference belongs to this observation only, even if AX
        // later reuses the handle outside the page.
        let previousHandles = handles.filter { !webFrames.contains($0.value) }
        let previousLayer = activeLayer
        let previousScope = surface
        let previousScopeID = scopeID
        let previousCapture = mediaRequirement == .axSufficient && !captureHeld && !scopeRevoked
            && !hasSecureControl && !visualHold && !allowWindowChange ? boundScope : nil
        let previousTabs = selectedTabs
        invalidated = false
        activeLayer = nil
        layerPath = nil
        layerFrame = nil
        layerStatus = .unavailable
        scanStatus = .unavailable
        selectionContainers.removeAll()
        ancestry.removeAll()
        webFrames = WebFrameReferences()
        selectedTabs.removeAll()
        requiresHuman = false
        hasSecureControl = false
        hasSensitiveWord = false
        sameLabel.removeAll()
        scopeRevoked = false
        boundScope = nil
        lastObservation = nil
        lastObservationScope = nil
        let previousSnapshots = snapshots
        handles.removeAll()
        evidenceRefs.removeAll()
        let readTask = readGate?.task
        states.removeAll()
        presentationStates.removeAll()
        snapshots.removeAll()
        fullNames.removeAll()
        app = nil
        window = nil
        focused = nil
        releasePinnedWatch()
        #if DEBUG
        if let syntheticWindow {
            guard expected == nil || expected == syntheticWindow.target else { return nil }
            lastObservation = syntheticWindow.observation
            boundScope = syntheticWindow.readScope?()
            lastObservationScope = boundScope ?? syntheticWindow.scope
            return syntheticWindow.observation
        }
        #endif
        let target: NSRunningApplication?
        if let expected {
            target = NSRunningApplication(processIdentifier: expected.pid)
        } else if let bundleID {
            let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { requiredPID == nil || requiredPID == $0.processIdentifier }
            target = matches.count == 1 ? matches.first : nil
        } else {
            target = NSWorkspace.shared.frontmostApplication
        }
        guard let target, !target.isTerminated, let bundle = target.bundleIdentifier,
              DesktopTarget(pid: target.processIdentifier, bundle: bundle, window: nil) != nil,
              expected == nil || expected?.bundle == bundle, bundleID == nil || bundleID == bundle,
              requiredPID == nil || target.processIdentifier == requiredPID else { return nil }
        let identity = DesktopObservation(bundleID: bundle, elements: [], scopeID: UUID(),
                                          scanStatus: AXScanStatus.unavailable.rawValue, layer: nil)
        app = target
        guard AXIsProcessTrusted() else {
            return requiredDocument == nil && expected?.window == nil ? identity : nil
        }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        let currentWindow = root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)
        guard expected == nil || allowWindowChange || currentWindow == expected?.window else {
            app = nil
            return nil
        }
        guard let win = currentWindow else {
            return requiredDocument == nil ? identity : nil
        }
        guard documentMatches(win) else { return nil }
        window = win
        defer { armPinnedWatch() }
        focused = root.element(kAXFocusedUIElementAttribute)
        let current = readSurface(root: root, window: win, pid: target.processIdentifier)
        surface = current
        if previousScope != current { scopeID = UUID() }
        let started = ContinuousClock.now
        let deadline = started + .milliseconds(generalActions ? 700 : 450)
        // Looking for more form controls must leave time to check their names.
        let discovery = started + .milliseconds(generalActions ? 400 : 160)
        let growth = started + .milliseconds(300)
        let cache = AXReadCache.window()
        let scanLimit = generalActions ? Self.generalScanLimit : 160
        func readTree(_ node: AXUIElement) -> AXTraversal<AXUIElement> {
            // Fetch each node here, so the time it takes counts against growth.
            AXTraversal.scanForForms(node, limit: scanLimit, base: Self.generalScanBase, withinBudget: { .now < deadline },
                                     withinGrowth: { .now < growth }, withinDiscovery: { .now < discovery },
                                     role: { cache.string($0, kAXRoleAttribute) }, children: { node, limit in
                                         _ = cache.fact(node, kAXRoleAttribute)
                                         return self.children(node, limit: limit)
                                     })
        }
        let scan = readTree(win)
        let layer = transientLayer(root: root, window: win, observed: scan, deadline: deadline, cache: cache)
        activeLayer = layer.0
        if let activeLayer {
            layerPath = path(activeLayer, through: win)
            layerFrame = AXTreeCrawler.frameAttribute(activeLayer)
        }
        layerStatus = layer.1
        let selectedScan: AXTraversal<AXUIElement>
        if let active = layer.0, scan.nodes.first != active {
            selectedScan = readTree(active)
        } else {
            selectedScan = scan
        }
        func unavailableScan() -> DesktopObservation {
            hasSecureControl = true
            scanStatus = .unavailable
            boundScope = nil
            handles.removeAll()
            snapshots.removeAll()
            fullNames.removeAll()
            return .init(bundleID: bundle, elements: [], scanStatus: AXScanStatus.unavailable.rawValue)
        }
        let budget = AXReadBudget(deadline: generalActions ? deadline : nil)
        for element in scan.nodes {
            guard budget.available else { return unavailableScan() }
            let role = cache.string(element, kAXRoleAttribute)
            guard role == "AXTab" || cache.string(element, kAXSubroleAttribute) == "AXTabButton" else { continue }
            if let selected = tabSelection(element, role: role) {
                selectedTabs[element] = selected
            }
        }
        if previousScope == current && selectedTabs.contains(where: { tab, selected in
            previousTabs[tab].map { $0 != selected } == true
        }) { scopeID = UUID() }
        let found = AXWindowScan(selectedScan, root: layer.1 != .ambiguous ? layer.0 ?? win : nil, bundle: bundle,
                                 general: generalActions, reader: budget.limiting(reader(cache)),
                                 label: { budget.available ? self.displayLabel(cache.rawLabel($0)) : "" },
                                 withinBudget: { .now < deadline })
        guard budget.available else { return unavailableScan() }
        if let withheld = found.privateWindow {
            hasSecureControl = true
            scanStatus = .unavailable
            boundScope = nil
            return withheld
        }
        // The Brain reads at most this many. Names are still compared across all.
        let allControls = found.controls
        let controls = AXFormRank.choose(allControls, limit: Self.generalControlLimit, focused: focused,
                                         role: { cache.string($0, kAXRoleAttribute) })
        hasSensitiveWord = !found.worded.isEmpty
        let status = found.status(listing: controls.count, layer: layer.1)
        scanStatus = status
        selectionContainers = found.collections
        let layerRole = activeLayer?.string(kAXRoleAttribute)
        let sameContext = previousScope == current && previousTabs == selectedTabs && previousLayer == layer.0
        func reference(for element: AXUIElement, role: String, label: String) -> Int {
            if let chain = found.chains[element] {
                webFrames.record(element, chain: chain + (layerPath.map { Array($0.dropFirst()) } ?? []),
                                 cache: cache, tabs: selectedTabs, page: current.webArea,
                                 browser: ActionRisk.isBrowser(bundle), children: children)
            }
            if !webFrames.contains(element),
               let previous = VerifiedTarget.previousReference(for: element, role: role, label: label,
                sameContext: sameContext, handles: previousHandles, snapshots: previousSnapshots) {
                return previous
            }
            defer { nextReference += 1 }
            return nextReference
        }
        var elements: [AXElementSnapshot] = []
        for finding in found.findings {
            guard budget.available else { return unavailableScan() }
            let element: AXUIElement
            switch finding {
            case .blocked:
                hasSecureControl = true
                continue
            case .human(let node), .other(let node), .control(let node): element = node
            }
            let role = cache.string(element, kAXRoleAttribute)
            if case .human = finding {
                requiresHuman = true
                hasSecureControl = true
                let marker = AXElementSnapshot(ref: nextReference, role: role, label: "Human verification",
                                               frame: [0, 0, 0, 0], enabled: false)
                nextReference += 1
                return .init(bundleID: bundle, elements: [marker], scopeID: scopeID, scanStatus: status.rawValue, layer: layerRole)
            }
            if bundle == VerifiedTarget.photoshop, role == kAXStaticTextRole,
               element.string(kAXValueAttribute) == "Background Removed",
               let chain = path(element, through: win),
               VerifiedTarget.statusPath(chain.map { $0.string(kAXRoleAttribute) }),
               chain.allSatisfy({ $0.bool("AXHidden") != true }),
               let frame = AXTreeCrawler.frameAttribute(element), !frame.isEmpty,
               AXTreeCrawler.frameAttribute(win)?.intersects(frame) == true {
                let ref = reference(for: element, role: role, label: "Background Removed")
                let marker = AXElementSnapshot(ref: ref, role: role, label: "Background Removed",
                                               frame: [frame.minX, frame.minY, frame.width, frame.height], enabled: false)
                snapshots[ref] = marker
                handles[ref] = element
                ancestry[ref] = chain
                elements.append(marker)
            }
            if controls.contains(element) {
                let frame = cache.frame(element) ?? .zero
                let raw = cache.rawLabel(element)
                guard !generalActions || raw.isEmpty || WindowCaptureScope.allowsText(raw, words: !found.worded.contains(element))
                else { return unavailableScan() }
                let name = displayLabel(raw)
                let ref = reference(for: element, role: role, label: name)
                if generalActions { fullNames[ref] = raw }
                let group = found.groups[name]
                var snapshot = AXElementSnapshot(
                    ref: ref, role: role, label: name,
                    frame: [frame.minX, frame.minY, frame.width, frame.height],
                    enabled: webFrames.enabled(element) && cache.bool(element, kAXEnabledAttribute) != false,
                    focused: element == focused,
                    ambiguous: group != nil
                )
                if generalActions, let group {
                    snapshot.sameLabel = group.place(of: element)
                    sameLabel[ref] = group
                }
                handles[ref] = element
                ancestry[ref] = found.chains[element]
                snapshots[ref] = snapshot
                if !name.isEmpty {
                    presentationStates[ref] = AXPresentationControls.state(element, role: role)
                }
                let radioTab = role == kAXRadioButtonRole && cache.string(element, kAXSubroleAttribute) == "AXTabButton"
                if role == kAXCheckBoxRole || (role == kAXRadioButtonRole && !radioTab) {
                    states[ref] = element.binaryState
                }
                // Unreadable or unsupported tabs still separate their neighbors.
                elements.append(Self.shapeWireSnapshot(
                    snapshot,
                    role: role,
                    subrole: cache.string(element, kAXSubroleAttribute),
                    presentationState: presentationStates[ref]
                ))
            }
        }
        guard budget.available else { return unavailableScan() }
        if found.blocked { hasSecureControl = true }
        // Later checks compare controls with controls, so rows are kept apart.
        let controlsOnly = elements
        let reading = readScreen(selectedScan, root: layer.1 != .ambiguous ? layer.0 ?? win : nil,
                                 judged: found.allowsScreenText, task: readTask, deadline: deadline, reader: reader(cache),
                                 elements: &elements, reference: reference)
        // Without a scope there is no image of this window.
        if !requiresHuman, !hasSensitiveContent {
            let fresh = WindowCaptureScope.focused(pid: target.processIdentifier, bundle: bundle, observedWindow: win)
            boundScope = fresh?.revalidatedAXScope(
                previous: previousCapture,
                sameWindow: expected?.window == win && previousScope?.window == win,
                sameSurface: scopeID == previousScopeID && previousScope == current && previousTabs == selectedTabs
            )
        }
        if bundle == VerifiedTarget.photoshop, let scope = boundScope {
            boundScope = VerifiedTarget.resolve(scope)
            lessonStatusVerified = lessonDocumentID != nil && !visualHold && status == .complete &&
                elements.filter { $0.role == kAXStaticTextRole && $0.label == "Background Removed" }.count == 1
        } else if adaptiveLesson, mediaRequirement == .axSufficient, let scope = boundScope, scope.windowID == 0,
                  let resolved = VerifiedTarget.adaptiveAXScope(scope) {
            boundScope = resolved
        }
        // Optional detail with its own short allowance. It never costs the observation.
        let selections: [AXSelection]
        if generalActions, !visualHold, !requiresHuman, !hasSensitiveContent {
            let allowance = min(deadline, .now + .milliseconds(120))
            selections = found.selections(reader: reader(cache), withinBudget: { .now < allowance && !Task.isCancelled })
        } else {
            selections = []
        }
        var observation = DesktopObservation(bundleID: bundle, elements: visualHold ? [] : elements, scopeID: scopeID,
                                             scanStatus: (visualHold ? AXScanStatus.unavailable : status).rawValue, layer: layerRole,
                                             reading: visualHold ? .off : reading, selections: selections)
        if !visualHold {
            lastObservation = DesktopObservation(bundleID: bundle, elements: controlsOnly, scopeID: scopeID,
                                                 scanStatus: status.rawValue, layer: layerRole)
            lastObservationScope = boundScope
            if let pendingDocument, pendingDocument.refusal.matches(sessionID: sessionID, commandID: commandID),
               let scan = documentScan(pendingDocument.refusal.before.origin, editor: pendingDocument.editor) {
                observation.documentBlankness = pendingDocument.refusal.checked(in: scan) {
                    NewDocumentAction.blankDocument(win, field: pendingDocument.editor.field, root: root,
                                                    pid: target.processIdentifier)
                        && observationCurrent(scan.binding) && authority?.activeRevision == scan.origin.revision
                        && authority?.hasUnresolvedWrite == false && !Task.isCancelled
                }
            }
        }
        return observation
    }

    /// Re-identify a control that moved after observation without rotating
    /// the executor's binding or capture generation. Returns `.failure(.covered)`
    /// when a hit-test shows another element covers the control.
    static func resolveMovedControl(
        ref: Int,
        original: DesktopObservation?,
        current: DesktopObservation?,
        originalScope: WindowCaptureScope?,
        currentScope: WindowCaptureScope?,
        isCovered: () -> Bool
    ) -> Result<AXElementSnapshot, TargetRefusal> {
        guard let original, let current, let originalScope, let currentScope else {
            return .failure(.unavailable)
        }
        let matched = VerifiedTarget.reidentify(
            ref: ref, from: original, in: current,
            originalScope: originalScope, currentScope: currentScope
        )
        guard case .success(let snapshot) = matched else {
            return matched
        }
        if isCovered() {
            return .failure(.covered)
        }
        return .success(snapshot)
    }

    static func shapeWireSnapshot(
        _ snapshot: AXElementSnapshot,
        role: String,
        subrole: String,
        presentationState: AXPresentationControls.State?
    ) -> AXElementSnapshot {
        let radioTab = role == kAXRadioButtonRole && subrole == "AXTabButton"
        let wire = radioTab ? snapshot.asTab : snapshot
        return presentationState?.shortcutObservation(wire) ?? wire
    }

    static func reidentificationObservation<Node: Hashable>(
        from found: AXWindowScan<Node>,
        layerStatus: AXScanStatus,
        bundle: String,
        scopeID: UUID,
        layerRole: String?,
        general: Bool,
        controlLimit: Int,
        roleOf: (Node) -> String,
        subroleOf: (Node) -> String,
        rawLabelOf: (Node) -> String,
        displayLabelOf: (String) -> String,
        frameOf: (Node) -> CGRect,
        enabledOf: (Node) -> Bool,
        focusedOf: (Node) -> Bool,
        presentationStateOf: (Node, String) -> AXPresentationControls.State?,
        referenceFor: (Node, String, String) -> Int,
        recordUnshaped: ((AXElementSnapshot) -> Void)? = nil
    ) -> DesktopObservation? {
        guard found.privateWindow == nil, !found.human, !found.blocked else { return nil }
        let allControls = found.controls
        let controls = Array(allControls.prefix(controlLimit))
        let status = found.status(listing: controls.count, layer: layerStatus)
        guard status == .complete else { return nil }
        let controlSet = Set(controls)
        var elements: [AXElementSnapshot] = []
        for finding in found.findings {
            let node: Node
            switch finding {
            case .blocked, .human:
                return nil
            case .other:
                continue
            case .control(let control):
                node = control
            }
            guard controlSet.contains(node) else { continue }
            let raw = rawLabelOf(node)
            guard !general || raw.isEmpty || WindowCaptureScope.allowsText(raw, words: !found.worded.contains(node))
            else { return nil }
            let role = roleOf(node)
            let name = displayLabelOf(raw)
            let ref = referenceFor(node, role, name)
            let elFrame = frameOf(node)
            let group = found.groups[name]
            var snapshot = AXElementSnapshot(
                ref: ref,
                role: role,
                label: name,
                frame: [elFrame.minX, elFrame.minY, elFrame.width, elFrame.height],
                enabled: enabledOf(node),
                focused: focusedOf(node),
                ambiguous: group != nil
            )
            if general, let group {
                snapshot.sameLabel = group.place(of: node)
            }
            recordUnshaped?(snapshot)
            elements.append(shapeWireSnapshot(
                snapshot,
                role: role,
                subrole: subroleOf(node),
                presentationState: name.isEmpty ? nil : presentationStateOf(node, role)
            ))
        }
        return DesktopObservation(
            bundleID: bundle,
            elements: elements,
            scopeID: scopeID,
            scanStatus: status.rawValue,
            layer: layerRole
        )
    }

    private func rescanForReidentification(
        target: NSRunningApplication,
        window win: AXUIElement,
        bundle: String
    ) -> (observation: DesktopObservation, scope: WindowCaptureScope,
          unshaped: [Int: AXElementSnapshot], ancestries: [Int: [AXUIElement]], sensitive: Bool)? {
        guard !requiresHuman, !visualHold, layerStatus == .complete,
              let currentBounds = AXTreeCrawler.frameAttribute(win) else { return nil }
        let currentDisplay = DisplayGeometry.containing(windowBounds: currentBounds,
                                                        in: WindowDisplay.currentDisplayGeometries())
        let scopeIDWindow = boundScope?.windowID ?? 0
        let currentScope = WindowCaptureScope(
            pid: target.processIdentifier,
            bundle: bundle,
            windowID: scopeIDWindow,
            bounds: currentBounds,
            display: currentDisplay
        )
        let deadline = ContinuousClock.now + .milliseconds(generalActions ? 700 : 450)
        let scanLimit = generalActions ? Self.generalScanLimit : 160
        let rootNode = activeLayer ?? win
        let scan = AXTraversal.scan([rootNode], limit: scanLimit, withinBudget: { .now < deadline }, children: children)
        guard scan.status == .complete else { return nil }
        let budget = AXReadBudget(deadline: generalActions ? deadline : nil)
        let cache = AXReadCache.window()
        let found = AXWindowScan(scan, root: rootNode, bundle: bundle,
                                 general: generalActions, reader: budget.limiting(reader(cache)),
                                 label: { budget.available ? self.displayLabel(cache.rawLabel($0)) : "" },
                                 withinBudget: { .now < deadline })
        guard budget.available else { return nil }
        let roleLayer = activeLayer.map { $0.string(kAXRoleAttribute) }
        var ancestries: [Int: [AXUIElement]] = [:]
        var unshaped: [Int: AXElementSnapshot] = [:]
        var nextLocalRef = max(nextReference, (snapshots.keys.max() ?? 0) + 1)
        guard let observation = Self.reidentificationObservation(
            from: found,
            layerStatus: layerStatus,
            bundle: bundle,
            scopeID: scopeID,
            layerRole: roleLayer,
            general: generalActions,
            controlLimit: Self.generalControlLimit,
            roleOf: { cache.string($0, kAXRoleAttribute) },
            subroleOf: { cache.string($0, kAXSubroleAttribute) },
            rawLabelOf: { cache.rawLabel($0) },
            displayLabelOf: { self.displayLabel($0) },
            frameOf: { cache.frame($0) ?? .zero },
            enabledOf: { cache.bool($0, kAXEnabledAttribute) != false },
            focusedOf: { $0 == self.focused },
            presentationStateOf: { AXPresentationControls.state($0, role: $1) },
            referenceFor: { element, role, name in
                let ref: Int
                if let existing = VerifiedTarget.previousReference(
                    for: element, role: role, label: name, sameContext: true,
                    handles: self.handles, snapshots: self.snapshots
                ) {
                    ref = existing
                } else {
                    ref = nextLocalRef
                    nextLocalRef += 1
                }
                ancestries[ref] = found.chains[element]
                return ref
            },
            recordUnshaped: { snapshot in
                unshaped[snapshot.ref] = snapshot
            }
        ) else { return nil }
        return (observation, currentScope, unshaped, ancestries, !found.worded.isEmpty)
    }

    private static func readChildren(_ element: AXUIElement, limit: Int) -> (nodes: [AXUIElement], status: AXScanStatus) {
        AXUIElementSetMessagingTimeout(element, 0.04)
        var count: CFIndex = 0
        let result = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
        if result == .noValue || result == .attributeUnsupported {
            let container = ["AXWindow", "AXSheet", "AXDialog", "AXMenu", "AXPopover", "AXWebArea",
                             "AXGroup", "AXScrollArea"].contains(element.string(kAXRoleAttribute))
            return ([], container ? .unavailable : .complete)
        }
        guard result == .success else { return ([], .unavailable) }
        guard count > 0, limit > 0 else { return ([], count > 0 ? .truncated : .complete) }
        var values: CFArray?
        let read = AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0,
                                                 min(limit, count), &values)
        guard read == .success, let nodes = values as? [AXUIElement], nodes.count == min(limit, count)
        else { return ([], .unavailable) }
        return (nodes, count > limit ? .truncated : .complete)
    }

    private func children(_ element: AXUIElement, limit: Int) -> (nodes: [AXUIElement], status: AXScanStatus) {
        Self.readChildren(element, limit: limit)
    }

    private static func liveReader(_ cache: AXReadCache<AXUIElement>) -> AXNodeReader<AXUIElement> {
        .init(text: { cache.string($0, $1) }, frame: { cache.frame($0) },
              parent: { cache.element($0, kAXParentAttribute) }, children: Self.readChildren, acceptsText: { $0.acceptsText },
              selected: { Self.selected($0, attribute: $1, limit: $2) })
    }

    private func reader(_ cache: AXReadCache<AXUIElement>) -> AXNodeReader<AXUIElement> {
        Self.liveReader(cache)
    }

    private static func selected(_ element: AXUIElement, attribute: String, limit: Int) -> AXSelectedNodes<AXUIElement>? {
        AXUIElementSetMessagingTimeout(element, 0.04)
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(element, attribute as CFString, &count) == .success else { return nil }
        guard count > 0, limit > 0 else { return .init(entries: [], count: max(0, count)) }
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(element, attribute as CFString, 0, min(limit, count), &values) == .success,
              let nodes = values as? [AXUIElement], nodes.count == min(limit, count) else { return nil }
        return .init(entries: nodes.map { node in
            AXUIElementSetMessagingTimeout(node, 0.04)
            return .init(node: node, index: (node.read(kAXIndexAttribute) as? NSNumber)?.intValue)
        }, count: count)
    }

    /// Adds rows to the listed elements and returns the visible text. Nothing is
    /// read unless the user shares text, and all of it goes through the read gate.
    private func readScreen(_ scan: AXTraversal<AXUIElement>, root: AXUIElement?, judged: Bool,
                            task: ReadContentGate.TaskToken?, deadline: ContinuousClock.Instant,
                            reader: AXNodeReader<AXUIElement>,
                            elements: inout [AXElementSnapshot],
                            reference: (AXUIElement, String, String) -> Int) -> ScreenReading {
        guard readsText, let root, let task, let readGate, readGate.isConnected(to: self) else { return .off }
        guard judged, !hasSensitiveContent, !requiresHuman else { return ScreenReading(status: .withheld, lines: [], moreRows: 0) }
        let withinBudget = { ContinuousClock.now < deadline }
        let beyond = scan.status == .truncated
            ? AXScreenReading.beyond(scan.nodes, reader: reader, visibleRows: {
                $0.read(kAXVisibleRowsAttribute) as? [AXUIElement]
            }, rowCount: {
                var count: CFIndex = 0
                return AXUIElementGetAttributeValueCount($0, kAXRowsAttribute as CFString, &count) == .success ? count : nil
            }, withinBudget: withinBudget) : .init()
        guard !beyond.protected else {
            hasSecureControl = true
            return ScreenReading(status: .withheld, lines: [], moreRows: 0)
        }
        let found = AXScreenReading(scan.nodes + beyond.nodes, complete: scanStatus == .complete, root: root, reader: reader,
                                    focused: focused, unreadRows: beyond.unread,
                                    selectedRows: { $0.read(kAXSelectedRowsAttribute) as? [AXUIElement] ?? [] },
                                    withinBudget: withinBudget)
        let everything = found.rows.map { $0.name + " " + $0.detail } + found.reading.lines
        guard !everything.isEmpty else { return found.reading }
        guard readGate.release(everything.joined(separator: "\n"), for: task) != nil else { return .off }
        let listed = found.rows.prefix(max(0, AXScreenReadingLimits.listed - elements.count))
        let twins = AXScreenReading.twins(found.rows, complete: scanStatus == .complete && found.reading.moreRows == 0)
        for row in listed {
            guard let chain = path(row.node, through: root) else { continue }
            let label = row.label, frame = row.frame ?? .zero, ref = reference(row.node, kAXRowRole, label)
            var snapshot = AXElementSnapshot(ref: ref, role: kAXRowRole, label: label,
                                             frame: [frame.minX, frame.minY, frame.width, frame.height],
                                             enabled: row.node.bool(kAXEnabledAttribute) != false,
                                             ambiguous: twins[label] != nil)
            snapshot.sameLabel = twins[label]?.place(of: row.node)
            snapshot.detail = row.detail.isEmpty ? nil : row.detail
            snapshot.selected = row.selected ? true : nil
            handles[ref] = row.node
            ancestry[ref] = chain
            fullNames[ref] = row.name
            snapshots[ref] = snapshot
            elements.append(snapshot)
        }
        return ScreenReading(status: found.reading.status, lines: found.reading.lines,
                             moreRows: found.reading.moreRows + found.rows.count - listed.count)
    }

    /// What the control is called now. A row has no title, so its text is read again.
    private func currentName(_ element: AXUIElement, role: String) -> String {
        guard role == kAXRowRole else { return element.rawLabel }
        return AXScreenReading.name(of: element, focused: focused, reader: reader(.window())) ?? ""
    }

    /// Look at the window again and require the same controls with the same
    /// name, in the same order, places and surroundings.
    private func sameLabelUnchanged(_ ref: Int, bundle: String, window: AXUIElement) -> Bool {
        guard let before = sameLabel[ref], let name = snapshots[ref]?.label else { return snapshots[ref]?.ambiguous != true }
        let deadline = ContinuousClock.now + .milliseconds(700)
        let root = activeLayer ?? window
        let budget = AXReadBudget(deadline: deadline)
        let cache = AXReadCache.window()
        let scan = AXWindowScan.again(root, bundle: bundle, limit: Self.generalScanLimit,
            reader: budget.limiting(reader(cache)), label: { budget.available ? self.displayLabel(cache.rawLabel($0)) : "" },
            withinBudget: { budget.available })
        return budget.available && scan.keeps(before, named: name)
    }

    private func path(_ element: AXUIElement?, through ancestor: AXUIElement? = nil,
                      budget: AXReadBudget = .init(deadline: nil)) -> [AXUIElement]? {
        var current = element
        var chain: [AXUIElement] = []
        while let node = current, chain.count < AXAncestry.limit, !chain.contains(node) {
            guard budget.available else { return nil }
            AXUIElementSetMessagingTimeout(node, 0.04)
            chain.append(node)
            if node == ancestor { return chain }
            current = node.element(kAXParentAttribute)
        }
        return ancestor == nil ? chain : nil
    }

    private func isTransient(_ element: AXUIElement) -> Bool {
        Self.transientRole { element.read($0) } ?? true
    }

    static func transientRole(read: (String) -> CFTypeRef?) -> Bool? {
        guard let role = read(kAXRoleAttribute) as? String, !role.isEmpty else { return nil }
        let dialogs = ["AXDialog", "AXSystemDialog", "AXPopover", "AXApplicationDialog", "AXApplicationAlertDialog"]
        return role == "AXSheet" || role == "AXMenu" || dialogs.contains(role)
            || dialogs.contains(read(kAXSubroleAttribute) as? String ?? "")
            || (read(kAXModalAttribute) as? NSNumber)?.boolValue == true
    }

    private func transientLayer(root: AXUIElement, window: AXUIElement,
                                observed: AXTraversal<AXUIElement>? = nil,
                                deadline: ContinuousClock.Instant? = nil,
                                cache: AXReadCache<AXUIElement>? = nil) -> (AXUIElement?, AXScanStatus) {
        let cache = cache ?? .window()
        let deadline = deadline ?? ContinuousClock.now + .milliseconds(generalActions ? 700 : 450)
        // Optional attributes may be absent. AX failures (including messaging
        // timeouts) must never be taken as evidence that a layer is absent.
        var failed = false
        func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            // The app element and focus are always read live.
            if node != root {
                switch cache.fact(node, key) {
                case .value(let value): return value
                case .absent: return nil
                case nil: break
                }
            }
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
            case .success: return value
            case .attributeUnsupported, .noValue: return nil
            default: failed = true; return nil
            }
        }
        func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
            guard let value = read(node, key) else { return nil }
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { failed = true; return nil }
            return (value as! AXUIElement)
        }
        var focusPath: [AXUIElement] = []
        var next = element(root, kAXFocusedUIElementAttribute)
        while let node = next, node != root {
            guard focusPath.count < AXAncestry.limit, !focusPath.contains(node), .now < deadline else { return (nil, .truncated) }
            focusPath.append(node)
            if node == window { break }
            next = element(node, kAXParentAttribute)
        }
        let shownMenus = ([root, window] + focusPath).compactMap { element($0, "AXShownMenuUIElement") }
        let sheets = read(window, "AXSheets") as? [AXUIElement] ?? []
        let result = AXActiveLayer.recheck(window, focusPath: focusPath, attached: sheets + shownMenus,
            observed: observed, limit: generalActions ? Self.generalScanLimit : 160,
            withinBudget: { !failed && !Task.isCancelled && .now < deadline },
            children: children, isTransient: { node in
                guard let transient = Self.transientRole(read: { read(node, $0) }) else {
                    failed = true
                    return false
                }
                return transient
            }, visible: { node in
                if (read(node, "AXHidden") as? NSNumber)?.boolValue == true { return false }
                guard let frame = cache.frame(node) else { failed = true; return false }
                return !frame.isEmpty
            }, contains: { self.path($1, through: $0) != nil })
        return failed ? (nil, .unavailable) : result
    }

    private func tabSelection(_ element: AXUIElement, role: String) -> Bool? {
        guard role == "AXTab" || element.string(kAXSubroleAttribute) == "AXTabButton" else { return nil }
        return element.bool(kAXSelectedAttribute) ?? element.bool(kAXValueAttribute)
    }

    private func readSurface(root: AXUIElement, window: AXUIElement, pid: pid_t,
                             motion: MotionAXReader? = nil) -> Surface {
        func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            if let motion { return motion.value(node, key) }
            return node.read(key)
        }
        func string(_ node: AXUIElement, _ key: String) -> String {
            if let motion { return motion.text(node, key) }
            return node.string(key)
        }
        let frame: AXUIElement?
        if let motion {
            frame = motion.focusedArea(root, window: window)
        } else {
            let focused = root.element(kAXFocusedUIElementAttribute)
            frame = path(focused)?.first { $0.string(kAXRoleAttribute) == "AXWebArea" }
        }
        let webArea: AXUIElement?
        if ActionRisk.isBrowser(app?.bundleIdentifier ?? "") {
            let deadline = ContinuousClock.now + .milliseconds(150)
            webArea = BrowserPage.resolve(window: window, withinBudget: { .now < deadline && motion?.available != false },
                role: { string($0, kAXRoleAttribute) }, hidden: { node in
                    if let motion { return motion.flag(node, "AXHidden") == true }
                    return node.bool("AXHidden") == true
                }, children: { node, limit in
                    if let motion { return motion.children(node, limit) }
                    return self.children(node, limit: limit)
                })
        } else {
            webArea = frame
        }
        let profile = [root, window].flatMap { node in
            ["AXProfile", "AXProfileName", kAXIdentifierAttribute, kAXTitleAttribute].map { string(node, $0) }
        }
        func address(_ area: AXUIElement?) -> String {
            if motion == nil {
                return (area?.read(kAXURLAttribute) as? URL)?.absoluteString ?? area?.string(kAXURLAttribute) ?? ""
            }
            guard let area else { return "" }
            let value = read(area, kAXURLAttribute)
            return (value as? URL)?.absoluteString ?? value as? String ?? ""
        }
        let url = address(webArea)
        let focusedFrame = BrowserPage.Frame(area: frame, url: frame == webArea ? url : address(frame))
        let displays = NSScreen.screens.map {
            Display(id: $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                    frame: $0.frame, scale: $0.backingScaleFactor)
        }
        let document = read(window, kAXDocumentAttribute)
        return Surface(pid: pid, window: window, document: (document as? URL)?.absoluteString ?? document as? String ?? "",
                       profile: profile, webArea: webArea, url: url, focusedFrame: focusedFrame, displays: displays)
    }

    private func scopeMatches(root: AXUIElement, window: AXUIElement, motion: MotionAXReader? = nil) -> Bool {
        if let motion {
            guard motion.available, let app, app.isActive, !app.isTerminated, let surface,
                  (!ActionRisk.isBrowser(app.bundleIdentifier ?? "") || surface.webArea != nil),
                  motion.element(root, kAXFocusedWindowAttribute) == window else { return false }
            if let requiredDocument,
               !AXEditorEvidence.matchesDocument(motion.value(window, kAXDocumentAttribute), required: requiredDocument) {
                return false
            }
            return readSurface(root: root, window: window, pid: app.processIdentifier, motion: motion) == surface &&
                motion.tabsMatch(selectedTabs)
        }
        guard let app, !app.isTerminated, let surface,
              (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == window,
              documentMatches(window), readSurface(root: root, window: window, pid: app.processIdentifier) == surface
        else { return false }
        return selectedTabs.allSatisfy { tab, before in tabSelection(tab, role: tab.string(kAXRoleAttribute)) == before }
    }

    private func bindingMatches(root: AXUIElement, window: AXUIElement, checkSelection: Bool = false) -> Bool {
        guard scopeMatches(root: root, window: window),
              root.element(kAXFocusedUIElementAttribute) == focused else { return false }
        let deadline = ContinuousClock.now + .milliseconds(generalActions ? 700 : 450)
        let cache = AXReadCache.window()
        var observed: AXTraversal<AXUIElement>?
        if checkSelection {
            let scan = AXTraversal.scan([activeLayer ?? window], limit: generalActions ? Self.generalScanLimit : 160,
                                        withinBudget: { .now < deadline }, children: children)
            guard SelectionReading.covers(scan, expected: selectionContainers, role: {
                .now < deadline ? cache.string($0, kAXRoleAttribute) : ""
            }) else { return false }
            // Reuse this traversal for the layer check unless it covered only the dialog.
            if activeLayer == nil { observed = scan }
        }
        let current = transientLayer(root: root, window: window, observed: observed, deadline: deadline, cache: cache)
        guard layerStatus == .complete, current.1 == .complete else { return false }
        guard current.0 == activeLayer else { return false }
        guard let activeLayer else { return true }
        return path(activeLayer, through: window) == layerPath &&
            activeLayer.bool("AXHidden") != true && AXTreeCrawler.frameAttribute(activeLayer) == layerFrame
    }

    public func holdForVisualInspection() {
        visualFrame = nil
        visualHold = true
        invalidated = true
        clearReview()
    }

    public func resetVisualHold() { visualHold = false }

    private var requestedView = QuietMenu.PendingView()

    package func clearRequestedView() { requestedView.clear() }

    package func bindRequestedView(_ request: String, target: DesktopTarget, grantID: UUID) {
        requestedView.clear()
        guard generalActions, authority?.mode == .drive, let revision = authority?.activeRevision,
              target.bundle == "com.apple.Preview", diagnosticObservation(background: false) == target,
              observationCurrent(binding), !hasSensitiveContent else { return }
        requestedView.bind(QuietMenu.RequestedView(request, observation: binding, revision: revision), grantID: grantID)
    }

    package func clearNewDocumentBinding() {
        dropTaskReference()
        requestedView.clear()
        untitledEdit = nil
        createdDocument = nil
        madeDocument = nil
        madeFolder = nil
        madeMailDraft = nil
        _ = activeListGrant?.void(reason: "Task changed.")
        activeListGrant = nil
        activeListTaskID = UUID()
    }

    func installStepListGrant(_ steps: [StepListGrant.ExpectedStep]) -> StepListGrant {
        let grant = StepListGrant(taskID: activeListTaskID, steps: steps)
        activeListGrant = grant
        return grant
    }

    @discardableResult
    func voidStepListGrant(reason: String) -> String? {
        defer { activeListGrant = nil }
        return activeListGrant?.void(reason: reason)
    }

    /// Read-only, coalesced invalidation while a proposal or review is outstanding.
    /// The synchronous dispatch check still runs if the polling interval misses a change.
    public func pollInvalidation(mode: BrainExecutionMode) -> Bool {
        if applyPinnedStale() { return true }
        guard !invalidated, !visualHold, let app, let window else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        let refs = handles.keys.sorted()
        let sample = refs.isEmpty ? [] : (0..<min(8, refs.count)).map { refs[(sampleOffset + $0) % refs.count] }
        sampleOffset = refs.isEmpty ? 0 : (sampleOffset + sample.count) % refs.count
        let changed = (mode != .background && !worksBehind && !app.isActive) || !bindingMatches(root: root, window: window)
            || sample.contains { ref in
                guard let el = handles[ref], let snapshot = snapshots[ref] else { return true }
                // Status text is identified by AXValue and status ancestry.
                // Neither a button title nor AXEnabled is required.
                if snapshot.role == kAXStaticTextRole {
                    return statusFrame(snapshot, handle: el, window: window) == nil
                }
                let frame = AXTreeCrawler.frameAttribute(el) ?? .zero
                return displayLabel(currentName(el, role: snapshot.role)) != snapshot.label || (el.bool(kAXEnabledAttribute) != false) != snapshot.enabled
                    || snapshot.frame != [frame.minX, frame.minY, frame.width, frame.height]
                    || presentationStates[ref].map { AXPresentationControls.state(el, role: snapshot.role) != $0 } == true
                    || states[ref].map { el.binaryState != $0 } == true
            }
        guard changed else { return false }
        invalidated = true
        clearReview()
        clearNewDocumentBinding()
        return true
    }

    private func label(_ element: AXUIElement) -> String {
        displayLabel(element.rawLabel)
    }

    private func displayLabel(_ raw: String) -> String {
        filter.axDisplayLabel(raw)
    }

    private func documentMatches(_ win: AXUIElement) -> Bool {
        guard let requiredDocument else { return true }
        return AXEditorEvidence.matchesDocument(win.read(kAXDocumentAttribute), required: requiredDocument)
    }

    func ownsFocusedEditor(_ field: AXUIElement, in win: AXUIElement, ref: Int) -> Bool {
        window == win && focused == field && handles[ref] == field &&
            snapshots[ref]?.focused == true && snapshots[ref]?.ambiguous != true
    }

    private func documentScan(_ origin: DocumentBlankness.Origin, editor createdDocument: DocumentEditor) -> DocumentBlankness.Scan? {
        guard let app, app.isActive, !app.isTerminated,
              app.bundleIdentifier == "com.apple.TextEdit", !Task.isCancelled,
              authority?.mode == .drive, authority?.activeRevision == origin.revision,
              authority?.hasUnresolvedWrite == false, activeListTaskID == origin.localTaskID,
              observationCurrent(binding), !hasSensitiveContent, activeLayer == nil,
              scanStatus == .complete, scopeID == origin.scopeID,
              let editor = lastObservation?.focusedEditor, editor.role == kAXTextAreaRole,
              ownsFocusedEditor(createdDocument.field, in: createdDocument.window, ref: editor.ref),
              let scope = boundScope, scope.pid == app.processIdentifier,
              VerifiedTarget.resolve(scope)?.windowID == origin.windowID else { return nil }
        return .init(origin: origin, binding: binding, generation: captureGeneration, fieldRef: editor.ref)
    }

    // General Drive asks on the action card, without an approved EditLease.
    // Capture metadata while the verified creation is still bound. The text
    // route retires createdDocument before endCommand settles delivery.
    package func recordDraftDecline(_ draft: DeclinedDraft<AXUIElement>, review: UUID, turn: UUID,
                                    action: DesktopAction, displayed: String?) {
        guard let origin = documentOrigin, origin.sessionID == action.permit?.sessionID,
              let createdDocument, let made = madeDocument,
              made.window == createdDocument.window, made.field == createdDocument.field,
              paragraphWrite == nil, generalConsent?() == true else { return draft.invalidate() }
        draft.decline(review: review, turn: turn, action: action, displayed: displayed,
                      scan: documentScan(origin, editor: createdDocument))
    }

    package func settleDraftDecline(_ draft: DeclinedDraft<AXUIElement>, review: UUID, turn: UUID,
                                    action: DesktopAction, result: DesktopResult) {
        // Never carry the task's quiet-edit eligibility through a decline.
        defer { madeDocument = nil }
        guard result.isCleanUnsentResult, let origin = draft.reviewedOrigin, let made = madeDocument,
              let permit = action.permit, permit.expiresAt > Date().timeIntervalSince1970,
              made.pid == app?.processIdentifier, generalConsent?() == true else { return draft.invalidate() }
        draft.settle(review: review, turn: turn, action: action, result: result,
                     scan: blankDraftScan(origin, command: action.id, editor: (made.window, made.field)),
                     window: made.window, field: made.field)
    }

    package func compareDeclinedDraft(_ draft: DeclinedDraft<AXUIElement>, turn: UUID,
                                      session: String, command: String, observation: inout DesktopObservation) -> Bool {
        draft.compare(turn: turn, session: session, command: command, window: window, field: focused,
                      matched: { observation.draftReview = $0 }) { origin in
            guard let window, let focused else { return nil }
            return blankDraftScan(origin, command: command, editor: (window, focused))
        }
    }

    // The comparison owns the lifetime. Retiring its check closure drops
    // the only strong reference until a fresh private review takes it.
    private weak var correctionTarget: DraftCorrectionTarget?

    func pinDraftCorrection<Handle: Equatable>(_ target: DraftCorrectionTarget?, review: DraftReview,
                                               window: Handle, field: Handle,
                                               read: @escaping () -> (Handle, [Handle])?) -> DraftComparison {
        correctionTarget = target
        return DraftComparison(review: review, window: window, field: field) { [weak self, target] in
            guard let self, self.correctionTarget === target else { return nil }
            return read()
        }
    }

    package func currentDraftDecline(_ review: DraftReview, turn: UUID,
                                     current: @escaping () -> Bool) -> DraftComparison? {
        correctionTarget = nil
        guard let window, let focused, let scope = boundScope, review.turn == turn, review.current,
              blankDraftScan(review.fresh.origin, command: review.command, editor: (window, focused), current: current) == review.fresh,
              review.current, let authority, let grant = inputTargets.grant,
              let broker = isolatedBroker ?? ExecutionBroker.shared else { return nil }
        let target = DraftCorrectionTarget(review: review, broker: broker, grant: grant, gate: authority,
            window: window, field: focused, read: { [weak self] after in
                guard let self, self.window == window, self.focused == focused,
                      scope.windowID == review.fresh.origin.windowID, scope.display?.id == review.display,
                      scope.pid == self.app?.processIdentifier, scope.bundle == "com.apple.TextEdit",
                      after || focused.accepts(kAXSelectedTextAttribute) else { return nil }
                return self.readDeclinedEditor(review, scope: scope, after: after)
            }, write: { text in
                AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFString) == .success
            })
        return pinDraftCorrection(target, review: review, window: window, field: focused) { [weak self] in
            guard let (win, fields, _) = self?.readDeclinedEditor(review, scope: scope, after: false) else { return nil }
            return (win, fields)
        }
    }

    // Only accept the UUID of the request confirmed by the connection reader.
    func takeDraftCorrection(_ match: DraftComparison.Match, request: UUID, revision: UUID, replacement: String,
                             current: @escaping @MainActor () -> Bool) -> DraftCorrectionApproval? {
        guard request == UUID(uuidString: match.request.id), let target = correctionTarget else { return nil }
        return target.take(match, request: request, revision: revision, replacement: replacement) { [weak self, weak target] in
            guard let self, let target, self.correctionTarget === target else { return false }
            return current()
        }
    }

    private func readDeclinedEditor(_ review: DraftReview, scope: WindowCaptureScope,
                                    after: Bool) -> (AXUIElement, [AXUIElement], String)? {
        let scan = review.fresh
        guard let app, let window, let focused, let authority else { return nil }
        func current() -> Bool {
            review.current && authority.mode == .drive && authority.activeRevision == scan.origin.revision &&
                authority.hasUnresolvedWrite == after && authority.stopTimingSnapshot().stopRequestedAt == nil &&
                self.app === app && app.isActive && !app.isTerminated && app.bundleIdentifier == "com.apple.TextEdit" &&
                self.boundScope == scope && self.scopeID == scan.origin.scopeID && self.captureGeneration == scan.generation &&
                self.observationCurrent(scan.binding) && self.activeLayer == nil && !self.hasSensitiveContent &&
                self.ownsFocusedEditor(focused, in: window, ref: scan.fieldRef) && VerifiedTarget.resolve(scope) == scope
        }
        guard current() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        let deadline = min(review.expires, .now + .milliseconds(700))
        let budget = AXReadBudget(deadline: deadline)
        let nodes = AXTraversal.scan([window], limit: Self.generalScanLimit, withinBudget: { budget.available }, children: children)
        let cache = AXReadCache.window()
        let layer = transientLayer(root: root, window: window, observed: nodes, deadline: deadline, cache: cache)
        guard layer.0 == nil, layer.1 == .complete, budget.available else { return nil }
        let reader = budget.limiting(reader(cache))
        let found = AXWindowScan(nodes, root: window, bundle: scope.bundle, general: true, reader: reader,
                                 label: { budget.available ? cache.rawLabel($0) : "" }, withinBudget: { budget.available })
        guard !found.hasUntraced, found.approvalRefusal(layer: layer.1) == nil else { return nil }
        var fields: [AXUIElement] = []
        for node in nodes.nodes {
            let role = reader.role(node)
            guard !role.isEmpty, budget.available else { return nil }
            if role == kAXTextAreaRole { fields.append(node) }
        }
        guard fields == [focused], budget.available, current() else { return nil }
        if after {
            var path: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &path)
            guard NewDocumentPolicy.unsaved(result: status, path: path as? String),
                  window.bool(kAXEditedAttribute) == true, window.bool(kAXModalAttribute) == false,
                  window.string(kAXSubroleAttribute) == kAXStandardWindowSubrole,
                  focused.bool(kAXEnabledAttribute) == true, !focused.sensitive,
                  focused.element(kAXWindowAttribute) == window,
                  let text = focused.editorText, root.element(kAXFocusedUIElementAttribute) == focused,
                  root.element(kAXFocusedWindowAttribute) == window, budget.available, current() else { return nil }
            return (window, fields, text)
        }
        guard NewDocumentAction.blankDocument(window, field: focused, root: root, pid: app.processIdentifier),
              budget.available, current() else { return nil }
        return (window, fields, "")
    }

    private func blankDraftScan(_ origin: DocumentBlankness.Origin, command: String,
                                editor: DocumentEditor, current: (() -> Bool)? = nil) -> DocumentBlankness.Scan? {
        let allowed = current ?? { self.generalConsent?() == true }
        guard let authority, let grant = inputTargets.grant, let broker = isolatedBroker ?? ExecutionBroker.shared,
              let app, authority.stopTimingSnapshot().stopRequestedAt == nil,
              broker.lastCommandSettled(grant, command: command), allowed(), let scan = documentScan(origin, editor: editor),
              handles.values.filter({ $0 == editor.field }).count == 1 else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        guard NewDocumentAction.blankDocument(editor.window, field: editor.field, root: root, pid: app.processIdentifier),
              observationCurrent(scan.binding), allowed(), !Task.isCancelled,
              broker.lastCommandSettled(grant, command: command), authority.activeRevision == origin.revision,
              !authority.hasUnresolvedWrite, authority.stopTimingSnapshot().stopRequestedAt == nil else { return nil }
        return scan
    }

    private typealias EditLease = AXEditLease<AXUIElement>
    private var editLease: EditLease?

    public func clearReview() {
        requestedView.clear()
        editLease = nil
        if captureHeld {
            _ = releaseCaptureHold()
        }
    }

    public func beginReview(_ request: EditReview, mode: BrainExecutionMode,
                            deadline: ContinuousClock.Instant = .now + .seconds(30)) -> Bool {
        clearReview()
        guard request.valid, request.mode == mode, let identity = editorIdentity(request),
              .now < deadline else { return false }
        _ = holdCapture()
        editLease = EditLease(review: request, identity: identity, expires: deadline)
        return true
    }

    package func canWaitForEdit(_ request: EditReview, literal: String, target: DesktopTarget) -> Bool {
        guard let lease = editLease, lease.review == request, captureHeld, !generalActions,
              !hasSensitiveContent, activeLayer == nil, scanStatus == .complete,
              let app, !app.isActive, observedTarget == target,
              isAppleSigned(app, bundle: "com.apple.TextEdit"),
              let field = handles[request.editorRef], isObservedEditor(field), !field.sensitive else { return false }
        let root = AXUIElementCreateApplication(target.pid)
        guard AXUIElementSetMessagingTimeout(root, 0.04) == .success,
              root.element(kAXFocusedUIElementAttribute) == field else { return false }
        return lease.canWaitForLiteral(literal, current: editorIdentity(request))
    }

    private func editorIdentity(_ request: EditReview) -> AXEditorIdentity<AXUIElement>? {
        guard authority?.isActive == true, !invalidated, !visualHold, !scopeRevoked,
              !requiresHuman, !hasSecureControl, let app, !app.isTerminated,
              app.bundleIdentifier == request.targetApp, request.mode == .background || app.isActive,
              let window, window.bool(kAXModalAttribute) != true,
              let field = handles[request.editorRef], field.editable,
              snapshots[request.editorRef]?.ambiguous != true,
              field.element(kAXWindowAttribute) == window, field.string(kAXRoleAttribute) == request.editorRole,
              field.rawLabel.utf8.elementsEqual(request.editorLabel.utf8),
              let value = field.editorText else { return nil }
        let selection = field.selectedRange
        let attribute: String
        if request.command.kind == "type" {
            guard focused == field,
                  let insertion = field.insertionAttribute(bundle: request.targetApp, text: value,
                      selection: selection, allowBlankValue: activeLayer == nil),
                  insertion != kAXValueAttribute || (scanStatus == .complete &&
                      window.string(kAXRoleAttribute) == kAXWindowRole &&
                      window.string(kAXSubroleAttribute) == kAXStandardWindowSubrole)
            else { return nil }
            attribute = insertion
        } else {
            guard field.accepts(kAXValueAttribute) else { return nil }
            attribute = kAXValueAttribute
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        if request.command.args.expect == "new_document" || createdDocument != nil {
            guard request.command.args.expect == "new_document", request.mode == .drive,
                  let createdDocument, createdDocument.window == window, createdDocument.field == field,
                  NewDocumentAction.blankDocument(window, field: field, root: root, pid: app.processIdentifier)
            else { return nil }
        }
        if request.command.kind == "type", attribute == kAXValueAttribute,
           root.element(kAXFocusedWindowAttribute) != window { return nil }
        guard bindingMatches(root: root, window: window) else { return nil }
        return .init(pid: app.processIdentifier, scope: scopeID, window: window, field: field,
                     focus: focused, selection: selection, text: value, writeAttribute: attribute)
    }

    public func approveReview(_ request: EditReview, mode: BrainExecutionMode) -> DesktopObservation? {
        let prior = boundScope
        guard var lease = editLease, !lease.approved, request.mode == mode,
              request == lease.review, lease.identity == editorIdentity(request),
              let target = observedTarget, let fresh = observe(matching: target),
              request.command.kind != "type" || fresh.focusedEditor?.ref == request.editorRef
        else { clearReview(); return nil }
        // A held AX rescan intentionally drops the previous window number.
        // Only a fresh, unique resolution may restore it for this review.
        var resolved: WindowCaptureScope?
        if request.command.args.expect == "new_document", let prior, prior.windowID != 0 {
            guard let current = boundScope,
                  let match = DocumentBlankness.restoredScope(prior: prior, resolved: VerifiedTarget.resolve(current))
            else { clearReview(); return nil }
            resolved = match
            if documentOrigin?.matchesReview(prior: prior, resolved: match, scope: fresh.scopeID,
                                             task: activeListTaskID, revision: authority?.activeRevision) != true {
                documentOrigin = nil
            }
        }
        guard lease.approve(request, current: editorIdentity(request)) else { clearReview(); return nil }
        _ = releaseCaptureHold(freshScope: resolved)
        editLease = lease
        return fresh
    }

    // One reviewed gesture per signed permit. Approval is local and cannot
    // be supplied by a planner, socket client or a previous command.
    private var gestureAppearance: GestureAppearance?
    package var reviewGesture: (@MainActor (GesturePreview) async -> Bool)?
    package var strokePoint: (@MainActor (CGPoint) -> Void)?
    package var strokePanelID: (@MainActor () -> UInt32?)?

    // The floating pointer is separate from the passive guidance window.
    // Keep every other window, including Canopy's interactive panels.
    static func excludingStrokePanel(_ rows: [[String: Any]], id: UInt32?) -> [[String: Any]] {
        guard let id, id > 0 else { return rows }
        return rows.filter {
            ($0[kCGWindowNumber as String] as? UInt32) != id ||
                ($0[kCGWindowOwnerPID as String] as? pid_t) != ProcessInfo.processInfo.processIdentifier
        }
    }

    package var passiveOverlayID: (@MainActor () -> UInt32?)?
    package var gestureConsent: (@MainActor () -> Bool)?

    /// On only when both sides agreed to general actions for this session.
    package static func allowsGeneralActions(requested: Bool, granted: Bool, paired: Bool,
                                             integration: BrainIntegrationMode) -> Bool {
        requested && granted && !paired && integration == .canopyUsesPlanner
    }

    package var generalActions = false
    /// Drive works in the bound window without needing it in front. Every other
    /// check stays the same: risk, approval, identity, permit and evidence.
    package var worksBehind = false
    /// Waits for a pause in the user's own input, then makes any input a takeover.
    /// False means Pip did not get a turn. Nothing was sent.
    package var takeTurn: (@MainActor (FrontStep) async -> Bool)?

    /// The session's gate for text and pictures already read during this task.
    /// Connecting is what lets the gate release window text at all.
    private weak var readGate: ReadContentGate?

    package func connect(to gate: ReadContentGate) {
        if readGate !== gate { clearMailReview() }
        readGate = gate
        gate.connect(self)
    }

    /// Apply the read gate to a decision, on the first look and on every recheck.
    /// Without a control the target is unknown, which the gate treats as a page.
    func gated(_ decision: ActionRisk, _ input: ReadContentGate.Input, on control: RiskControl?,
               roles: [String]) -> ActionRisk {
        readGate?.check(decision, input, on: control, place: .init(roles: roles)) ?? decision
    }

    private func gated(_ decision: ActionRisk, _ input: ReadContentGate.Input, on control: RiskControl?,
                       chain: [AXUIElement]) -> ActionRisk {
        guard readGate?.hasRead == true else { return decision } // Skip the role reads.
        return gated(decision, input, on: control, roles: chain.map { $0.string(kAXRoleAttribute) })
    }

    /// Action pace applied consistently before clicks, typing, scrolling, shortcuts, and menus.
    public var actionPace: CursorSpeedPreset = .standard
    package var paceSleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    nonisolated static func visualPostPauseAllowed(
        imageMatches: Bool,
        expectedRisk: ActionRisk,
        currentRisk: ActionRisk,
        allowLessonAsk: Bool
    ) -> Bool {
        guard imageMatches, currentRisk == expectedRisk else { return false }
        return currentRisk == .run || (allowLessonAsk && currentRisk.asks)
    }
    package var startedWithoutTask = false

    package func requiresEditDestination(_ action: DesktopAction) -> Bool {
        Self.requiresEditDestination(action, focusedRole: focused?.string(kAXRoleAttribute))
    }

    static func requiresEditDestination(_ action: DesktopAction, focusedRole: @autoclosure () -> String?) -> Bool {
        if ["type", "ax_set", "everyday"].contains(action.kind) { return true }
        if action.kind == "menu" {
            // Localized and app-specific edit commands need not say "Paste".
            // Only known reversible View toggles are independent of the document.
            guard let section = action.args.target, let item = action.args.value else { return true }
            return AXPresentationPolicy.inverseMenu(section: section, item: item) == nil
        }
        guard action.kind == "press", let raw = action.args.keys,
              let keys = ActionRisk.canonicalKeys(raw) else { return false }
        if ["tab", "shift+tab"].contains(keys), ActionRisk.tabMovesFocus(focusedRole()) { return false }
        return ActionRisk.editsWithKey(keys)
    }
    package var generalConsent: (@MainActor () -> Bool)?
    package static let generalRiskReady: Bool = {
        // Exercise the same policy as dispatch before advertising it.
        let button = RiskControl(role: "AXButton", bundle: "com.apple.TextEdit")
        var field = RiskControl(role: "AXTextArea", bundle: button.bundle)
        field.secure = true
        guard case .refuse = ActionRisk.text("a", into: field, replaces: false) else { return false }
        return ActionRisk.press(button).asks
    }()
    /// Asks the user about one risky input. Absent means approvals are off.
    package var reviewMailUpdate: (@MainActor (ActionConfirmation, ContinuousClock.Instant, @escaping @MainActor () -> Bool) async -> MailUpdateAnswer)?
    package var confirmAction: (@MainActor (ActionConfirmation, @escaping @MainActor () -> Bool) async -> Bool)?
    /// Every node up to here is read as before, within the time allowed.
    private static let generalScanBase = 400
    /// A window past this is never complete, however fast its app answers.
    private static let generalScanLimit = 1_200
    private static let generalControlLimit = 160
    /// Set when the user shares text with a model that may get this window.
    package var readsText = false
    /// Numbers for controls that only the check around an approval has seen.
    private var evidenceRefs: [AXUIElement: Int] = [:]

    private func performReviewed(_ action: DesktopAction, authority: LiveExecutionAuthority,
                                 window: AXUIElement, stillCurrent: () -> Bool) async -> DesktopResult {
        guard authority.mode == .drive, !authority.hasUnresolvedWrite, let revision = authority.activeRevision,
              let (bound, generation) = visualFrame, let stream = visualStream,
              let permit = action.permit, permit.frameSeq == Int(bound.seq),
              let appearance = gestureAppearance, gestureConsent?() == true,
              permit.expiresAt > Date().timeIntervalSince1970 else { return .refused("Missing scoped visual review") }
        let identity = binding
        guard let frame = await appearance.reviewFrame(
                  bound: bound, cached: stream.latest(since: bound.timestamp),
                  refresh: { try await stream.frame(since: $0) }),
              binding == identity, visualFrame?.0.seq == bound.seq, visualFrame?.1 == generation,
              stream.currentLayoutRevision == appearance.revision, stream.isCurrent(frame),
              var preview = GesturePreview(action, frame: frame), let operation = preview.operation,
              let points = preview.points, let reviewGesture else { return .refused("Missing scoped visual review") }
        let scope = frame.scope
        let probe = WindowPlanProbe(frame, layoutRevision: appearance.revision)
        func authorized() -> Bool {
            !Task.isCancelled && gestureConsent?() == true && authority.activeRevision == revision &&
                !requiresHuman && !invalidated && !visualHold && !hasSecureControl &&
                currentCaptureBinding.isActionable && mediaRequirement == .imageRequired &&
                scanStatus == .complete && activeLayer == nil && binding == identity &&
                visualStream === stream && boundScope == scope && scope.pid == app?.processIdentifier &&
                scope.bundle == app?.bundleIdentifier && permit.windowID == scope.windowID &&
                permit.captureGeneration == generation && captureGeneration == generation &&
                permit.expiresAt > Date().timeIntervalSince1970 && AXIsProcessTrusted() &&
                CGPreflightScreenCaptureAccess() && stream.owns(probe) && app?.isActive == true
        }
        func current() -> Bool {
            authorized() && stillCurrent() && VerifiedTarget.resolve(scope) == scope &&
                AXTreeCrawler.frameAttribute(window) == scope.bounds && stream.allowsPlan(probe)
        }
        // Resolve the real file and folder first, so the review shows where it goes.
        var move: FileMove?
        if operation == .file {
            switch preview.fileMove(window: window, passiveOverlayID: passiveOverlayID?()) {
            case .success(let planned):
                move = planned
                preview.detail = planned.detail
            case .failure(let problem): return .refused(problem.message)
            }
        }
        let pace = actionPace
        let sleep = paceSleep
        // The review and the Calm pause are awaits. A field or slider that moves
        // during them is compared with the frame from before that wait.
        let reviewedFocus = focused
        let reviewedFocusFrame = reviewedFocus.map(Self.recordedFrame) ?? []
        let reviewedFocusRole = reviewedFocus?.string(kAXRoleAttribute) ?? ""
        guard let fresh = await preview.approvedFrame(current: { current() }, refresh: {
            let cutoff = Date().timeIntervalSince1970
            guard let fresh = try? await stream.frame(since: cutoff), preview.accepts(fresh, since: cutoff),
                  stream.isCurrent(fresh) else { return nil }
            return fresh
        }, review: reviewGesture, pause: {
            await pace.pauseBeforeAction(using: sleep)
        }) else { return .refused("Visual review declined, expired or window changed") }
        func ready() -> Bool {
            current() && stream.isCurrent(fresh) && authorized() && !authority.hasUnresolvedWrite
        }
        // Blocking AX reads can outlast the approved sample. Recheck after
        // the last read, even when the new JPEG is still being encoded.
        func canCommitReviewedInput() -> Bool {
            authorized() && !authority.hasUnresolvedWrite && stream.matches(bound)
        }
        visualFrame = nil
        switch operation {
        case .selection:
            guard let field = focused else { return .refused("Selection does not match the reviewed text") }
            let selectionRole = reviewedFocusRole.isEmpty ? field.string(kAXRoleAttribute) : reviewedFocusRole
            let selectionObserved: [Double] = field == reviewedFocus ? reviewedFocusFrame : []
            // A move during the review is a fresh look, before the character checks
            // can refuse it without asking for one.
            if let refusal = coverHold(field, role: selectionRole, observed: selectionObserved,
                                      kind: action.kind, mode: .drive, window: window) {
                return refusal
            }
            guard field.string(kAXRoleAttribute) == kAXTextAreaRole,
                  field.editable, isObservedEditor(field),
                  field.element(kAXWindowAttribute) == window, let old = field.selectedRange,
                  let text = field.read(kAXValueAttribute) as? String,
                  let first = field.character(at: points[0]), let last = field.character(at: points[1]),
                  let selection = preview.selection(text, from: first, through: last), selection != old
            else { return .refused("Selection does not match the reviewed text") }
            // Both drag endpoints are resolved before one atomic range write.
            // No pointer is held across cancellation, takeover or an AX error.
            var range = CFRange(location: selection.location, length: selection.length)
            guard let encoded = AXValueCreate(.cfRange, &range), ready(),
                  points.allSatisfy({ hit(field, point: $0) }), field.selectedRange == old, field.editable,
                  field.character(at: points[0]) == first, field.character(at: points[1]) == last,
                  field.string(kAXValueAttribute).utf16.elementsEqual(text.utf16)
            else { return .refused("Selection target changed") }
            if let refusal = FinalAuthorization.allow(hold: {
                self.coverHold(field, role: selectionRole, observed: selectionObserved,
                               kind: action.kind, mode: .drive, window: window)
            }, image: {
                canCommitReviewedInput() ? nil : .refused("Selection target changed")
            }) { return refusal }
            guard field.set(kAXSelectedTextRangeAttribute, encoded, authority: authority) else {
                return .failure("Selection effect unknown")
            }
            return await verify("Selected the reviewed text without changing the document") {
                authorized() && stillCurrent() && field.selectedRange == selection &&
                    field.string(kAXValueAttribute).utf16.elementsEqual(text.utf16)
            }
        case .slider:
            guard let ref = AXControlPolicy.uniqueRef(matching: preview.target, in: Array(snapshots.values)),
                  let control = handles[ref], let snapshot = snapshots[ref], snapshot.role == "AXSlider"
            else { return .refused("Slider endpoints or current value changed") }
            if let refusal = coverHold(control, role: snapshot.role, observed: snapshot.frame,
                                      kind: action.kind, mode: .drive, window: window) {
                return refusal
            }
            guard snapshot.enabled, !snapshot.secure, snapshot.ambiguous != true,
                  let state = presentationStates[ref], case .slider(let slider) = state,
                  let rect = AXTreeCrawler.frameAttribute(control),
                  preview.sliderMatches(slider, rect: rect), ready(),
                  points.allSatisfy({ hit(control, point: $0) }),
                  control.rawLabel == preview.target, control.element(kAXWindowAttribute) == window,
                  control.bool(kAXEnabledAttribute) == true, !control.sensitive,
                  AXPresentationControls.state(control, role: snapshot.role) == state,
                  let destination = slider.destination(label: preview.target, percent: preview.effect)
            else { return .refused("Slider endpoints or current value changed") }
            if let refusal = FinalAuthorization.allow(hold: {
                self.coverHold(control, role: snapshot.role, observed: snapshot.frame,
                               kind: action.kind, mode: .drive, window: window)
            }, image: {
                canCommitReviewedInput() ? nil : .refused("Slider endpoints or current value changed")
            }) { return refusal }
            guard control.set(kAXValueAttribute, NSNumber(value: destination), authority: authority)
            else { return .failure("Slider effect unknown") }
            return await verify("Reviewed slider reached \(preview.effect)%") {
                guard authorized(), stillCurrent(), control.element(kAXWindowAttribute) == window,
                      control.rawLabel == preview.target,
                      case .slider(let value) = AXPresentationControls.state(control, role: snapshot.role)
                else { return false }
                return value.minimum == slider.minimum && value.maximum == slider.maximum &&
                    abs(value.value - destination) <= slider.tolerance
            }
        case .file:
            guard let move, ready(),
                  case .success(let now) = preview.fileMove(window: window, passiveOverlayID: passiveOverlayID?()),
                  now == move, move.current, spokenTargetsCurrent()
            else { return .refused(FileMove.Problem.changed.message) }
            // A folder move is not a pointer or AX write. A notice is checked, then the image.
            if let refusal = FinalAuthorization.allow(hold: {
                self.applyPinnedStale() ? .refused("Observed layout changed", refresh: true) : nil
            }, image: {
                canCommitReviewedInput() ? nil : .refused(FileMove.Problem.changed.message)
            }) { return refusal }
            guard authority.commitWrite() else { return .refused(FileMove.Problem.changed.message) }
            // macOS may ask for folder access here, which must not block Stop.
            let problem = await Task.detached { () -> FileMove.Problem? in
                do throws(FileMove.Problem) { try move.perform() } catch { return error }
                return nil
            }.value
            if let problem { return .failure(problem.message + " Check the folder before continuing.") }
            return await verify("Moved the reviewed item into the reviewed folder") { authorized() && move.verified }
        case .digit, .toggle:
            let before = await VisualWord.read(fresh)
            let point = points[0]
            // Reading the picture is an await. A notice, or a window that moved, is a fresh look.
            if applyPinnedStale() || AXTreeCrawler.frameAttribute(window) != scope.bounds {
                return .refused("Observed layout changed", refresh: true)
            }
            guard preview.button(in: before) != nil, ready(),
                  preview.frontmost(at: point, window: window, passiveOverlayID: passiveOverlayID?()),
                  CGPreflightPostEventAccess(), authorized(),
                  let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                     mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                   mouseCursorPosition: point, mouseButton: .left)
            else { return .refused("Visible button or expected transition not confirmed") }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: HumanTakeoverConfig().injectedEventMagicTag)
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(scope.windowID))
            }
            if let refusal = FinalAuthorization.allow(hold: {
                // The hit test above can take long enough for a notice. Nothing is posted until this passes.
                if self.applyPinnedStale() || AXTreeCrawler.frameAttribute(window) != scope.bounds {
                    return .refused("Observed layout changed", refresh: true)
                }
                return nil
            }, image: {
                canCommitReviewedInput() ? nil : .refused("Visual action stopped or window image changed")
            }) { return refusal }
            guard authority.commitWrite() else {
                return .refused("Visual action stopped or window image changed")
            }
            // One click, no global event tap or cursor move. Always balance the
            // down event immediately, even if a remote stop races its release.
            down.postToPid(scope.pid)
            up.postToPid(scope.pid)
            let sent = Date().timeIntervalSince1970
            try? await Task.sleep(for: .milliseconds(180))
            guard authorized(), let after = try? await stream.frame(since: sent),
                  preview.accepts(after, since: sent), after.seq != fresh.seq,
                  GesturePreview.pixels(after) != nil, !preview.unchanged(after),
                  preview.button(in: await VisualWord.read(after), after: true) != nil,
                  stream.isCurrent(after), stillCurrent(), authorized() else {
                return .failure("Click sent but expected change not verified. Check the window before continuing.")
            }
            return .success(operation == .digit ? "Calculator display matched the reviewed number" :
                                "Visible button changed to " + preview.effect)
        }
    }

    package func clearMailReview() {
        mailReview.clear()
        isolatedMail?.reviewState.clear()
    }

    private func refreshMailReview(previousWindow: AXUIElement?) {
        mailReview.clearIfScopeChanged { scope in
            guard let window, window == previousWindow, app?.bundleIdentifier == "com.apple.mail",
                  scanStatus == .complete, layerStatus == .complete, !hasSensitiveContent,
                  selectionContainers.contains(scope.sidebar), selectionContainers.contains(scope.list),
                  (scope.sidebar.read(kAXSelectedRowsAttribute) as? [AXUIElement]) == [scope.mailboxRow],
                  let account = scope.mailboxRow.element(kAXDisclosedByRowAttribute) else { return false }
            let budget = AXReadBudget(deadline: .now + .milliseconds(150))
            let source = budget.limiting(reader(.window()))
            return AXScreenReading.name(of: account, focused: focused, reader: source) == scope.account &&
                AXScreenReading.name(of: scope.mailboxRow, focused: focused, reader: source) == scope.mailbox &&
                budget.available
        }
    }

    private var pendingMotionVeto: (pin: MotionVeto, action: DesktopAction, grant: ExecutionBroker.Grant,
                                    revision: UInt64, observation: UUID)?

    /// Consume even on a stale callback. Local settlement does not prove delivery to Brain.
    package func takeMotionVeto(_ action: DesktopAction, sessionID: String, grant: ExecutionBroker.Grant) -> MotionVeto? {
        guard let pending = pendingMotionVeto else { return nil }
        pendingMotionVeto = nil
        guard pending.action == action, pending.grant == grant, action.permit?.sessionID == sessionID,
              let authority, authority.activeRevision == pending.revision,
              let broker = isolatedBroker ?? ExecutionBroker.shared,
              broker.lastCommandSettled(grant, command: action.id),
              manipulationCurrent(action, authority: authority, identity: pending.observation),
              pending.pin.current, observationCurrent(pending.observation),
              pending.pin.frame.scope == boundScope, action.permit?.captureGeneration == captureGeneration,
              !Task.isCancelled, authority.activeRevision == pending.revision,
              !authority.hasUnresolvedWrite, authority.stopTimingSnapshot().stopRequestedAt == nil,
              (action.permit?.expiresAt ?? 0) > Date().timeIntervalSince1970 else { return nil }
        return pending.pin
    }

    public func execute(_ action: DesktopAction, sessionID: String, mode: BrainExecutionMode,
                        grant: ExecutionBroker.Grant? = nil, localRequest: String? = nil) async -> DesktopResult {
        pendingMotionVeto = nil
        let ink = partialInkReview
        partialInkReview = nil
        defer { ink?.invalidate() }
        documentRefusal = nil
        let isArchive = action.kind == "mail" && action.args.operation == "archive"
        if !isArchive { clearMailReview() }
        defer { if isArchive { clearMailReview() } }
        // Consume even on refusal, another action, Stop or an invalid permit.
        let view = requestedView.take(grantID: grant?.id)
        guard let authority, authority.mode == mode, let revision = authority.activeRevision else {
            clearReview()
            return .refused("Execution revoked")
        }
        guard let grant, let broker = isolatedBroker ?? ExecutionBroker.shared else { return .refused("Execution disabled") }
        guard let permit = action.permit,
              authority.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: action.id) else {
            return .refused("Execution expired, busy or awaiting verification")
        }
        if spokenGrantID == grant.id {
            guard mode == .drive, let binding = spokenBinding, permit.frameSeq == Int(binding.revision.sequence),
                  acceptsSpoken(action) else {
                clearReferences()
                return authority.endCommand(.refused("Point again in the shared window."))
            }
            executingSpoken = spokenBinding
        }
        defer { executingSpoken = nil }
        clearReferences()
        interruptedEdit = nil
        let sourceBundle = app?.bundleIdentifier ?? isolatedMailBundle ?? isolatedManipulation?.source?.identity.bundleID
        let repeated, askAboutTwin: Bool
        do {
            let input = inputTarget(action, grant: grant)
            let ref = action.element ?? input.flatMap { index in
                handles.first { $0.value == inputTargets.controls[index] }?.key
            }
            let name = ref.flatMap { snapshots[$0] }.map {
                ExecutionBroker.ControlName(role: $0.role, label: $0.label)
            }
            let selection = window.flatMap { currentSelection(in: $0).repeatKey }
            repeated = broker.mayHaveRun(action, sourceBundle: sourceBundle, target: input, name: name, selection: selection)
            askAboutTwin = try broker.consumeDesktopAction(grant, action: action, sessionID: sessionID, sourceBundle: sourceBundle,
                                            target: input, name: name, selection: selection, asking: repeated, general: generalActions) { old in
                guard self.inputTargets.controls.indices.contains(old) else { return false }
                return self.handles.contains { ref, handle in
                    handle == self.inputTargets.controls[old] && self.snapshots[ref]?.role == name?.role &&
                        self.snapshots[ref]?.label == name?.label
                }
            }
        } catch { return authority.endCommand(.refused("Missing or spent native grant")) }
        approvedActionID = nil
        manipulationDestination = nil
        let task = activeListTaskID
        var before: (editor: DocumentEditor, scan: DocumentBlankness.Scan, taskID: String, expires: ContinuousClock.Instant)?
        if let origin = documentOrigin, origin.sessionID == sessionID,
           action.args.expect == "new_document", let lease = editLease,
           lease.approved, .now < lease.expires,
           lease.review.matches(action, mode: mode, bundle: "com.apple.TextEdit"),
           let createdDocument, let scan = documentScan(origin, editor: createdDocument), lease.review.editorRef == scan.fieldRef {
            before = (createdDocument, scan, lease.review.taskID, lease.expires)
        }
        var motionVeto: MotionVeto?
        let observation = binding
        let dispatched = await dispatch(action, sessionID: sessionID, mode: mode, repeated: repeated,
                                        askAboutTwin: askAboutTwin, authority: authority, requestedView: view, localRequest: localRequest, ink: ink,
                                        onMotionVeto: { motionVeto = $0 })
        var result = authority.endCommand(dispatched)
        // endCommand distinguishes pre-write failures from committed, uncertain input.
        if action.kind == "move_window", action.args.position == "undo" {
            result = windowHistory.settleRestore(action, sessionID: sessionID, result: result)
            if result.verified {
                pendingRestore = (grant, broker.isButtonUndo(grant), action.id)
            }
        }
        let placement = action.kind == "move_window" || action.kind == "maximize"
        let retainedPlacement = placement && (result.settledPartial ||
            (result.verified && result.dispatchCertainty == .observedEffect))
        if result.dispatchCertainty != .notSent && !retainedPlacement {
            windowHistory.invalidate()
        }
        result.approved = approvedActionID == action.id
        if action.kind == "new_document", result.ok, result.verified, createdDocument != nil,
           activeListTaskID == task, authority.activeRevision == revision,
           let scope = boundScope, let resolved = VerifiedTarget.resolve(scope) {
            documentOrigin = .init(sessionID: sessionID, localTaskID: task, revision: revision,
                                   creationID: action.id, scopeID: scopeID, windowID: resolved.windowID,
                                   draftTaskID: DraftReview.verifiedTask(action))
        } else if let before, activeListTaskID == task, authority.activeRevision == revision,
                  before.scan.binding == binding,
                  before.scan.generation == captureGeneration, !authority.hasUnresolvedWrite {
            documentRefusal = .init(editor: before.editor, before: before.scan, taskID: before.taskID,
                                    commandID: action.id, expires: before.expires, result: result)
        }
        let destination = action.args.target.flatMap { DesktopAppLauncher.applications[$0.lowercased()] }
        broker.returned(grant, result: result, verifiedAppTransition: action.kind == "open" &&
            sourceBundle != nil && destination != nil && sourceBundle != destination,
            opensStep: generalActions && ExecutionBroker.opensStep(action, result))
        if let motionVeto, result.approved, !result.ok, !result.retryable, result.dispatchCertainty == .notSent,
           action.permit?.captureGeneration == captureGeneration, observation == binding,
           broker.lastCommandSettled(grant, command: action.id) {
            pendingMotionVeto = (motionVeto, action, grant, revision, observation)
        }
        if interruptedEdit != nil, result.dispatchCertainty == .possiblySent {
            authority.onInterruptedEditConfirmation { broker.reconcileInterruptedEdit(grant) }
        }
        return result
    }

    /// One number per real control for the length of a goal. A planner's own
    /// numbers can change while the control stays the same.
    private func inputTarget(_ action: DesktopAction, grant: ExecutionBroker.Grant) -> Int? {
        if inputTargets.grant != grant {
            // A connection can serve another task without an interruption revision.
            inputTargets = (grant, [])
            approvedEdits.keys.removeAll()
            approvedSaves.keys.removeAll()
        }
        let control = action.element.map { handles[$0] } ?? (["type", "press"].contains(action.kind) ? focused : nil)
        guard let control else { return nil }
        if let known = inputTargets.controls.firstIndex(of: control) { return known }
        inputTargets.controls.append(control)
        return inputTargets.controls.count - 1
    }

    package func bindUndo(_ grant: ExecutionBroker.Grant, broker: ExecutionBroker, target: DesktopTarget,
                          authority gate: LiveExecutionAuthority) -> Bool {
        guard pendingRestore == nil, authority === gate, let revision = gate.activeRevision, !gate.hasUnresolvedWrite,
              observedTarget == target, let entry = windowHistory.undoEntry(for: target) else { return false }
        return broker.bindUndo(grant, request: .init(entry: entry.identity, origin: entry.originID,
            session: entry.sessionID, bundle: target.bundle, authority: gate, revision: revision,
            deadline: .now.advanced(by: .seconds(30))))
    }

    package func readyUndo(_ grant: ExecutionBroker.Grant, broker: ExecutionBroker, session: String,
                           target: DesktopTarget) -> Bool {
        guard observedTarget == target, let entry = windowHistory.undoEntry(for: target) else { return false }
        return broker.readyUndo(grant, session: session, entry: entry.identity)
    }

    private func restoreWindow(_ action: DesktopAction, sessionID: String, authority: LiveExecutionAuthority,
                               current: @escaping @MainActor () -> Bool,
                               apply: (@escaping @MainActor () -> Bool) async -> DesktopResult) async -> DesktopResult {
        guard pendingRestore == nil, let target = observedTarget, let entry = windowHistory.undoEntry(for: target),
              entry.originID == action.args.value, entry.sessionID == sessionID,
              WindowPlacement.matchesTarget(action, bundle: target.bundle),
              let revision = authority.activeRevision, let permit = action.permit,
              let grant = inputTargets.grant, let broker = isolatedBroker ?? ExecutionBroker.shared,
              let consent = broker.undoConsent(grant, command: action.id, entry: entry.identity, authority: authority)
        else { return .refused("No matching window move to undo.") }

        let authorized = { @MainActor [self] in
            !Task.isCancelled && authority.activeRevision == revision && observedTarget == target &&
                !captureHeld && !scopeRevoked && !invalidated && !hasSecureControl &&
                permit.expiresAt > Date().timeIntervalSince1970 &&
                broker.undoConsent(grant, command: action.id, entry: entry.identity, authority: authority) == consent
        }
        let valid = { @MainActor [self] in
            current() && authorized() && !authority.hasUnresolvedWrite &&
                windowHistory.undoEntry(for: target)?.identity == entry.identity
        }
        guard valid() else { return .refused("Window approval expired.") }
        if consent == .review || action.args.review != nil {
            let request = ActionConfirmation(app: target.bundle, title: "Undo the last window move?",
                detail: "Restore the previous position and size of this window.",
                reason: "This changes only the highlighted window.", mark: entry.applied)
            guard let confirmAction, await confirmAction(request, valid) else {
                return .refused("Window restore was not approved.")
            }
        }
        guard valid() else { return .refused("Window changed before Undo.") }
        approvedActionID = action.id
        return await apply(authorized)
    }

    private func dispatch(_ action: DesktopAction, sessionID: String, mode: BrainExecutionMode, repeated: Bool,
                          askAboutTwin: Bool, authority: LiveExecutionAuthority,
                          requestedView: QuietMenu.RequestedView?, localRequest: String?, ink: PartialInkEvidence?,
                          onMotionVeto: (MotionVeto) -> Void) async -> DesktopResult {
        let approval = approvedLesson
        approvedLesson = nil
        preparedLesson = nil
        let lease = editLease
        clearReview()
        guard !requiresHuman, !Task.isCancelled, mode == .drive || mode == .background else {
            return .refused("Execution disabled")
        }
        guard !captureHeld else {
            return .refused("Capture is held; waiting for a fresh observation")
        }
        guard !scopeRevoked else {
            return .refused("Capture scope revoked")
        }
        guard !hasSecureControl else {
            return .refused("Secure control detected; action blocked")
        }
        #if DEBUG
        let synthetic = syntheticWindow
        let isolated = isolatedBroker != nil && synthetic == nil
        let targeted = synthetic?.target.bundle ?? app?.bundleIdentifier
        #else
        let isolated = isolatedBroker != nil
        let targeted = app?.bundleIdentifier
        #endif
        guard let bundle = isolated ? (isolatedMailBundle ?? isolatedManipulation?.source?.identity.bundleID ?? "com.example.fixture") : targeted else {
            return .refused("Application no longer targeted")
        }
        let independentApp = mode == .drive && lease == nil && !repeated && !askAboutTwin
            ? standaloneOpenBundle(action, request: localRequest) : nil
        func launchStillAllowed() -> Bool {
            guard let independentApp else { return !visualHold }
            return self.standaloneOpenBundle(action, request: localRequest) == independentApp &&
                (!generalActions || generalConsent?() == true)
        }
        guard !visualHold || action.kind == "inspect" || independentApp != nil else {
            return .refused("Visual change has no independently bound AX target")
        }
        let enforcedBinding: CaptureGrantBinding? = (boundScope != nil || action.permit?.captureGeneration != nil)
            ? currentCaptureBinding
            : nil
        guard permits.authorize(action, ownerToken: ownerToken, sessionID: sessionID, bundleID: bundle,
                                now: Date().timeIntervalSince1970, binding: enforcedBinding, authority: authority) else {
            return .refused("Permit rejected")
        }
        // Capability negotiation restricts the command vocabulary only.
        // Every peer, including a paired client, goes through native policy.
        guard let route = ActionRisk.route(action, bundle: bundle, general: generalActions, reviewedEdit: lease != nil) else {
            return .refused("Unsupported action or protected target.")
        }
        if let intent = localRequest.flatMap(CommandIntentParser.everyday), bundle == intent.bundle,
           route != .everyday && route != .inspection {
            return .refused("Use the exact action for this app.")
        }
        if ink != nil && (route != .manipulation || action.kind != "canvas" || action.args.canvas_op != "draw") {
            return .refused("The remaining drawing needs a fresh canvas action.")
        }
        if isolated, route == .mail, let isolatedMail {
            #if DEBUG
            if action.args.operation == "send", let draft = isolatedMail.offlineDraft {
                guard let confirmAction, inputTargets.grant != nil else {
                    return .refused("Mail needs local approval.")
                }
                let identity = binding
                let result = await isolatedMail.simulateSend(action, draft: draft, authority: authority,
                    repeated: repeated, pace: actionPace, sleep: paceSleep, risk: {
                        guard self.isolatedMail?.offlineDraft === draft,
                              self.manipulationCurrent(action, authority: authority, identity: identity),
                              let reason = ActionRisk.danger(in: "Send") else { return .refuse("Mail review expired.") }
                        return self.gated(.ask(reason), .press, on: nil, roles: [])
                    }, confirm: { question, valid in
                        await confirmAction(question) {
                            valid() && self.isolatedMail?.offlineDraft === draft &&
                                self.manipulationCurrent(action, authority: authority, identity: identity)
                        }
                    })
                if result.dispatchCertainty != .notSent { approvedActionID = action.id }
                return result
            }
            #endif
            return await performMail(action, using: isolatedMail, authority: authority, repeated: repeated)
        }
        if isolated, route == .manipulation, let boundary = isolatedManipulation {
            let saved = binding
            return await ManipulationDispatch.run(action, boundary: boundary, authority: authority, ink: ink, current: {
                self.manipulationCurrent(action, authority: authority, identity: saved)
            }, approval: { title, detail, picture in
                self.manipulationApproval(action, app: bundle, title: title, detail: detail,
                                          picture: picture, authority: authority, identity: saved)
            }, forceReview: repeated || action.args.review != nil, speed: actionPace, onMotionVeto: onMotionVeto)
        }
        guard !isolated else { return .failure("Window or Accessibility unavailable") }
        guard !generalActions || (mode == .drive && generalConsent?() == true && confirmAction != nil) else {
            return .refused("Pip can’t type or click until you allow your pointer and keyboard on this Mac.")
        }
        #if DEBUG
        if let synthetic {
            if route == .window, action.kind == "move_window", action.args.position == "undo",
               let press = synthetic.press {
                return await restoreWindow(action, sessionID: sessionID, authority: authority,
                    current: { self.syntheticWindow?.target == synthetic.target }) { authorized in
                    guard authorized() else { return .refused("Window approval expired.") }
                    return await press(action)
                }
            }
            if route == .window, action.kind == "move_window", action.args.position != "undo",
               isolatedBroker != nil, let place = synthetic.place, authority.commitWrite() {
                return place(action, windowHistory)
            }
            if route == .activate, let independentApp, let open = synthetic.openApp,
               launchStillAllowed(), authority.commitWrite() {
                return open(independentApp)
            }
            guard route == .button, let press = synthetic.press else { return .refused("No synthetic input") }
            if let review = synthetic.reviewPress {
                guard let ref = action.element, let (frame, generation) = visualFrame,
                      let stream = visualStream, let scan = lastObservation else {
                    return .refused("Missing synthetic button")
                }
                let identity = binding
                var effect = GeneralAction.Effect.none
                return await GeneralAction.perform(action, authority: authority, risk: .ask("Review button"),
                    confirm: { _ in await review(action) },
                    current: {
                        self.observationCurrent(identity) && generation == self.captureGeneration &&
                            stream.matches(frame, exactRevision: true)
                    }, recheck: { .ask("Review button") },
                    ready: {
                        guard let controls = self.currentControls(), !controls.sensitive,
                              Self.describesSameControls(scan, controls.observation) else { return false }
                        return self.buttonHit(ref, in: scan, scope: frame.scope)
                    },
                    write: {
                        self.visualFrame = nil
                        let result = await press(action)
                        if result.verified { effect = .verified(result.message) }
                        return .delivered
                    }, effect: { effect }, evidence: "Synthetic button")
            }
            guard authority.commitWrite() else {
                return .refused("No synthetic input")
            }
            visualFrame = nil
            return await press(action)
        }
        #endif
        guard let target = app, let observedTarget, target.bundleIdentifier == bundle
        else { return .refused("Application no longer targeted") }
        var behind = mode == .background || worksBehind
        if worksBehind {
            let need = frontNeed(action, route: route, target: target, bundle: bundle, asksAgain: repeated || askAboutTwin)
            if need != .none {
                if let window {
                    let root = AXUIElementCreateApplication(target.processIdentifier)
                    AXUIElementSetMessagingTimeout(root, 0.04)
                    guard !invalidated, bindingMatches(root: root, window: window) else {
                        return .refused("Observed layout changed", refresh: layerStatus == .complete)
                    }
                }
                let name = target.localizedName ?? "The app"
                guard await comeForward(need, target: target, observed: observedTarget, name: name, authority: authority) else {
                    return .refused(FrontStep.refusal(name, opening: need == .turn))
                }
                behind = need == .turn
            }
        }
        let fromBehind = behind
        guard fromBehind || (target.isActive && observedTarget == DesktopTarget.foreground())
        else { return .refused("Application no longer targeted") }
        if lease != nil || (action.id.hasPrefix("review-") && action.kind != "lesson_press") ||
            // General sessions classify text natively and ask in place instead.
            (!generalActions && (action.kind == "ax_set" || action.args.expect == "new_document" ||
                (action.kind == "type" && createdDocument != nil))) {
            guard let lease, lease.permits(action, mode: mode, bundle: bundle,
                                          current: editorIdentity(lease.review)) else {
                return .refused("Edit approval expired or target changed")
            }
        }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        if let window {
            guard scopeMatches(root: root, window: window) else { return .refused("Target changed") }
            if action.kind != "inspect" {
                if applyPinnedStale() {
                    return .refused("Observed layout changed", refresh: true)
                }
                guard !invalidated, bindingMatches(root: root, window: window) else {
                    return .refused("Observed layout changed", refresh: layerStatus == .complete)
                }
            }
        }
        if route == .activate, activeLayer == nil, mode == .drive, requiredDocument == nil, requiredPID == nil {
            createdDocument = nil
            return await DesktopAppLauncher.open(action, authority: authority, stillAllowed: launchStillAllowed)
        }
        if route == .newDocument {
            // A recognized standalone Open panel can supply its own New
            // Document button. A nested sheet or any other layer stays blocked.
            guard AXActiveLayer.permitsCreation(layer: activeLayer, window: window), mode == .drive,
                  requiredDocument == nil, requiredPID == nil, action.element == nil,
                  bundle == "com.apple.TextEdit" else {
                return .refused(NewDocumentPredicate.windowKind.message)
            }
            guard createdDocument == nil, !authority.hasUnresolvedWrite else {
                return .refused(NewDocumentPredicate.authority.message)
            }
            let revision = authority.activeRevision
            let result = await NewDocumentAction.create(target: target, observedWindow: window, authority: authority) { win, field in
                guard let expected = DesktopTarget(pid: target.processIdentifier, bundle: bundle, window: win) else {
                    return .identity
                }
                var probe = AXBlankDraftProbe<AXUIElement>()
                for sample in 0..<2 {
                    guard !Task.isCancelled, revision != nil, authority.activeRevision == revision,
                          DesktopTarget.foreground() == expected else { return .identity }
                    let observation = self.observe(matching: expected)
                    guard self.scanStatus == .complete, !self.requiresHuman, !self.hasSecureControl,
                          self.activeLayer == nil, self.window == win, self.focused == field else { return .identity }
                    if let failure = NewDocumentAction.blankDocumentFailure(win, field: field, root: root,
                                                                           pid: target.processIdentifier) {
                        return failure
                    }
                    let value = field.editorText
                    let selection = field.selectedRange
                    let writable = field.insertionAttribute(bundle: bundle, text: value, selection: selection,
                                                            allowBlankValue: true) != nil
                    let stable = probe.observe(observation, window: win, field: field, text: value,
                                               selection: selection, writable: writable) { field, window, ref in
                        self.ownsFocusedEditor(field, in: window, ref: ref)
                    }
                    if sample == 1 {
                        guard stable else { return .stable }
                    } else {
                        do { try await Task.sleep(for: .milliseconds(50)) } catch { return .authority }
                    }
                }
                return nil
            }
            if result.verified, let window = self.window, let focused {
                self.createdDocument = (window, focused)
                self.madeDocument = (target.processIdentifier, window, focused)
            }
            return result
        }
        if action.kind == "verify", action.args.expect == bundle {
            if worksBehind, !target.isActive, !target.isTerminated { return .inspection("The app Pip is working in is still open") }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                return .failure("Expected application is not frontmost")
            }
            return .inspection("Foreground application identity matched")
        }
        guard let window else { return .failure("Window or Accessibility unavailable") }
        guard window == (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)),
              documentMatches(window) else { return .refused("Window changed") }
        if let boundScope, let currentBounds = AXTreeCrawler.frameAttribute(window) {
            let currentDisplay = DisplayGeometry.containing(windowBounds: currentBounds, in: WindowDisplay.currentDisplayGeometries())
            let currentScope = WindowCaptureScope(
                pid: target.processIdentifier,
                bundle: bundle,
                windowID: boundScope.windowID,
                bounds: currentBounds,
                display: currentDisplay
            )
            if let reason = invalidateIfScopeChanged(currentScope: currentScope) {
                return .refused("Capture scope invalidated: \(reason.rawValue)")
            }
        }
        var referenced: AXUIElement?
        if let id = action.element {
            guard scanAllows(action) else { return .refused("AX subtree incomplete", refresh: true) }
            // Only a press may name one of several controls with the same label.
            let pressing = generalActions && ["ax_press", "click"].contains(action.kind)
            let row = snapshots[id]?.role == kAXRowRole
            guard !row || action.kind == "select" else {
                return .refused("A row can only be selected by its name.", refresh: true)
            }
            guard let el = handles[id], let old = snapshots[id],
                  old.ambiguous != true || (pressing || row) && old.sameLabel != nil, path(el, through: activeLayer ?? window) == ancestry[id],
                  ancestry[id] != nil, old.role == el.string(kAXRoleAttribute),
                  !generalActions || fullNames[id] == currentName(el, role: old.role),
                  row || old.label == label(el), old.enabled, el.bool(kAXEnabledAttribute) != false,
                  pressing ? el.sensitivity(in: bundle) != .blocking : !el.sensitive
            else { return .refused("Stale, disabled or ambiguous AX reference", refresh: true) }
            if webFrames.contains(el), let refusal = coverHold(el, role: old.role, observed: old.frame,
                kind: action.kind, mode: mode, window: window) { return refusal }
            let frame = AXTreeCrawler.frameAttribute(el) ?? .zero
            if old.frame != [frame.minX, frame.minY, frame.width, frame.height] {
                guard executingSpoken == nil else { return .refused("Point again. The control moved.") }
                let rescanned = rescanForReidentification(target: target, window: window, bundle: bundle)
                let resolved = Self.resolveMovedControl(
                    ref: id,
                    original: lastObservation,
                    current: rescanned?.observation,
                    originalScope: lastObservationScope,
                    currentScope: rescanned?.scope,
                    isCovered: {
                        mode == .drive && !self.hit(el, point: CGPoint(x: frame.midX, y: frame.midY))
                    }
                )
                switch resolved {
                case .success:
                    guard let unshapedSnapshot = rescanned?.unshaped[id] else {
                        return .refused("Control moved: \(TargetRefusal.unavailable.message)", refresh: true)
                    }
                    snapshots[id] = unshapedSnapshot
                    if let updatedPath = rescanned?.ancestries[id] {
                        ancestry[id] = updatedPath
                    }
                    if let fresh = rescanned?.observation {
                        lastObservation = fresh
                    }
                case .failure(let refusal):
                    return .refused("Control moved: \(refusal.message)", refresh: true)
                }
            } else if let covered = refuseIfUnmovedCovered(
                el, role: old.role, observed: old.frame, kind: action.kind, mode: mode, window: window
            ) {
                return covered
            }
            referenced = el
        }
        if action.kind == "type" || action.kind == "ax_set" {
            let created = createdDocument
            if action.args.expect == "new_document" {
                guard mode == .drive, bundle == "com.apple.TextEdit", let created,
                      created.window == window, created.field == focused,
                      action.kind == "type" || referenced == created.field,
                      NewDocumentAction.blankDocument(window, field: created.field, root: root,
                                                      pid: target.processIdentifier),
                      !Task.isCancelled, target.isActive else {
                    return .refused("New blank document changed before editing")
                }
            }
        }
        let observedDocument = surface?.document
        let groundedWindows = { [self] () -> [AXUIElement]? in
            guard let observedDocument, app == target, self.window == window,
                  !target.isTerminated, fromBehind || target.isActive else { return nil }
            var owner: pid_t = 0
            guard AXUIElementGetPid(window, &owner) == .success else { return nil }
            let windows = root.read(kAXWindowsAttribute) as? [AXUIElement]
            guard GeneralAction.matchesWindow(window, windows: windows,
                focused: root.element(kAXFocusedWindowAttribute), main: root.element(kAXMainWindowAttribute),
                behind: fromBehind && !target.isActive, owner: owner, pid: target.processIdentifier,
                document: window.documentReference, observedDocument: observedDocument) else { return nil }
            return windows
        }
        let grounded = { groundedWindows() != nil }
        let sameWindow = { [self] in
            (!generalActions || generalConsent?() == true) &&
                authority.isActive && !Task.isCancelled && !target.isTerminated && (fromBehind || target.isActive)
                && app == target && self.window == window && documentMatches(window)
                && (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == window
        }
        let stillCurrent = { [self] in sameWindow() && bindingMatches(root: root, window: window) }
        let controls = AXPresentationControls(window: window, authority: authority,
                                              stillCurrent: { stillCurrent() && grounded() },
                                              readbackCurrent: { sameWindow() && grounded() }) { [self] menu in
            let layer = transientLayer(root: root, window: window)
            return layer.1 == .complete && layer.0 == menu
        }
        if activeLayer != nil && !["ax_press", "click", "focus", "ax_set", "verify", "inspect"].contains(action.kind),
           !generalActions || !["select", "type", "press"].contains(action.kind) {
            return .refused("An active transient obscures the window")
        }
        if (["press", "type", "scroll"] + (generalActions ? ["menu", "pixel_click"] : [])).contains(action.kind),
           !scanAllows(action) {
            return .refused("AX subtree incomplete", refresh: true)
        }
        let context = GeneralContext(target: target, bundle: bundle, root: root, window: window, mode: mode, behind: fromBehind,
                                     authority: authority, repeated: repeated, stillCurrent: stillCurrent,
                                     selectionReady: { [self] in
                                         sameWindow() && bindingMatches(root: root, window: window, checkSelection: true)
                                     }, sameWindow: sameWindow,
                                     groundedWindows: groundedWindows,
                                     sameFocus: { [self] in
                                         sameWindow() && scopeMatches(root: root, window: window) &&
                                             root.element(kAXFocusedUIElementAttribute) == focused
                                     })
        // Only typing its name and Return may follow a new folder.
        if route != .text, route != .shortcut { madeFolder = nil }
        switch route {
        case .everyday:
            guard let intent = EverydayIntent.checked(signed: action.args, local: localRequest),
                  mode == .drive, !fromBehind, target.isActive, isAppleSigned(target, bundle: bundle),
                  windowIsClear(window), !hasSensitiveContent, readsText, !repeated,
                  let readGate, readGate.isConnected(to: self) else {
                return .refused("Use one exact request in a clear Notes, Finder or TextEdit window.")
            }
            let identity = binding, task = readGate.task
            let adapter = everydayAccessibility(context)
            return await adapter.run(intent, action: action, authority: authority, pace: actionPace, sleep: paceSleep,
                confirm: { step in confirmation(action, title: step.title, detail: step.detail, text: step.text, in: context) },
                current: context.stillCurrent, selectionReady: context.selectionReady,
                grounded: { [self] in
                    observationCurrent(identity) && readsText && readGate.task == task && windowIsClear(window) &&
                        readGate.isConnected(to: self) && !hasSensitiveContent && generalConsent?() == true &&
                        context.grounded() && target.isActive
                }, hold: { [self] node, role, frame in
                    coverHold(node, role: role, observed: frame, kind: action.kind, mode: mode, window: window)
                })
        case .mail:
            guard mode == .drive, target.isActive, isAppleSigned(target, bundle: bundle),
                  windowIsClear(window), !hasSensitiveContent, readsText,
                  let readGate, readGate.isConnected(to: self) else {
                return .refused("Mail requires a clear foreground Apple Mail window with text sharing enabled.")
            }
            let identity = binding, task = readGate.task
            let adapter = MailAccessibility(root: root, window: window, pid: target.processIdentifier,
                containers: selectionContainers, selection: { [self] in currentSelection(in: window) },
                name: { [self] row in
                    AXScreenReading.name(of: row, focused: focused, reader: reader(.window()))
                }, native: { [self] element in
                    guard context.owns(element), let chain = path(element, through: window) else { return false }
                    return ReadContentGate.Place(roles: chain.map { $0.string(kAXRoleAttribute) }) == .native
                }, controls: { [self] in
                    let budget = AXReadBudget(deadline: .now + .milliseconds(350))
                    let scan = AXTraversal.scan([window], limit: Self.generalScanLimit,
                                                withinBudget: { budget.available }, children: children)
                    return scan.status == .complete ? scan.nodes : nil
                })
            let workflow = MailWorkflow(snapshot: adapter.snapshot, write: adapter.write,
                selectionReady: context.selectionReady, current: { [self] in
                    context.sameFocus() && observationCurrent(identity) && windowIsClear(window)
                }, grounded: { [self] in
                    observationCurrent(identity) && readsText && readGate.task == task &&
                        readGate.isConnected(to: self) && !hasSensitiveContent && generalConsent?() == true &&
                        context.grounded() && target.isActive
                }, reviewState: mailReview, makeHold: { input, menuScope in
                    adapter.makeHold(input, menuScope: menuScope, takeStale: { self.applyPinnedStale() },
                        contains: { list, hit in
                            self.path(hit, through: list, budget: .init(deadline: .now + .milliseconds(150))) != nil
                        })
                }, liveMailbox: adapter.liveMailbox, readSelectedRows: adapter.readSelectedRows,
                finalEvidence: { request, scope in
                    let latest = adapter.snapshot(request, searchScope: scope)
                    return self.applyPinnedStale() ? nil : latest
                })
            return await performMail(action, using: workflow, authority: authority, repeated: repeated)
        case .manipulation:
            return await performManipulation(action, in: context, repeated: repeated, ink: ink, onMotionVeto: onMotionVeto)
        case .button:
            guard let ref = action.element, let control = referenced, let snapshot = snapshots[ref] else {
                return .refused("Use an observed control")
            }
            guard generalActions || legacyPressAllowed(action, control: control, snapshot: snapshot) else {
                return .refused("This client can only press a verified presentation control.")
            }
            return await pressGeneral(action, control: control, snapshot: snapshot, askAboutTwin: askAboutTwin, in: context)
        case .menu: return await menuGeneral(action, in: context, request: requestedView)
        case .pixel: return await pixelGeneral(action, in: context)
        case .shortcut:
            // Caret and selection keys keep their exact, silent AX route.
            if action.args.review == nil, !repeated, let keys = action.args.keys, let field = focused, isObservedEditor(field),
               let text = field.editorText, let range = field.selectedRange,
               AXPresentationPolicy.selection(keys: keys, value: text, current: range) != nil {
                guard action.element == nil || referenced == field else {
                    return .refused("Selection target changed.")
                }
                let ref = handles.first { $0.value == field }?.key
                let snapshot = ref.flatMap { snapshots[$0] }
                let observed = snapshot?.frame ?? []
                return await controls.shortcut(keys, field: field, root: root, pace: actionPace, sleep: paceSleep, hold: {
                    self.coverHold(field, role: snapshot?.role ?? field.string(kAXRoleAttribute),
                                   observed: observed, kind: action.kind, mode: mode, window: window)
                })
            }
            guard generalActions else { return .refused("This client cannot send keystrokes.") }
            if !repeated, let field = focused, returnIsText(action, target: target, bundle: bundle, window: window) {
                return await textGeneral(action, field: field, lease: nil, line: "\n", in: context)
            }
            return await shortcutGeneral(action, in: context)
        case .text:
            guard lease == nil || !repeated else { return .refused("This text may already have been typed.") }
            defer { createdDocument = nil }
            guard let field = action.kind == "type" ? focused : referenced else {
                return .refused("Text needs a focused, ordinary field", refresh: true)
            }
            // Type writes the focused field, which may not be the named element checked above.
            if referenced != field, let ref = handles.first(where: { $0.value == field })?.key,
               let old = snapshots[ref],
               let covered = refuseIfUnmovedCovered(
                   field, role: old.role, observed: old.frame, kind: action.kind, mode: mode, window: window
               ) {
                return covered
            }
            let result = await textGeneral(action, field: field, lease: lease, in: context)
            // An edit that cannot be read back ends the run of silent steps.
            if !result.verified, result.dispatchCertainty != .notSent { madeDocument = nil }
            if madeFolder?.field == field, result.verified {
                madeFolder?.folder.typed = field.editorText
            } else if result.dispatchCertainty != .notSent { madeFolder = nil }
            return result
        case .choice:
            guard let ref = action.element, let control = referenced, let snapshot = snapshots[ref] else {
                return .refused("Use an observed control")
            }
            if snapshot.role == kAXRowRole {
                return await selectRow(action, row: control, snapshot: snapshot, in: context)
            }
            if !generalActions {
                guard let choice = action.args.value, let state = presentationStates[ref],
                      case .choice(let value) = state,
                      AXPresentationControls.state(control, role: snapshot.role) == state,
                      AXControlPolicy.uniqueRef(matching: snapshot.label, in: Array(snapshots.values)) == ref,
                      AXPresentationPolicy.acceptsSelection(label: snapshot.label, current: value, requested: choice)
                else { return .refused("Unsupported presentation setting.") }
            }
            return await selectGeneral(action, control: control, snapshot: snapshot, in: context)
        case .navigation:
            if repeated || action.args.review != nil {
                let identity = binding
                guard let ask = confirmation(action, title: action.kind == "scroll" ? "Scroll again?" : "Move the focus again?",
                                             detail: windowDetail(window), in: context),
                      await ask(repeated ? "This may already have been sent." : "This step was flagged for your approval.") else {
                    return .refused("You did not approve this step.")
                }
                guard stillCurrent(), observationCurrent(identity), let permit = action.permit,
                      permit.expiresAt > Date().timeIntervalSince1970 else {
                    return .refused("The window changed before the action. Nothing was sent.")
                }
            }
            if action.kind == "focus" {
                guard let el = referenced, let ref = action.element, let chain = ancestry[ref],
                      QuietFocus.risk(RiskControl(el, chain: chain, window: window, bundle: bundle),
                                      appleSigned: isAppleSigned(target, bundle: bundle),
                                      windowClear: windowIsClear(window)) == .run,
                      el.editable, stillCurrent(), context.owns(el), grounded()
                else { return .refused("Cannot focus element") }
                // Approval is an await, and this write does not go through GeneralAction.
                // The check is the last step before the focus attribute is set.
                if repeated || action.args.review != nil || webFrames.contains(el) {
                    if let refusal = coverHold(
                        el, role: snapshots[ref]?.role ?? el.string(kAXRoleAttribute),
                        observed: snapshots[ref]?.frame ?? [],
                        kind: action.kind, mode: mode, window: window
                    ) { return refusal }
                }
                guard el.set(kAXFocusedAttribute, kCFBooleanTrue, authority: authority) else { return .failure("Focus change unverified") }
                return await verify("AX focus matched") {
                    sameWindow() && root.element(kAXFocusedUIElementAttribute) == el && context.owns(el) && grounded()
                }
            }
            let bars = handles.filter { _, element in
                element.string(kAXRoleAttribute) == kAXScrollBarRole &&
                    element.string(kAXOrientationAttribute) == kAXVerticalOrientationValue
            }
            guard scanStatus == .complete, bars.count == 1, let (ref, bar) = bars.first,
                  action.element == nil || action.element == ref, let chain = ancestry[ref],
                  bar.accepts(kAXValueAttribute) else {
                return .refused("No unambiguous, writable vertical AX scrollbar")
            }
            let barRole = snapshots[ref]?.role ?? (kAXScrollBarRole as String)
            let barFrame = snapshots[ref]?.frame ?? Self.recordedFrame(bar)
            return await AXDesktopEffect.scroll(action, authority: authority,
                                                pace: actionPace, sleep: paceSleep, current: {
                stillCurrent() && bar.element(kAXWindowAttribute) == window &&
                    path(bar, through: activeLayer ?? window) == chain && !bar.sensitive &&
                    bar.bool(kAXEnabledAttribute) != false &&
                    bar.string(kAXOrientationAttribute) == kAXVerticalOrientationValue && grounded()
            }, hold: {
                self.coverHold(bar, role: barRole, observed: barFrame, kind: action.kind,
                               mode: mode, window: window)
            }, read: {
                (bar.read(kAXValueAttribute) as? NSNumber)?.doubleValue
            }, write: {
                AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: $0)) == .success
            })
        case .reviewedGesture:
            return await performReviewed(action, authority: authority, window: window, stillCurrent: stillCurrent)
        case .visual:
            guard mode == .drive, scanStatus == .complete, let permit = action.permit,
                  let scope = boundScope, scope.windowID > 0, scope.display != nil,
                  scope.pid == target.processIdentifier, scope.bundle == bundle,
                  let expected = action.args.expect, let revision = authority.activeRevision
            else { return .refused("Complete foreground window observation required") }
            let button: AXElementSnapshot
            let point: CGPoint
            let lesson = action.kind == "lesson_press"
            let nativeLesson = lesson && bundle != VerifiedTarget.photoshop
            if lesson {
                guard let (review, signed) = approval, signed == action, lessonMatches(review, action),
                      referenced == review.handle else { return .refused("Lesson approval expired") }
                button = review.control
                let f = button.frame
                point = CGPoint(x: f[0] + f[2] / 2, y: f[1] + f[3] / 2)
            } else {
                guard let visual = visualTarget(action) else { return .refused("Unbound visual target") }
                (button, point) = visual
            }
            let id = button.ref
            guard let control = handles[id], let pathBefore = ancestry[id],
                  let rect = AXTreeCrawler.frameAttribute(control),
                  button.frame == [rect.minX, rect.minY, rect.width, rect.height],
                  scope.bounds.contains(point), rect.contains(point),
                  scope.display?.bounds.contains(point) == true,
                  path(control, through: window) == pathBefore,
                  control.element(kAXWindowAttribute) == window, !control.sensitive,
                  control.string(kAXRoleAttribute) == kAXButtonRole,
                  control.bool(kAXEnabledAttribute) == true, control.rawLabel == button.label,
                  stillCurrent(), VerifiedTarget.resolve(scope) == scope,
                  AXTreeCrawler.frameAttribute(window) == scope.bounds,
                  AXIsProcessTrusted()
            else { return .refused("Button changed or obscured") }
            guard stillCurrent(), hit(control, point: point), control.rawLabel == button.label,
                  !nativeLesson || nativeLessonControl(ref: id),
                  control.bool(kAXEnabledAttribute) == true, AXTreeCrawler.frameAttribute(control) == rect,
                  currentCaptureBinding.isActionable, !invalidated, !visualHold, !requiresHuman,
                  permit.captureGeneration == captureGeneration, permit.windowID == scope.windowID,
                  target.isActive, AXIsProcessTrusted(), authority.activeRevision == revision
            else { return .refused("Window authorization expired") }
            let initialVisual: (VisualFrameBinding, UInt64)?
            if !lesson {
                guard let (frame, generation) = visualFrame, generation == captureGeneration,
                      visualStream?.matches(frame) == true
                else { return .refused("Window image changed or expired") }
                initialVisual = (frame, generation)
            } else {
                initialVisual = nil
            }
            let facts = RiskControl(control, chain: pathBefore, window: window, bundle: bundle)
            let risk = gated(generalActions ? ActionRisk.drivePress(facts) : .press(facts),
                             .press, on: facts, chain: pathBefore)
            guard risk == .run || (lesson && risk.asks), stillCurrent() else {
                return .refused("This button needs an explicit native decision.")
            }
            let pace = actionPace
            let sleep = paceSleep
            guard await pace.pauseBeforeAction(using: sleep),
                  stillCurrent(), hit(control, point: point), control.rawLabel == button.label,
                  !nativeLesson || nativeLessonControl(ref: id),
                  control.bool(kAXEnabledAttribute) == true, AXTreeCrawler.frameAttribute(control) == rect,
                  currentCaptureBinding.isActionable, !invalidated, !visualHold, !requiresHuman,
                  permit.captureGeneration == captureGeneration, permit.windowID == scope.windowID,
                  target.isActive, AXIsProcessTrusted(), authority.activeRevision == revision
            else { return .refused("Window authorization expired") }
            let freshFacts = RiskControl(control, chain: pathBefore, window: window, bundle: bundle)
            let freshRisk = gated(generalActions ? ActionRisk.drivePress(freshFacts) : .press(freshFacts),
                                  .press, on: freshFacts, chain: pathBefore)
            // Slow frame and hit reads finish before the picture is compared again.
            if let refusal = FinalAuthorization.allow(hold: {
                self.coverHold(control, role: kAXButtonRole as String, observed: button.frame,
                               kind: action.kind, mode: mode, window: window)
            }, image: {
                let imageStillMatches: Bool
                if let (frame, generation) = initialVisual {
                    if let (nowFrame, nowGeneration) = self.visualFrame, nowGeneration == generation,
                       nowGeneration == self.captureGeneration, nowFrame.seq == frame.seq,
                       nowFrame.scope == frame.scope, nowFrame.captureGeneration == frame.captureGeneration,
                       nowFrame.layoutRevision == frame.layoutRevision, nowFrame.timestamp == frame.timestamp,
                       self.visualStream?.matches(nowFrame) == true {
                        imageStillMatches = true
                    } else {
                        imageStillMatches = false
                    }
                } else {
                    imageStillMatches = true
                }
                guard Self.visualPostPauseAllowed(
                    imageMatches: imageStillMatches,
                    expectedRisk: risk,
                    currentRisk: freshRisk,
                    allowLessonAsk: lesson
                ) else {
                    return .refused(imageStillMatches
                        ? "This button needs an explicit native decision."
                        : "Window image changed or expired")
                }
                return nil
            }) { return refusal }
            guard permit.expiresAt > Date().timeIntervalSince1970, authority.commitWrite()
            else { return .refused("Window authorization expired") }
            visualFrame = nil
            guard AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
                return .failure("Button effect unknown")
            }
            if lesson {
                guard sameWindow(), authority.activeRevision == revision,
                      let fresh = await waitForLessonEffect(expected, replacing: button.label),
                      let ref = AXControlPolicy.uniqueRef(matching: expected, in: fresh.elements),
                      let next = handles[ref], let frame = AXTreeCrawler.frameAttribute(next),
                      frame.intersects(scope.bounds), next.bool("AXHidden") != true,
                      expected == "Background Removed" ? guidanceFrame(ref: ref) == frame :
                        VerifiedTarget.button(expected, in: fresh.elements)?.ref == ref,
                      !nativeLesson || nativeLessonControl(ref: ref),
                      sameWindow(), authority.activeRevision == revision else {
                    return .failure("Lesson effect unverified. Check the target before continuing.")
                }
                return .success("New lesson control or status observed: " + expected)
            }
            return await verify("Visual button title changed to " + expected) {
                sameWindow() && authority.activeRevision == revision && self.currentCaptureBinding.isActionable &&
                    self.boundScope == scope && control.element(kAXWindowAttribute) == window &&
                    control.string(kAXRoleAttribute) == kAXButtonRole && control.rawLabel == expected
            }
        case .slider:
            guard let ref = action.element, let el = referenced, let old = snapshots[ref],
                  let state = presentationStates[ref], let value = action.args.value,
                  old.label == el.rawLabel, el.bool(kAXEnabledAttribute) == true,
                  AXControlPolicy.uniqueRef(matching: old.label, in: Array(snapshots.values)) == ref,
                  AXPresentationControls.state(el, role: old.role) == state else {
                return .failure("Expected a unique, unchanged presentation control")
            }
            guard let chain = ancestry[ref],
                  ActionRisk.slider(RiskControl(el, chain: chain, window: window, bundle: bundle)) == .run
            else { return .refused("Cannot verify a native presentation slider.") }
            return await controls.moveSlider(el, snapshot: old, state: state, percent: value)
        case .inspection where action.kind == "inspect":
            guard let name = action.args.app, !name.isEmpty,
                  name == bundle || name == target.localizedName ||
                  DesktopAppLauncher.applications[name.lowercased()] == bundle else {
                return .refused("Inspection requires the exact targeted application")
            }
            return .inspection("Selected window inspected")
        case .inspection:
            guard let fresh = observe(bundleID: bundle), fresh.scanStatus == AXScanStatus.complete.rawValue, self.window == window,
                  app?.processIdentifier == target.processIdentifier, !fresh.elements.isEmpty else {
                return .refused("No fresh accessibility targets in the observed window")
            }
            guard let expected = action.args.expect,
                  let id = AXControlPolicy.uniqueRef(matching: expected, in: fresh.elements),
                  let el = handles[id], el.rawLabel == expected, snapshots[id]?.ambiguous != true else {
                return .failure("Expected accessible label was missing or ambiguous")
            }
            return .inspection("Unique AX label matched")
        case .window:
            guard window.string(kAXRoleAttribute) == kAXWindowRole,
                  stillCurrent() else {
                return .refused("Cannot change this window")
            }
            if action.kind == "move_window", action.args.position == "undo" {
                return await restoreWindow(action, sessionID: sessionID, authority: authority,
                    current: { stillCurrent() }) { authorized in
                    await WindowPlacement.apply(action, to: window, bundle: bundle, history: windowHistory,
                                                authority: authority, restoreAuthorized: authorized)
                }
            }
            return await WindowPlacement.apply(action, to: window, bundle: bundle, history: windowHistory, authority: authority)
        case .activate, .newDocument:
            return .refused("Cannot activate this app or create a document in this window.")
        }
    }

    /// An unread part of the window may hold a password field or a dialog.
    private func scanAllows(_ action: DesktopAction) -> Bool {
        Self.scanAllows(action.kind, scan: scanStatus, layer: layerStatus, general: generalActions)
    }

    nonisolated static func scanAllows(_ kind: String, scan: AXScanStatus, layer: AXScanStatus, general: Bool) -> Bool {
        scan == .complete && layer == .complete
    }

    private struct GeneralContext {
        let target: NSRunningApplication
        let bundle: String
        let root, window: AXUIElement
        let mode: BrainExecutionMode
        /// The window may be behind another app. Nothing here may rely on focus or the pointer.
        let behind: Bool
        let authority: LiveExecutionAuthority
        let repeated: Bool
        let stillCurrent: () -> Bool
        let selectionReady: () -> Bool
        let sameWindow: () -> Bool
        let groundedWindows: () -> [AXUIElement]?
        func grounded() -> Bool { groundedWindows() != nil }

        @MainActor func owns(_ control: AXUIElement) -> Bool {
            var owner: pid_t = 0
            return AXUIElementGetPid(control, &owner) == .success && owner == target.processIdentifier &&
                control.element(kAXWindowAttribute) == window
        }

        /// Known document-creation commands may move focus. A missing AX
        /// attribute alone is never evidence that a new window appeared.
        @MainActor func openedWindow(_ opening: GeneralAction.WindowOpening<AXUIElement>) -> Bool {
            guard opening.before != nil, !target.isTerminated, target.isActive,
                  let next = root.element(kAXFocusedWindowAttribute),
                  let now = root.read(kAXWindowsAttribute) as? [AXUIElement], opening.opened(next, in: now)
            else { return false }
            var owner: pid_t = 0
            return AXUIElementGetPid(next, &owner) == .success && owner == target.processIdentifier
        }

        // Intermediate identity checks. Dispatch and the final write both scan all layers.
        let sameFocus: () -> Bool
    }

    /// What a step needs before it can run in a window that may be behind.
    private func frontNeed(_ action: DesktopAction, route: ActionRisk.Route, target: NSRunningApplication,
                           bundle: String, asksAgain: Bool) -> FrontStep.Need {
        var facts = FrontStep.Facts(route: route)
        guard let window else { return FrontStep.need(facts) }
        switch route {
        case .shortcut:
            let root = AXUIElementCreateApplication(target.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.04)
            guard let raw = action.args.keys, let keys = ActionRisk.canonicalKeys(raw) else { break }
            if let field = focused, let text = field.editorText, let range = field.selectedRange, isObservedEditor(field),
               AXPresentationPolicy.selection(keys: raw, value: text, current: range) != nil {
                facts.hasQuietRoute = true
            } else if !asksAgain, returnIsText(action, target: target, bundle: bundle, window: window) {
                facts.hasQuietRoute = true
            } else {
                facts.hasQuietRoute = shortcutMenuMatch(keys, root: root, window: window, bundle: bundle) != nil
            }
        case .button:
            guard let ref = action.element, let control = handles[ref], let snapshot = snapshots[ref],
                  let chain = ancestry[ref] else { break }
            facts.opensMenu = [kAXPopUpButtonRole, kAXMenuButtonRole].contains(snapshot.role)
            let controlFacts = RiskControl(control, chain: chain, window: window, bundle: bundle)
            let risk = QuietMenu.buttonRisk(controlFacts, among: snapshot.sameLabel,
                                            appleSigned: isAppleSigned(target, bundle: bundle),
                                            windowClear: windowIsClear(window),
                                            windowTitle: window.string(kAXTitleAttribute))
            facts.needsOutline = (asksAgain || action.args.review != nil || action.args.hasRepeat || snapshot.sameLabel != nil)
                && (asksAgain || action.args.review != nil || (action.args.repeat_index?.number ?? 1) != 1 || risk.asks)
            facts.isVisible = facts.needsOutline ? isVisible(control, pid: target.processIdentifier) : true
        default: break
        }
        return FrontStep.need(facts)
    }

    /// Center and all four inset corners must show this app so a partially
    /// covered control never paints an outline over the front app.
    private func isVisible(_ control: AXUIElement, pid: pid_t) -> Bool {
        guard let frame = AXTreeCrawler.frameAttribute(control) else { return false }
        return isVisible(frame: frame, pid: pid)
    }

    private func isVisible(frame: CGRect, pid: pid_t) -> Bool {
        guard !frame.isEmpty else { return false }
        let dx = min(2, frame.width / 4), dy = min(2, frame.height / 4)
        let points = [
            CGPoint(x: frame.midX, y: frame.midY),
            CGPoint(x: frame.minX + dx, y: frame.minY + dy),
            CGPoint(x: frame.maxX - dx, y: frame.minY + dy),
            CGPoint(x: frame.minX + dx, y: frame.maxY - dy),
            CGPoint(x: frame.maxX - dx, y: frame.maxY - dy)
        ]
        let system = AXUIElementCreateSystemWide()
        for point in points {
            var found: AXUIElement?
            var owner: pid_t = 0
            guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success,
                  let found, AXUIElementGetPid(found, &owner) == .success, owner == pid else { return false }
        }
        return true
    }

    /// Focus can change even if the shortcut never runs. Each activation
    /// attempt crosses its own write boundary, including the AppKit fallback.
    static func requestForeground(authority: LiveExecutionAuthority,
                                  setFrontmost: () -> Bool, activate: () -> Void) -> Bool {
        guard authority.commitWrite() else { return false }
        if setFrontmost() { return true }
        guard authority.commitWrite() else { return false }
        activate()
        return true
    }

    /// Existing Drive approval covers this. It never interrupts the user's typing.
    private func comeForward(_ need: FrontStep.Need, target: NSRunningApplication, observed: DesktopTarget,
                             name: String, authority: LiveExecutionAuthority) async -> Bool {
        guard let takeTurn, generalConsent?() == true, let revision = authority.activeRevision else { return false }
        let inFront = { target.isActive && observed == DesktopTarget.foreground() }
        guard await takeTurn(FrontStep(app: name, opening: need == .turn, inFront: { target.isActive })),
              generalConsent?() == true, authority.activeRevision == revision, !Task.isCancelled else { return false }
        guard !applyPinnedStale() else { return false }
        guard need == .front, !inFront() else { return true }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard Self.requestForeground(authority: authority, setFrontmost: {
            AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
        }, activate: { _ = target.activate() }) else { return false }
        return await Self.confirmForeground(authority: authority, revision: revision, inFront: inFront)
    }

    static func confirmForeground(authority: LiveExecutionAuthority, revision: UInt64,
                                  inFront: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !Task.isCancelled, authority.activeRevision == revision, .now < deadline {
            if inFront() { return authority.settleForeground(revision: revision) }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    private func windowDetail(_ window: AXUIElement, control: RiskControl? = nil) -> String {
        ActionConfirmation.detail(window: window.string(kAXTitleAttribute), control: control)
    }

    private func observationCurrent(_ identity: UUID) -> Bool {
        binding == identity && !invalidated && !visualHold && !requiresHuman && !hasSecureControl &&
            !captureHeld && !scopeRevoked
    }

    private func confirmation(_ action: DesktopAction, title: String, detail: String, place: String? = nil, mark: CGRect? = nil,
                              text: String? = nil, controlName: String? = nil, before: String? = nil, link: RiskControl? = nil,
                              picture: ActionConfirmation.Picture? = nil,
                              in context: GeneralContext) -> ((String) async -> Bool)? {
        guard let confirmAction else { return nil }
        let identity = binding, revision = context.authority.activeRevision
        let name = context.target.localizedName ?? context.bundle
        let site = WebFrameSite.approvalDetail(kind: action.kind, target: link?.frameSite,
            referenced: webFrames.site(action.element.flatMap { handles[$0] }), focused: webFrames.site(focused))
        let detail = site.map { $0 + "\n" + detail } ?? detail
        let question = context.repeated && !title.hasSuffix(" again?")
            ? String(title.dropLast(title.hasSuffix("?") ? 1 : 0)) + " again?" : title
        return { [weak self] reason in
            guard let self else { return false }
            let request = ActionConfirmation(
                app: name, title: question, detail: detail, reason: reason,
                place: place, mark: mark, text: text, picture: picture,
                isLink: link?.role == "AXLink", address: link?.url,
                controlName: controlName, before: before, repeated: context.repeated,
                counted: action.args.hasRepeat, index: action.args.repeat_index?.number,
                total: action.args.repeat_total?.number, everyday: action.kind == "everyday")
            let approved = await confirmAction(request) { [weak self] in
                guard let self, let permit = action.permit else { return false }
                return revision != nil && context.authority.activeRevision == revision &&
                    self.observationCurrent(identity) && permit.expiresAt > Date().timeIntervalSince1970
            }
            if approved { self.approvedActionID = action.id }
            return approved
        }
    }

    private func manipulationCurrent(_ action: DesktopAction, authority: LiveExecutionAuthority, identity: UUID) -> Bool {
        authority.isActive && !Task.isCancelled && generalActions && generalConsent?() == true &&
            observationCurrent(identity) && activeLayer == nil &&
            (action.permit?.expiresAt ?? 0) > Date().timeIntervalSince1970
    }

    private func manipulationApproval(_ action: DesktopAction, app: String, title: String, detail: String,
                                      picture: ActionConfirmation.Picture?, authority: LiveExecutionAuthority,
                                      identity: UUID) -> ((String) async -> Bool)? {
        guard let confirmAction else { return nil }
        let revision = authority.activeRevision
        return { [weak self] reason in
            guard let self else { return false }
            let mail = action.kind == "mail"
            let approval = await confirmAction(.init(app: app, title: title,
                detail: mail ? detail : ActionConfirmation.quoted(detail, limit: .max), reason: reason,
                picture: picture, mailPlan: mail)) {
                revision != nil && authority.activeRevision == revision &&
                    self.manipulationCurrent(action, authority: authority, identity: identity)
            }
            if approval { self.approvedActionID = action.id }
            return approval
        }
    }

    private func performManipulation(_ action: DesktopAction, in context: GeneralContext,
                                     repeated: Bool, ink: PartialInkEvidence?,
                                     onMotionVeto: (MotionVeto) -> Void) async -> DesktopResult {
        guard scanAllows(action), !hasSensitiveContent, requiredDocument == nil, requiredPID == nil,
              context.stillCurrent() else { return .refused("A complete, unprotected window observation is required.") }
        let identity = binding
        let source = manipulationWindow(context.window, app: context.target, expectedID: boundScope?.windowID)
        var image: ManipulationBoundary.Image?
        if ManipulationDispatch.imageKinds.contains(action.kind) {
            guard let (bound, generation) = visualFrame, generation == captureGeneration, bound.scope == boundScope,
                  let stream = visualStream, let appearance = gestureAppearance,
                  let preview = await appearance.reviewFrame(bound: bound, cached: stream.latest(since: bound.timestamp),
                                                             refresh: { try await stream.frame(since: $0) }),
                  stream.isCurrent(preview), context.stillCurrent() else {
                return .refused("The signed window image is unavailable.", refresh: true)
            }
            let words = await VisualWord.read(preview)
            if words.contains(where: { AXControlPolicy.humanCheck(in: $0.text) }) ||
                AXControlPolicy.humanCheck(in: words.map(\.text).joined(separator: " ")) {
                return .refused("Complete human verification yourself.")
            }
            let probe = WindowPlanProbe(preview, layoutRevision: bound.layoutRevision)
            func validScope() -> Bool {
                self.visualStream === stream && self.boundScope == bound.scope && self.captureGeneration == generation &&
                    stream.consentIsCurrent && CGPreflightScreenCaptureAccess() && stream.owns(probe)
            }
            let steering = action.kind == "visual_act" && action.args.operation == "move"
            var pairedFrame = preview
            func matchingTimestamp() -> Double? {
                if steering {
                    guard validScope(), !stream.hasPendingLocalNotice, stream.isCurrent(pairedFrame),
                          stream.matches(bound), appearance.matches(pairedFrame, revision: stream.currentLayoutRevision)
                    else { return nil }
                    return pairedFrame.timestamp
                }
                guard validScope(), stream.matches(bound), let frame = stream.latest(since: bound.timestamp),
                      appearance.matches(frame, revision: stream.currentLayoutRevision) else { return nil }
                return frame.timestamp
            }
            image = .init(binding: bound, preview: preview, current: validScope, matchingTimestamp: matchingTimestamp, refresh: {
                let cutoff = Date().timeIntervalSince1970
                guard let frame = try? await stream.frame(since: cutoff), frame.timestamp >= cutoff,
                      appearance.matches(frame, revision: stream.currentLayoutRevision) else { return false }
                if steering {
                    guard frame.seq > pairedFrame.seq, frame.timestamp > pairedFrame.timestamp,
                          frame.imageSizePx == bound.imageSizePx else { return false }
                    pairedFrame = frame
                }
                return matchingTimestamp() != nil
            }, motionStream: steering ? stream : nil)
            if action.kind == "canvas" {
                func visible(_ area: CGRect) -> Bool {
                    guard validScope(), self.observationCurrent(identity), self.generalConsent?() == true,
                          !self.hasSensitiveContent,
                          let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                              kCGNullWindowID) as? [[String: Any]] else { return false }
                    return CanvasVerification.visible(area, rows: Self.excludingStrokePanel(rows, id: self.strokePanelID?()), scope: bound.scope,
                                                      overlay: self.passiveOverlayID?())
                }
                image?.captureCanvas = { area in
                    await CanvasPixels.capture(bound.scope) {
                        context.authority.isActive && visible(area)
                    }
                }
                image?.cachedCanvas = { area, cutoff in
                    guard visible(area),
                          let latest = stream.latest(since: cutoff),
                          latest.scope == bound.scope, latest.captureGeneration == preview.captureGeneration,
                          latest.imageSizePx == preview.imageSizePx, stream.isCurrent(latest) else { return nil }
                    return await Task.detached {
                        guard let before = CanvasPixels.cached(preview), let after = CanvasPixels.cached(latest)
                        else { return nil }
                        return (before, after)
                    }.value
                }
            }
        }
        let os = ManipulationBoundary(source: source, image: image, displays: WindowDisplay.current,
            windowAt: { name, point in
                self.manipulationWindows(named: name).firstUnique { $0.hit(point) != nil }
            }, windowOn: { name, selector in
                // A scoped request can focus another window of its app. An app
                // transition uses the existing explicit app-open route first.
                self.manipulationWindows(named: name, only: context.target).firstUnique { candidate in
                    guard case .success = MultiDisplayCoordinateResolver.resolveTargetDisplay(
                        selector: selector, target: candidate.identity, displays: WindowDisplay.current(),
                        expectedTopologyRevision: WindowDisplay.topologyRevision(for: WindowDisplay.current())
                    ) else { return false }
                    return true
                }
            }, driver: LiveCGEventDriver(approachTarget: false), opener: SafeTargetOpener(), canPost: { CGPreflightPostEventAccess() })
        defer {
            if context.authority.hasUnresolvedWrite { visualFrame = nil }
        }
        return await ManipulationDispatch.run(action, boundary: os, authority: context.authority, ink: ink,
            current: {
                self.manipulationCurrent(action, authority: context.authority, identity: identity) &&
                    (context.authority.hasUnresolvedWrite ? context.sameWindow() : context.stillCurrent())
            }, approval: { title, detail, picture in
                self.manipulationApproval(action, app: context.target.localizedName ?? context.bundle, title: title,
                                          detail: detail, picture: picture, authority: context.authority, identity: identity)
            }, forceReview: repeated || action.args.review != nil ||
                self.gated(.run, .press, on: nil, roles: []).asks, speed: actionPace,
                onMotionVeto: onMotionVeto, strokePoint: strokePoint)
    }

    /// A veto while reviewing consent. This never proves target identity.
    package func motionWindowCurrent(in target: DesktopTarget, readAllowed: @MainActor () -> Bool) -> Bool {
        checkMotionWindow(target, reference: nil, capturedBounds: nil, readAllowed: readAllowed)
    }

    /// A fresh, read-only comparison in the still-bound Drive window. Never reacquire by point.
    package func compareMotion(_ reference: MotionReference, in target: DesktopTarget,
                               capturedBounds: CGRect? = nil,
                               readAllowed: @MainActor () -> Bool) -> Bool {
        checkMotionWindow(target, reference: reference, capturedBounds: capturedBounds, readAllowed: readAllowed)
    }

    private func checkMotionWindow(_ target: DesktopTarget, reference: MotionReference?, capturedBounds: CGRect?,
                                   readAllowed: @MainActor () -> Bool) -> Bool {
        let revision = binding
        guard let deadline = MotionComparison.deadline else { return false }
        let budget = AXReadBudget(deadline: deadline)
        guard let window = target.window, observedTarget == target,
              !ActionRisk.protected(target.bundle) else { return false }
        func current() -> Bool {
            budget.available && observationCurrent(revision) && authority?.isActive == true &&
                authority?.takeoverVetoed == false && authority?.stopTimingSnapshot().stopRequestedAt == nil
        }
        func authorized() -> Bool {
            current() && generalActions && readAllowed() && activeLayer == nil &&
                !hasSensitiveContent && observedTarget == target && current()
        }
        let reader = MotionAXReader(budget: budget)
        func geometry(_ element: AXUIElement, _ window: AXUIElement) -> Bool {
            guard let capturedBounds else { return true }
            func frame(_ node: AXUIElement) -> CGRect? {
                #if DEBUG
                if let syntheticWindow { return syntheticWindow.motionReader?.frame(node) }
                #endif
                return reader.frame(node)
            }
            guard authorized(), frame(window) == capturedBounds, current(),
                  let rect = frame(element), rect.size.width > 0, rect.size.height > 0,
                  capturedBounds.contains(rect) else { return false }
            return current()
        }
        guard authorized() else { return false }
        #if DEBUG
        if let syntheticWindow {
            guard let reader = syntheticWindow.motionReader else { return false }
            if let copy = syntheticWindow.motionScopeRead {
                let scope = MotionAXReader(budget: budget, configure: { _, _ in true }, copy: copy)
                let root = AXUIElementCreateApplication(target.pid)
                guard scope.element(root, kAXFocusedWindowAttribute) == window else { return false }
                _ = scope.focusedArea(root, window: window)
                guard scope.available, scope.clearAttachments(root: root, window: window),
                      authorized() else { return false }
            }
            guard let reference else { return authorized() }
            return reference.matches(window: window, limit: Self.generalScanLimit, current: current,
                                     geometry: geometry, readRole: reader.role, parent: reader.parent,
                                     children: reader.children) && authorized()
        }
        #endif
        guard let app, app.isActive, AXIsProcessTrusted() else { return false }
        let root = AXUIElementCreateApplication(target.pid)
        func sameWindow() -> Bool {
            current() && scopeMatches(root: root, window: window, motion: reader) &&
                reader.clearAttachments(root: root, window: window) && current()
        }
        guard sameWindow() else { return false }
        guard let reference else { return authorized() }
        return reference.matches(window: window, limit: Self.generalScanLimit, current: current,
                                 geometry: geometry, readRole: { node in
            var owner: pid_t = 0
            guard reader.call(node, { AXUIElementGetPid($0, &owner) }) == .success,
                  owner == target.pid else { return nil }
            return reader.safeRole(node, bundle: target.bundle)
        }, parent: { reader.element($0, kAXParentAttribute) }, children: reader.children) &&
            sameWindow() && authorized()
    }

    private func manipulationWindows(named name: String, only allowed: NSRunningApplication? = nil)
        -> [ManipulationBoundary.Window] {
        let matches = NSWorkspace.shared.runningApplications.filter { candidate in
            guard let bundle = candidate.bundleIdentifier, !candidate.isTerminated,
                  DesktopTarget(pid: candidate.processIdentifier, bundle: bundle, window: nil) != nil,
                  !ActionRisk.protected(bundle) else { return false }
            let key = name.lowercased()
            return key == bundle.lowercased() || key == candidate.localizedName?.lowercased() ||
                DesktopAppLauncher.applications[key] == bundle
        }
        guard matches.count == 1, let app = matches.first, allowed == nil || app == allowed else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(root, 0.04) == .success,
              let windows = root.read(kAXWindowsAttribute) as? [AXUIElement], windows.count <= 24 else { return [] }
        return windows.compactMap { manipulationWindow($0, app: app) }
    }

    private func manipulationWindow(_ window: AXUIElement, app: NSRunningApplication,
                                    expectedID: UInt32? = nil) -> ManipulationBoundary.Window? {
        guard let bundle = app.bundleIdentifier, AXIsProcessTrusted(), !ActionRisk.protected(bundle),
              AXUIElementSetMessagingTimeout(window, 0.04) == .success,
              window.string(kAXRoleAttribute) == kAXWindowRole, !isTransient(window),
              window.bool("AXFullScreen") != true,
              let bounds = AXTreeCrawler.frameAttribute(window),
              case .resolved(let display, _) = WindowDisplay.resolveDisplay(containing: bounds, in: WindowDisplay.current()),
              display.bounds.contains(bounds),
              let scope = VerifiedTarget.resolve(.init(pid: app.processIdentifier, bundle: bundle,
                  windowID: expectedID ?? 0, bounds: bounds, display: nil)) else { return nil }
        let root = AXUIElementCreateApplication(scope.pid)
        AXUIElementSetMessagingTimeout(root, 0.04)
        let doc = window.documentReference, title = window.string(kAXTitleAttribute)
        let browser = ActionRisk.isBrowser(bundle)
        func browserPage() -> BrowserPage.Frame<AXUIElement>? {
            let deadline = ContinuousClock.now + .milliseconds(150)
            guard let area = BrowserPage.resolve(window: window, withinBudget: { .now < deadline },
                role: { $0.string(kAXRoleAttribute) }, hidden: { $0.bool("AXHidden") == true }, children: children)
            else { return nil }
            let url = (area.read(kAXURLAttribute) as? URL)?.absoluteString ?? area.string(kAXURLAttribute)
            return url.isEmpty ? nil : .init(area: area, url: url)
        }
        let page = browser ? browserPage() : nil
        guard !browser || page != nil else { return nil }
        let pid = scope.pid
        let identity = InputTargetIdentity(bundleID: bundle, pid: pid, windowID: scope.windowID,
            windowBounds: bounds, documentPath: doc.isEmpty ? nil : doc, displayID: display.id,
            captureGeneration: captureGeneration)

        func current() -> Bool {
            guard !app.isTerminated, AXIsProcessTrusted(), window.string(kAXTitleAttribute) == title,
                  window.documentReference == doc, AXTreeCrawler.frameAttribute(window) == bounds,
                  !browser || browserPage() == page,
                  window.bool("AXFullScreen") != true,
                  (root.read(kAXWindowsAttribute) as? [AXUIElement])?.contains(window) == true,
                  VerifiedTarget.resolve(scope) == scope else { return false }
            let transient = transientLayer(root: root, window: window)
            return transient.0 == nil && transient.1 == .complete &&
                root.element(kAXFocusedUIElementAttribute)?.sensitivity(in: bundle) != .blocking
        }

        func scan() -> AXTraversal<AXUIElement>? {
            let budget = AXReadBudget(deadline: .now + .milliseconds(700))
            let traversal = AXTraversal.scan([window], limit: Self.generalScanLimit,
                withinBudget: { budget.available }, children: children)
            guard traversal.status == .complete, budget.available else { return nil }
            for node in traversal.nodes {
                guard budget.available, node.sensitivity(in: bundle) != .blocking,
                      !AXControlPolicy.humanCheck(in: node.rawLabel) else { return nil }
            }
            return budget.available ? traversal : nil
        }

        guard current(), scan() != nil else { return nil }
        return .init(identity: identity, title: title, current: current, hit: { point in
            guard display.containsPointSafely(point), bounds.contains(point),
                  let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]],
                  GesturePreview.unobscured(at: point, rows: Self.excludingStrokePanel(rows, id: self.strokePanelID?()),
                                           scope: scope, passiveOverlayID: self.passiveOverlayID?())
            else { return nil }
            var result: AXUIElement?
            var owner: pid_t = 0
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                                    &result) == .success, let hit = result,
                  AXUIElementGetPid(hit, &owner) == .success, owner == pid,
                  let chain = self.path(hit, through: window),
                  chain.allSatisfy({ node in
                      !node.sensitive && node.bool("AXHidden") != true &&
                          !AXControlPolicy.humanCheck(in: node.rawLabel) &&
                          !self.isTransient(node)
                  }) else { return nil }
            let canvas = chain.first { node in
                let role = node.string(kAXRoleAttribute)
                return ["AXCanvas", "AXDrawingArea"].contains(role) ||
                    (["AXGroup", "AXLayoutArea", "AXScrollArea", "AXImage", "AXUnknown"].contains(role) &&
                     ActionRisk.words(node.rawLabel).contains("canvas"))
            }
            let control = chain.dropLast().contains { node in
                node != canvas && !node.rawLabel.isEmpty &&
                    (node.supports(kAXPressAction) || node.editable ||
                     ["AXLink", "AXSlider", "AXScrollBar", "AXMenuItem", "AXButton", "AXCheckBox", "AXRadioButton",
                      "AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton", "AXTab"].contains(node.string(kAXRoleAttribute)))
            }
            let motionIdentity = AXTreeCrawler.frameAttribute(hit).map {
                ManipulationBoundary.MotionIdentity(element: AnyHashable(hit), role: hit.string(kAXRoleAttribute),
                                                    frame: $0, parents: chain.dropFirst().map(AnyHashable.init))
            }
            // Generic AX supplies bounds and scroll, but cannot attest to a pen or
            // document transform. Never infer either from control titles.
            return .init(canvasID: canvas.map { AnyHashable($0) },
                         motionIdentity: motionIdentity, namedControl: control,
                         canvas: canvas.flatMap(AXTreeCrawler.frameAttribute), scroll: {
                var scroll: [Double] = []
                for node in chain where node.string(kAXRoleAttribute) == "AXScrollArea" {
                    for key in ["AXHorizontalScrollBar", "AXVerticalScrollBar"] {
                        if let bar = node.element(key) {
                            guard let value = bar.read(kAXValueAttribute) as? NSNumber else { return nil }
                            scroll.append(value.doubleValue)
                        }
                    }
                }
                return scroll
            })
        }, containsLabel: { expected in
            guard current(), let traversal = scan() else { return nil }
            let matches = traversal.nodes.filter {
                $0 != window && $0.bool("AXHidden") != true && $0.rawLabel == expected &&
                    AXTreeCrawler.frameAttribute($0).map { bounds.intersects($0) } == true
            }
            return matches.count > 1 ? nil : matches.count == 1
        }, focus: {
            guard app.isActive, current(), !self.applyPinnedStale(), let authority = self.authority,
                  AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else { return false }
            for _ in 0..<8 {
                guard !Task.isCancelled, authority.isActive, current() else { return false }
                if let target = DesktopTarget(pid: pid, bundle: bundle, window: window),
                   DesktopTarget.foreground() == target {
                    self.manipulationDestination = target
                    return true
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }, motionScan: {
            guard app.isActive, scan() != nil, current(),
                  let target = DesktopTarget(pid: pid, bundle: bundle, window: window) else { return false }
            return DesktopTarget.foreground() == target
        })
    }

    /// True only while this is the very control the planner saw.
    private func unchanged(_ control: AXUIElement, _ snapshot: AXElementSnapshot, label: String,
                           chain: [AXUIElement], identity: UUID, in context: GeneralContext) -> Bool {
        guard context.sameFocus(), observationCurrent(identity), control.sensitivity(in: context.bundle) != .blocking,
              path(control, through: activeLayer ?? context.window) == chain,
              !generalActions || fullNames[snapshot.ref] == label,
              control.string(kAXRoleAttribute) == snapshot.role, control.rawLabel == label,
              control.bool(kAXEnabledAttribute) != false,
              let frame = AXTreeCrawler.frameAttribute(control) else { return false }
        return snapshot.frame == [frame.minX, frame.minY, frame.width, frame.height]
    }

    private func legacyPressAllowed(_ action: DesktopAction, control: AXUIElement, snapshot: AXElementSnapshot) -> Bool {
        let elements = Array(snapshots.values)
        if AXPresentationPolicy.acceptsPress(action, snapshot: snapshot, elements: elements) { return true }
        if case .section(let section, let before) = presentationStates[snapshot.ref],
           case .section(let now, let current) = AXPresentationControls.state(control, role: snapshot.role),
           section == now {
            return section.target(for: action, snapshot: snapshot, elements: elements,
                                  observed: before, current: current) != nil
        }
        guard let observed = states[snapshot.ref], let current = control.binaryState else { return false }
        return AXControlPolicy.expectedState(for: action, snapshot: snapshot, elements: elements,
                                             observed: observed, current: current) != nil
    }

    static func pressTargetMatches<Element: Equatable>(_ seen: RiskControl, chain: [Element],
                                                       readPath: () -> [Element]?, facts: ([Element]) -> RiskControl) -> Bool {
        guard ActionRisk.needsReturnBinding(seen.bundle) else { return true }
        // Grounding may have blocked while the same control moved to another form.
        guard let current = readPath(), current == chain else { return false }
        // Reading the form and page can also outlast the current ancestry.
        return facts(current) == seen && readPath() == current
    }

    private func pressGeneral(_ action: DesktopAction, control: AXUIElement, snapshot: AXElementSnapshot, askAboutTwin: Bool,
                              in context: GeneralContext) async -> DesktopResult {
        guard action.args.x == nil, action.args.y == nil, action.args.button ?? "left" == "left",
              action.args.count ?? 1 == 1, let chain = ancestry[snapshot.ref] else {
            return .refused("Only a single ordinary press is supported", refresh: true)
        }
        let window = context.window, identity = binding, label = control.rawLabel
        let field = control.editable
        guard field ? control.accepts(kAXFocusedAttribute) : control.supports(kAXPressAction) else {
            return .refused("This control cannot be pressed. Choose another control.", refresh: true)
        }
        let twin = snapshot.sameLabel
        let prompt = PressContext(index: action.args.repeat_index?.number, total: action.args.repeat_total?.number,
                                  repeated: context.repeated || action.args.review != nil || askAboutTwin,
                                  row: twin, frame: AXTreeCrawler.frameAttribute(control), hasFields: action.args.hasRepeat)
        guard !(prompt.needsReview || action.args.hasRepeat) || prompt.mark != nil else {
            return .refused("Pip couldn’t outline the button. Nothing was pressed.")
        }
        func facts(_ path: [AXUIElement]) -> RiskControl {
            RiskControl(control, chain: path, window: window, bundle: context.bundle)
        }
        let seen = facts(chain)
        func saveFacts() -> QuietSave.Facts? {
            guard generalActions, context.bundle == "com.apple.TextEdit", seen.surface == .dialog,
                  seen.role == "AXButton", label == "Save", let sheet = activeLayer,
                  let made = madeDocument, made.pid == context.target.processIdentifier, made.window == window else {
                return nil
            }
            var docRef: CFTypeRef?
            let docStatus = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &docRef)
            let neverSaved = NewDocumentPolicy.unsaved(result: docStatus, path: docRef as? String)
            let hasReplace = handles.values.contains {
                $0.string(kAXRoleAttribute) == kAXButtonRole &&
                    ActionRisk.normalized($0.rawLabel) == "replace"
            }
            let nameField = handles.values.first {
                $0.string(kAXRoleAttribute) == kAXTextFieldRole &&
                    ["save as", "save as:", "name", "name:"].contains(ActionRisk.normalized($0.rawLabel))
            }
            let sheetDoc = sheet.string(kAXDocumentAttribute)
            let folderURL: URL? = sheetDoc.isEmpty ? nil : (sheetDoc.hasPrefix("/") ? URL(fileURLWithPath: sheetDoc) : URL(string: sheetDoc))
            return QuietSave.Facts(
                bundle: context.bundle,
                appleSigned: isAppleSigned(context.target, bundle: context.bundle),
                madeByTask: true, documentWasNeverSaved: neverSaved,
                isNativeSavePanel: ["AXSheet", "AXDialog"].contains(sheet.string(kAXRoleAttribute)),
                hasReplaceAlert: hasReplace, buttonLabel: label,
                folder: folderURL, fileName: nameField?.editorText, panelExtension: nil
            )
        }
        func risk() -> ActionRisk {
            let decision = gated(GeneralAction.recheck(seen, facts(chain)) { item in
                if let sf = saveFacts(), QuietSave.risk(sf) == .run { return .run }
                return generalActions
                    ? QuietMenu.buttonRisk(item, among: twin, appleSigned: isAppleSigned(context.target, bundle: context.bundle),
                                           windowClear: windowIsClear(window), windowTitle: window.string(kAXTitleAttribute))
                    : .press(item, among: twin)
            }, .press, on: seen, chain: chain)
            if askAboutTwin { return decision.raised(to: .ask("You declined another control with this name.")) }
            return prompt.needsReview ? decision.raised(to: .ask("Check the highlighted control before pressing.")) : decision
        }
        guard sameLabelUnchanged(snapshot.ref, bundle: context.bundle, window: window) else {
            return .refused("The controls with this name changed. Nothing was sent.", refresh: true)
        }
        var sameTwins = true
        let role = snapshot.role
        let tab = tabSelection(control, role: role)
        let binary = tab == nil && [kAXCheckBoxRole, kAXRadioButtonRole].contains(role) ? control.binaryState : nil
        func expanded() -> Bool? { control.bool(kAXExpandedAttribute) ?? control.binaryState.map { $0 == 1 } }
        let open = role == kAXDisclosureTriangleRole ? expanded() : nil
        guard tab != true, !(role == kAXRadioButtonRole && binary == 1) else {
            return .refused("This is already selected.", refresh: true)
        }
        let inverse = [kAXButtonRole, kAXMenuButtonRole].contains(role) ? AXPresentationPolicy.inverseTitle(label) : nil
        let previousFocus = context.root.element(kAXFocusedUIElementAttribute)
        let targetURL = role == "AXLink" ? seen.url : nil
        let initialURL = role == "AXLink" ? seen.page : nil
        let createsEditor = (context.bundle == "com.apple.Notes" && label == "New Note") ||
            (context.bundle == "com.apple.reminders" && label == "New Reminder")
        let opensNoteRow = context.bundle == "com.apple.Notes" && role == kAXCellRole && !label.isEmpty
        var before: AXChangeProbe?
        func proof() -> String? {
            if let targetURL, let area = Self.webArea(in: context.window),
               let currentURL = (area.read(kAXURLAttribute) as? URL)?.absoluteString,
               GeneralAction.verifiedLinkNavigation(initialURL: initialURL, targetURL: targetURL, currentURL: currentURL) {
                return "AX page URL matched"
            }
            if createsEditor, let next = context.root.element(kAXFocusedUIElementAttribute),
               context.owns(next), next != previousFocus, next.editable, next.editorText?.isEmpty == true {
                return "AX new item editor focused"
            }
            if opensNoteRow, let next = context.root.element(kAXFocusedUIElementAttribute),
               context.owns(next), next.string(kAXRoleAttribute) == kAXTextAreaRole,
               let firstLine = next.editorText?.split(separator: "\n", omittingEmptySubsequences: false).first,
               String(firstLine) == label {
                return "AX selection opened matching note"
            }
            guard context.owns(control), control.string(kAXRoleAttribute) == role else { return nil }
            if let inverse { return control.rawLabel == inverse ? "AX button title changed to its inverse" : nil }
            guard control.rawLabel == label else { return nil }
            if field {
                return context.root.element(kAXFocusedUIElementAttribute) == control ? "AX focus matched" : nil
            }
            if tab != nil { return tabSelection(control, role: role) == true ? "AX tab selected" : nil }
            if let binary {
                let expected = role == kAXRadioButtonRole ? 1 : 1 - binary
                return control.binaryState == expected ? "AX control changed from \(binary) to \(expected)" : nil
            }
            if let open {
                return expanded() == !open ? (open ? "AX section collapsed" : "AX section expanded") : nil
            }
            return nil
        }
        let rawMark = prompt.mark ?? AXTreeCrawler.frameAttribute(control)
        let visibleMark = rawMark.flatMap { !context.behind || isVisible(frame: $0, pid: context.target.processIdentifier) ? $0 : nil }
        let stepRisk = risk()
        let listCovered = consumeListGrant(action: action, target: context.target, bundle: context.bundle,
                                           window: window, control: control, currentText: nil, risk: stepRisk)
        let result = await GeneralAction.perform(action, authority: context.authority,
            risk: listCovered ? .run : stepRisk, repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: confirmation(action, title: (twin?.acrossFrames == true ? "Which one? Press the highlighted " : "Press ") +
                                  ActionConfirmation.quoted(label, limit: .max) + "?",
                                  detail: windowDetail(window), place: twin?.place,
                                  mark: visibleMark, controlName: label, link: seen, in: context),
            identity: approvalIdentity(snapshot.ref, name: label, in: context),
            current: { sameTwins && context.owns(control) && unchanged(control, snapshot, label: label, chain: chain, identity: identity, in: context) },
            recheck: {
                let fresh = risk()
                return listCovered && fresh == stepRisk ? .run : fresh
            }, prepare: {
                before = AXChangeProbe(root: context.root, target: control)
                // After any approval and right before the last check and the press.
                sameTwins = sameLabelUnchanged(snapshot.ref, bundle: context.bundle, window: window)
            },
            ready: context.stillCurrent, requireVerification: !generalActions || executingSpoken != nil,
            grounded: context.grounded,
            precommit: {
                guard self.spokenTargetsCurrent() else { return .refused("Point again. The control changed.") }
                return self.coverHold(control, role: role, observed: snapshot.frame, kind: action.kind,
                               mode: context.mode, window: window)
            },
            finalTargetMatches: {
                Self.pressTargetMatches(seen, chain: chain, readPath: {
                    self.path(control, through: self.activeLayer ?? window)
                }, facts: facts)
            },
            write: {
                guard field else { return control.pressOnce() }
                return AXUIElementSetAttributeValue(control, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                    ? .delivered : .unknown
            }, effect: {
                if let proof = proof() { return .verified(proof) }
                return before.map { AXChangeProbe(root: context.root, target: control).differs(from: $0) } == true
                    ? .changed : .none
            }, evidence: "Pressed the control once.")
        if listCovered {
            approvedActionID = action.id
            settleListGrant(result)
        }
        return result
    }

    private func textEditStamp(_ action: DesktopAction, in context: GeneralContext,
                               field: AXUIElement, text: String) -> String? {
        guard context.bundle == "com.apple.TextEdit", context.mode == .drive, !context.behind,
              !ownerToken.isEmpty, let permit = action.permit, let scope = boundScope,
              scope.pid == context.target.processIdentifier, scope.bundle == context.bundle,
              AXTreeCrawler.frameAttribute(context.window) == scope.bounds,
              let windowID = TextEditSaveProof.resolvedWindow(scope: scope, permit: permit.windowID,
                                                               resolve: VerifiedTarget.resolve),
              field.string(kAXRoleAttribute) == kAXTextAreaRole, context.owns(field),
              context.root.element(kAXFocusedUIElementAttribute) == field,
              context.sameWindow() else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(context.window, kAXDocumentAttribute as CFString, &value)
        if NewDocumentPolicy.unsaved(result: status, path: value as? String) {
            if untitledEdit?.window != context.window || untitledEdit?.field != field {
                guard action.kind == "type" || action.kind == "ax_set" else { return nil }
                untitledEdit = (context.window, field, UUID())
            }
            guard let edit = untitledEdit else { return nil }
            return TextEditSaveProof.untitled(owner: ownerToken, window: windowID, identity: edit.id, text: text)
        }
        guard status == .success else { return nil }
        untitledEdit = nil
        let reference = (value as? URL)?.absoluteString ?? (value as? String) ?? ""
        return TextEditSaveProof.stamp(owner: ownerToken, window: windowID, document: reference, text: text)
    }

    private func everydayAccessibility(_ context: GeneralContext) -> EverydayAccessibility {
        let root = context.root, window = context.window, target = context.target
        return EverydayAccessibility(root: root, window: window, scanWindow: { [self] window in
            let budget = AXReadBudget(deadline: .now + .milliseconds(350))
            let scan = AXTraversal.scan([window], limit: Self.generalScanLimit,
                withinBudget: { budget.available }, children: children)
            return scan.status == .complete ? scan.nodes : nil
        }, name: { [self] row in
            AXScreenReading.name(of: row, focused: focused, reader: reader(.window()))
        }, nativeInWindow: { [self] node, owner in
            var pid: pid_t = 0
            guard AXUIElementGetPid(node, &pid) == .success, pid == target.processIdentifier,
                  node.element(kAXWindowAttribute) == owner, let chain = path(node, through: owner) else { return false }
            return ReadContentGate.Place(roles: chain.map { $0.string(kAXRoleAttribute) }) == .native
        })
    }

    private func textGeneral(_ action: DesktopAction, field: AXUIElement, lease: EditLease?, line: String? = nil,
                             in context: GeneralContext) async -> DesktopResult {
        let window = context.window, identity = binding, inserting = line != nil || action.kind == "type"
        guard let ref = handles.first(where: { $0.value == field })?.key, let snapshot = snapshots[ref],
              let chain = ancestry[ref], !inserting || isObservedEditor(field),
              field.element(kAXWindowAttribute) == window,
              let text = paragraphWrite?.source.text ?? line ?? (inserting ? action.args.text : action.args.value),
              let prior = field.editorText else {
            return .refused("A readable, ordinary text field is required", refresh: true)
        }
        if webFrames.contains(field), let refusal = coverHold(field, role: snapshot.role, observed: snapshot.frame,
            kind: action.kind, mode: context.mode, window: window) { return refusal }
        let paragraph = paragraphWrite
        if paragraph == nil, text.range(of: #"^canopy-selection-[a-z]{24}$"#, options: .regularExpression) != nil {
            return .refused("This selection expired.")
        }
        if let paragraph {
            guard generalActions, context.mode == .drive, context.bundle == "com.apple.TextEdit",
                  action.kind == "type", action.args.text == paragraph.reference, line == nil, lease == nil,
                  paragraph.matches(field: field, destination: editDestination, prior: prior) else {
                return .refused("Use a caret in a document that does not already contain the paragraph.")
            }
        }
        let selection = field.selectedRange
        let attribute: String, expected: String
        if inserting {
            guard let selection, let result = Self.inserting(text, into: prior, selection: selection) else {
                return .refused("The insertion point is not readable. Press the field first.", refresh: true)
            }
            if !generalActions || lease != nil {
                guard let insertion = field.insertionAttribute(bundle: context.bundle, text: prior, selection: selection,
                    allowBlankValue: lease?.identity.writeAttribute == kAXValueAttribute || action.args.expect == "new_document")
                else { return .refused("This editor does not support the requested insertion.") }
                attribute = insertion
            } else if field.accepts(kAXSelectedTextAttribute) {
                attribute = kAXSelectedTextAttribute
            } else if AXEditorEvidence.isEmptyInsertion(selection: selection, text: prior), field.accepts(kAXValueAttribute) {
                attribute = kAXValueAttribute // Only an empty field can be set without losing text.
            } else { return .refused("This field does not accept inserted text", refresh: true) }
            expected = result
        } else {
            guard field.accepts(kAXValueAttribute) else { return .refused("This field is not writable", refresh: true) }
            attribute = kAXValueAttribute
            expected = text
        }
        if paragraph != nil, !ParagraphTransfer.once(text, in: expected) {
            return .refused("This could duplicate the paragraph.")
        }
        guard !prior.utf8.elementsEqual(expected.utf8) else {
            return .refused("The field already has this text.", refresh: true)
        }
        let replaces = inserting ? (selection?.length ?? 0) > 0 : !prior.isEmpty
        let before = replaces ? (inserting ? selection.map { (prior as NSString).substring(with: $0) } : prior) : nil
        if let before, generalActions, !WindowCaptureScope.allowsText(before, words: false) {
            return .refused("Pip can’t review private text.")
        }
        guard let destination = editDestination, let title = destination.name else {
            return .refused("Pip couldn’t identify the document. Nothing was typed.")
        }
        // Only a marked native Notes heading gets this additional veto.
        // Never turn a heading match into approval or a different write path.
        var heading: NotesHeadingEdit<AXUIElement>?
        if context.mode == .drive, !context.behind, action.kind == "type", line == nil, let selection,
           NotesHeadingEdit<AXUIElement>.applies(bundle: context.bundle, role: snapshot.role, selection: selection,
               formatMenu: { everydayAccessibility(context).formatMenu() },
               menuItem: { AXPresentationControls.child($0, role: kAXMenuItemRole, title: $1) },
               mark: { $0.string(kAXMenuItemMarkCharAttribute) }) {
            let adapter = everydayAccessibility(context)
            guard !context.repeated, readsText, !hasSensitiveContent, context.target.isActive,
                  isAppleSigned(context.target, bundle: context.bundle),
                  let gate = readGate, gate.isConnected(to: self) else {
                return .refused("Check the Notes heading before replacing it.")
            }
            let task = gate.task
            func observe(_ beforeWrite: Bool) -> NotesHeadingEdit<AXUIElement>.Observation? {
                func authorized() -> Bool {
                    readsText && !hasSensitiveContent && gate.task == task && gate.isConnected(to: self) &&
                        generalConsent?() == true && context.target.isActive && observationCurrent(identity)
                }
                guard authorized(), context.owns(field), context.grounded(),
                      let observation = adapter.headingObservation(field: field, beforeWrite: beforeWrite),
                      authorized() else { return nil }
                return observation
            }
            guard let original = observe(true),
                  let edit = NotesHeadingEdit(original: original, prior: prior, selection: selection,
                                              replacement: text, observe: observe) else {
                return .refused("Select one complete heading in an unlocked, unshared note.")
            }
            heading = edit
        }
        let label = field.rawLabel
        guard let revision = context.authority.activeRevision else { return .refused("Stopped") }
        let createdBlank = createdDocument?.window == window && createdDocument?.field == field
        func facts() -> RiskControl { RiskControl(field, chain: chain, window: window, bundle: context.bundle) }
        let seen = facts()
        // Never sample the destination for a reusable approval after AX readback.
        let entry = editEntry(bundle: context.bundle, window: window, field: field, facts: seen)
        let approvedDest = approvedEdits.revision == revision && approvedEdits.keys.contains(entry)
        let replacedCount = before?.count ?? 0
        func risk() -> ActionRisk {
            let decision = GeneralAction.recheck(seen, facts()) {
                generalActions ? GeneralAction.reviewedText(text, into: $0, replaces: replaces,
                                                            approvedDestination: approvedDest,
                                                            createdBlankDocument: createdBlank,
                                                            quiet: quietEdit(field, text: text, target: context.target,
                                                                             bundle: context.bundle, window: window,
                                                                             replacedCharacters: replacedCount))
                    : .text(text, into: $0, replaces: replaces)
            }
            // A lease is the user's own answer to these exact words in this exact field.
            return lease == nil ? gated(decision, .type, on: seen, chain: chain) : decision
        }
        func ready() -> Bool {
            if generalActions && line == nil && (createdDocument != nil || action.args.expect == "new_document") {
                guard action.args.expect == "new_document", createdDocument?.window == window,
                      createdDocument?.field == field,
                      NewDocumentAction.blankDocument(window, field: field, root: context.root,
                                                      pid: context.target.processIdentifier) else { return false }
            }
            if let lease {
                let baseline = AXEditorIdentity(pid: context.target.processIdentifier, scope: scopeID,
                    window: window, field: field, focus: focused, selection: selection, text: prior,
                    writeAttribute: attribute)
                guard baseline == lease.identity,
                      lease.permits(action, mode: context.mode, bundle: context.bundle,
                                    current: editorIdentity(lease.review)) else { return false }
            }
            return field.editable && field.accepts(attribute) &&
                (!inserting || context.root.element(kAXFocusedUIElementAttribute) == field) &&
                field.selectedRange == selection && field.editorText?.utf8.elementsEqual(prior.utf8) == true &&
                (lease.map { .now < $0.expires } ?? true)
        }
        let boundSelection = currentSelection(in: window)
        func selectionMatches() -> Bool {
            boundSelection.complete && boundSelection.matches(currentSelection(in: window))
        }
        // A lease is the user's own answer to these exact words, so it needs no second question.
        func reviewed() -> ActionRisk {
            let decision = lease == nil ? boundSelection.review(risk()) : risk()
            return paragraph == nil ? decision : decision.raised(to: .ask("Review the selected paragraph."))
        }
        let stepRisk = reviewed()
        let listCovered = heading == nil && paragraph == nil && !context.repeated && lease == nil &&
            consumeListGrant(action: action, target: context.target, bundle: context.bundle,
                             window: window, control: field, currentText: prior, risk: stepRisk)
        var didAsk = false
        let baseConfirm = confirmation(action, title: (replaces ? "Replace text in " : "Type in ") +
                                       ActionConfirmation.quoted(label, limit: .max) + "?",
                                       detail: ActionConfirmation.detail(window: title), place: boundSelection.summary,
                                       text: text, controlName: paragraph.map {
                                           $0.source.reorder == nil ? "From " + $0.source.name :
                                               "Swap selected paragraphs in " + $0.source.name + ". Formatting may change."
                                       } ?? label, before: before, in: context)
        let confirm: ((String) async -> Bool)? = baseConfirm.map { ask in { reason in
            didAsk = true
            return await ask(reason)
        } }
        let editStamp = line == nil && paragraph == nil
            ? textEditStamp(action, in: context, field: field, text: expected) : nil
        var result = await GeneralAction.perform(action, authority: context.authority,
            risk: listCovered ? .run : stepRisk, repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: confirm, identity: approvalIdentity(ref, name: label, in: context),
            selectionMatches: selectionMatches, selectionReady: context.selectionReady,
            current: {
                // Contents and selection are compared last: they are what the edit was planned against.
                (paragraph?.matches(field: field, destination: editDestination, prior: prior) ?? true) &&
                editDestination == destination &&
                unchanged(field, snapshot, label: label, chain: chain, identity: identity, in: context) &&
                    field.accepts(attribute) && field.selectedRange == selection &&
                    field.editorText?.utf8.elementsEqual(prior.utf8) == true && editDestination == destination
            }, recheck: {
                let fresh = reviewed()
                return listCovered && fresh == stepRisk ? .run : fresh
            }, ready: ready, requireVerification: true,
            requestDeadline: context.mode == .background && context.bundle == "com.apple.TextEdit" ? lease?.expires : nil,
            grounded: { context.owns(field) && context.grounded() },
            precommit: {
                self.coverHold(field, role: snapshot.role, observed: snapshot.frame, kind: action.kind,
                               mode: context.mode, window: window) ?? heading?.precommit(text)
            },
            write: {
                guard paragraph?.begin() != false,
                      AXUIElementSetAttributeValue(field, attribute as CFString, text as CFString) == .success
                else { return .unknown }
                if line == nil, paragraph == nil {
                    recordInterruptible(action, field: field, ref: ref, expected: expected, revision: revision, in: context)
                }
                return .delivered
            }, effect: {
                if let heading { return heading.effect() }
                if paragraph != nil {
                    return ParagraphWrite.readback(editor: field, focused: context.root.element(kAXFocusedUIElementAttribute),
                                                   expected: expected, text: field.editorText)
                }
                guard let now = field.editorText else { return .none }
                if now.utf8.elementsEqual(expected.utf8) {
                    return .verified(inserting ? "AX selection replacement matched" : "AX field value matched")
                }
                return now.utf8.elementsEqual(prior.utf8) ? .none : .changed
            }, evidence: "Typed in the field once.")
        if let paragraph {
            result = paragraph.reconcile(result, expected: expected, observe: ParagraphDocuments.observe) {
                context.grounded() && context.root.element(kAXFocusedUIElementAttribute) == field &&
                    !field.protectedParagraphField && field.editorText?.utf8.elementsEqual(expected.utf8) == true
            }
        }
        if result.verified, let editStamp,
           textEditStamp(action, in: context, field: field, text: expected) == editStamp {
            result.editStamp = editStamp
            if inserting, selection == NSRange(location: prior.utf16.count, length: 0) {
                result.appendedTo = textEditStamp(action, in: context, field: field, text: prior)
            }
        }
        if listCovered {
            approvedActionID = action.id
            settleListGrant(result)
        }
        if result.verified, replaces, context.bundle == "com.apple.TextEdit" {
            textEditRestore.record(documentName: title, oldText: prior, writtenText: expected,
                                   read: { field.editorText },
                                   write: { AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, $0 as CFString) == .success })
        }
        if result.ok, result.verified, didAsk {
            recordApprovedEdit(entry, revision: revision, web: seen.web)
        }
        return result
    }

    /// Read again before every input. A document can be saved or shared at any time.
    private func quietEdit(_ field: AXUIElement, text: String, target: NSRunningApplication, bundle: String, window: AXUIElement,
                           replacedCharacters: Int = 0) -> QuietEdit {
        var facts = QuietEdit()
        guard ["com.apple.TextEdit", "com.apple.finder", "com.apple.mail"].contains(bundle) else { return facts }
        facts.appleSigned = isAppleSigned(target, bundle: bundle)
        facts.windowClear = windowIsClear(window)
        facts.replacedCharacters = replacedCharacters
        if bundle == "com.apple.finder" {
            if let made = madeFolder, made.pid == target.processIdentifier, made.window == window, made.field == field,
               field.editorText == made.folder.name, folder(shownIn: window) == made.folder.parent,
               made.folder.canBeNamed(text) { facts.place = .newFolderName }
            return facts
        }
        if bundle == "com.apple.mail" {
            if let draft = madeMailDraft, draft.pid == target.processIdentifier, draft.window == window {
                facts.place = .newMailDraft(mailRecipients(in: window))
            }
            return facts
        }
        var document: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &document)
        if NewDocumentPolicy.unsaved(result: status, path: document as? String) {
            if let made = madeDocument, made.pid == target.processIdentifier,
               made.window == window, made.field == field {
                facts.place = .madeByTask
                facts.isPlainText = isPlainTextEditWindow(window)
            }
        }
        // An existing file stays unknown, so typing in it asks. TextEdit saves
        // as it goes, and quiet edits of existing files are not approved.
        return facts
    }

    /// Rich TextEdit windows expose a formatting ruler or font/style popups.
    private func isPlainTextEditWindow(_ window: AXUIElement) -> Bool {
        let richLabels: Set<String> = ["font", "font family", "font size", "styles", "spacing", "lists", "alignment"]
        return !handles.values.contains { el in
            guard el.element(kAXWindowAttribute) == window else { return false }
            let role = el.string(kAXRoleAttribute)
            if role == "AXRuler" { return true }
            return role == kAXPopUpButtonRole && richLabels.contains(ActionRisk.normalized(el.rawLabel))
        }
    }

    /// Return in a document that may be typed in is one more line of text. Adding
    /// it as text can be read back exactly, and no key reaches another control.
    private func returnIsText(_ action: DesktopAction, target: NSRunningApplication, bundle: String, window: AXUIElement) -> Bool {
        guard generalActions, action.args.review == nil, action.element == nil, let raw = action.args.keys,
              ActionRisk.canonicalKeys(raw) == "return", let field = focused, isObservedEditor(field),
              let range = field.selectedRange, range.length == 0, let chain = path(field, through: window) else { return false }
        return quietEdit(field, text: "\n", target: target, bundle: bundle, window: window)
            .allows("\n", into: RiskControl(field, chain: chain, window: window, bundle: bundle), replaces: false)
    }

    private func windowIsClear(_ window: AXUIElement) -> Bool {
        activeLayer == nil && scanStatus == .complete && layerStatus == .complete && !hasSecureControl
            && window.string(kAXSubroleAttribute) == kAXStandardWindowSubrole && window.bool(kAXModalAttribute) == false
    }

    private func folder(shownIn window: AXUIElement) -> URL? {
        let reference = window.string(kAXDocumentAttribute)
        guard !reference.isEmpty,
              let url = reference.hasPrefix("/") ? URL(fileURLWithPath: reference) : URL(string: reference),
              url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else { return nil }
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        return PrivatePlace.isPrivate(PrivatePlace.facts(folder)) ? folder : nil
    }

    private func recordNewFolder(in parent: URL, since start: Date, known: [AXUIElement], context: GeneralContext) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while context.authority.isActive, !Task.isCancelled, .now < deadline {
            if let field = context.root.element(kAXFocusedUIElementAttribute), !known.contains(field), field.editable,
               field.string(kAXRoleAttribute) == kAXTextFieldRole, field.element(kAXWindowAttribute) == context.window,
               let name = field.editorText, folder(shownIn: context.window) == parent,
               let made = MadeFolder(parent: parent, name: name, since: start) {
                madeFolder = (context.target.processIdentifier, context.window, field, made)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func returnNamesFolder(in context: GeneralContext) -> Bool {
        guard let made = madeFolder, made.pid == context.target.processIdentifier, made.window == context.window,
              made.field == focused, windowIsClear(context.window), folder(shownIn: context.window) == made.folder.parent,
              isAppleSigned(context.target, bundle: "com.apple.finder") else { return false }
        return made.folder.canCommit(made.field.editorText)
    }

    private func trackWindow(_ opening: GeneralAction.WindowOpening<AXUIElement>, result: DesktopResult,
                             context: GeneralContext) async {
        guard generalActions, result.dispatchCertainty == .dispatched, let before = opening.before else { return }
        switch opening.command {
        case .textEdit: await recordNewTextEditDocument(before: before, context: context)
        case .mail: await recordNewMailDraft(before: before, context: context)
        case .finder, nil: break
        }
    }

    private func recordNewTextEditDocument(before: [AXUIElement], context: GeneralContext) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while context.authority.isActive, !Task.isCancelled, .now < deadline {
            if let now = context.root.read(kAXWindowsAttribute) as? [AXUIElement] {
                let added = now.filter { !before.contains($0) }
                if added.count == 1, let win = added.first,
                   let field = context.root.element(kAXFocusedUIElementAttribute),
                   NewDocumentAction.blankDocument(win, field: field, root: context.root,
                                                   pid: context.target.processIdentifier) {
                    madeDocument = (context.target.processIdentifier, win, field)
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func mailRecipients(in window: AXUIElement) -> QuietMail.Recipients {
        var found = QuietMail.Recipients()
        for element in handles.values where element.element(kAXWindowAttribute) == window && !element.sensitive {
            let role = element.string(kAXRoleAttribute)
            guard [kAXTextFieldRole, kAXComboBoxRole].contains(role) else { continue }
            let key = ActionRisk.normalized(element.rawLabel)
            if key == "to" || key == "to:" { found.to = element.editorText }
            else if key == "cc" || key == "cc:" { found.cc = element.editorText }
            else if key == "bcc" || key == "bcc:" { found.bcc = element.editorText }
        }
        return found
    }

    private func isMadeMailDraft(target: NSRunningApplication, window: AXUIElement) -> Bool {
        madeMailDraft?.pid == target.processIdentifier && madeMailDraft?.window == window
    }

    private func recordNewMailDraft(before: [AXUIElement], context: GeneralContext) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while context.authority.isActive, !Task.isCancelled, .now < deadline {
            if let now = context.root.read(kAXWindowsAttribute) as? [AXUIElement],
               let focusedWin = context.root.element(kAXFocusedWindowAttribute) ?? context.root.element(kAXMainWindowAttribute) {
                let added = now.filter { !before.contains($0) }
                if added.count == 1, added[0] == focusedWin {
                    let fields = mailDraftFields(in: focusedWin)
                    if QuietMail.captureNewWindow(before: before, after: now, focused: focusedWin,
                                                  recipients: fields.recipients,
                                                  initialSubject: fields.subject) != nil {
                        madeMailDraft = (context.target.processIdentifier, focusedWin)
                    }
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func mailDraftFields(in window: AXUIElement) -> (recipients: QuietMail.Recipients, subject: String?) {
        var recipients = QuietMail.Recipients()
        var subject: String?
        let deadline = ContinuousClock.now + .milliseconds(150)
        var queue = [window], offset = 0
        while offset < queue.count, offset < 256, ContinuousClock.now < deadline {
            let node = queue[offset]; offset += 1
            if node.sensitive { continue }
            let role = node.string(kAXRoleAttribute)
            if [kAXTextFieldRole, kAXComboBoxRole].contains(role) {
                let key = ActionRisk.normalized(node.rawLabel)
                if key == "to" || key == "to:" { recipients.to = node.editorText }
                else if key == "cc" || key == "cc:" { recipients.cc = node.editorText }
                else if key == "bcc" || key == "bcc:" { recipients.bcc = node.editorText }
                else if key == "subject" || key == "subject:" { subject = node.editorText }
            }
            if let kids = node.read(kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: kids.prefix(max(0, 256 - queue.count)))
            }
        }
        return (recipients, subject)
    }

    /// Reads what is selected in every observed list, outline and table so later
    /// menu, shortcut, Return or text steps stay bound to it.
    private func currentSelection(in window: AXUIElement) -> SelectionReading<AXUIElement> {
        guard scanStatus == .complete, layerStatus == .complete, self.window == window else {
            return .init(complete: false)
        }
        // One deadline covers the entire reading, including all row descendants.
        let budget = AXReadBudget(deadline: .now + .milliseconds(250))
        let source = budget.limiting(reader(.window()))
        func sensitive(_ node: AXUIElement, role: String) -> Bool {
            AXTreeCrawler.isSecureField(role: role, subrole: source.text(node, kAXSubroleAttribute),
                                         title: source.text(node, kAXTitleAttribute),
                                         descriptionText: source.text(node, kAXDescriptionAttribute))
        }
        var reading = SelectionReading<AXUIElement>()
        for container in selectionContainers {
            let role = source.role(container)
            guard budget.available, AXFormRank.collections.contains(role),
                  container.element(kAXWindowAttribute) == window,
                  path(container, through: activeLayer ?? window, budget: budget) != nil else {
                return .init(complete: false)
            }
            let items = SelectionReading<AXUIElement>.selectedItems(role: role) { key in
                guard budget.available else { return (.cannotComplete, nil) }
                var value: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(container, key as CFString, &value)
                return (status, value as? [AXUIElement])
            }
            guard let items, budget.available else { return .init(complete: false) }
            let hidden = !items.isEmpty && sensitive(container, role: role)
            reading.add(container, selected: items, withinBudget: { budget.available }) { item in
                guard !hidden else { return nil }
                let itemRole = source.role(item)
                guard !sensitive(item, role: itemRole) else { return nil }
                let name = itemRole == kAXRowRole
                    ? AXScreenReading.name(of: item, focused: focused, reader: source) ?? ""
                    : source.rawLabel(item)
                guard name.isEmpty, path(focused, through: window, budget: budget)?.contains(item) == true else { return name }
                return "item being edited" // The focused field already identifies it.
            }
            guard reading.complete else { return reading }
        }
        return budget.available ? reading : .init(complete: false)
    }

    private func consumeListGrant(action: DesktopAction, target: NSRunningApplication, bundle: String,
                                  window: AXUIElement, control: AXUIElement?, currentText: String?,
                                  risk: ActionRisk) -> Bool {
        guard let grant = activeListGrant, !grant.isFinished else { return false }
        if webFrames.site(control)?.embedded == true || action.element.flatMap({ snapshots[$0]?.sameLabel?.acrossFrames }) == true {
            activeListGrant = nil
            return false
        }
        guard let selection = currentSelection(in: window).repeatKey else {
            activeListGrant = nil // The list was approved for a selection that can no longer be read.
            return false
        }
        let state = StepListApproval.StateSnapshot(
            pid: target.processIdentifier, bundle: bundle,
            windowID: boundScope.map { Int($0.windowID) },
            document: window.documentReference,
            selection: selection,
            controlRole: control?.string(kAXRoleAttribute),
            controlName: control?.rawLabel,
            currentText: currentText
        )
        let isNewEmptyFocused = control != nil && control == focused && currentText == ""
        let check = grant.consumeStep(
            taskID: activeListTaskID, kind: action.kind,
            text: action.args.text ?? action.args.value,
            keys: action.args.keys.flatMap(ActionRisk.canonicalKeys),
            currentState: state, currentRisk: risk,
            newFieldIsSingleEmptyFocused: isNewEmptyFocused,
            authorityActive: authority?.isActive == true
        )
        switch check {
        case .approved:
            return true
        case .voided:
            activeListGrant = nil
            return false
        }
    }

    private func settleListGrant(_ result: DesktopResult) {
        guard let grant = activeListGrant else { return }
        if grant.recordOutcome(verified: result.verified, certainty: result.dispatchCertainty) != nil || grant.isFinished {
            activeListGrant = nil
        }
    }

    private func isAppleSigned(_ target: NSRunningApplication, bundle: String) -> Bool {
        if let known = signedByApple, known.pid == target.processIdentifier, known.launched == target.launchDate,
           known.bundle == bundle { return known.valid }
        let valid = AppleSignature.matches(pid: target.processIdentifier, bundle: bundle)
        signedByApple = (target.processIdentifier, target.launchDate, bundle, valid)
        return valid
    }

    /// Lets a stopped edit prove what it did. It can never resume the task.
    private func recordInterruptible(_ action: DesktopAction, field: AXUIElement, ref: Int, expected: String,
                                     revision: UInt64, in context: GeneralContext) {
        guard let editor = snapshots[ref] else { return }
        let target = context.target, window = context.window, root = context.root
        interruptedEdit = InterruptedEdit(action: action, revision: revision, scope: scopeID,
                                          editor: editor) { [weak self] in
            guard let self, self.app == target, !target.isTerminated,
                  context.behind || target.isActive,
                  self.window == window, self.handles[ref] == field,
                  self.activeLayer == nil, self.scanStatus == .complete,
                  !self.requiresHuman, !self.visualHold, self.guidanceFrame(ref: ref) != nil,
                  self.snapshots[ref] == editor, field.editable,
                  field.element(kAXWindowAttribute) == window,
                  field.editorText?.utf8.elementsEqual(expected.utf8) == true,
                  self.bindingMatches(root: root, window: window) else { return nil }
            return (DesktopObservation(bundleID: context.bundle, elements: [editor], scopeID: self.scopeID),
                    self.currentCaptureBinding)
        }
    }

    /// Resolve a Command chord, with any other modifiers, from the active app.
    /// Never open a menu to discover a shortcut.
    private func shortcutItem(_ keys: String, in context: GeneralContext) -> RiskControl? {
        guard let chord = ActionRisk.menuKey(keys),
              let focus = context.root.element(kAXFocusedUIElementAttribute),
              let chain = path(focus, through: context.window),
              chain.allSatisfy({ !["", "AXWebArea"].contains($0.string(kAXRoleAttribute)) }),
              let bar = context.root.element(kAXMenuBarAttribute),
              let headings = bar.read(kAXChildrenAttribute) as? [AXUIElement], headings.count <= 32 else { return nil }
        let deadline = ContinuousClock.now + .milliseconds(350)
        var remaining = 512
        var menus: [(title: String, menu: AXUIElement)] = []
        for heading in headings {
            guard heading.string(kAXRoleAttribute) == kAXMenuBarItemRole,
                  let below = heading.read(kAXChildrenAttribute) as? [AXUIElement], below.count == 1 else { return nil }
            menus.append((heading.rawLabel, below[0]))
        }
        func read(_ item: AXUIElement) -> MenuPath.Entry<AXUIElement>? {
            guard remaining > 0, ContinuousClock.now < deadline else { return nil }
            remaining -= 1
            let role = item.string(kAXRoleAttribute)
            guard role == kAXMenuRole || role == kAXMenuItemRole else { return nil }
            var entry = MenuPath.Entry<AXUIElement>()
            var children: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(item, kAXChildrenAttribute as CFString, &children)
            if status == .success, let nodes = children as? [AXUIElement], nodes.count <= remaining {
                entry.children = nodes
            } else if role == kAXMenuRole || ![AXError.noValue, .attributeUnsupported].contains(status) {
                return nil
            }
            guard role == kAXMenuItemRole else { return entry }
            entry.title = entry.children.isEmpty ? "" : item.rawLabel
            var value: CFTypeRef?
            let keyStatus = AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &value)
            if keyStatus == .noValue || keyStatus == .attributeUnsupported { return entry }
            guard keyStatus == .success, let key = value as? String else { return nil }
            guard key.lowercased() == chord.key || (keys == "shift+cmd+=" && key == "+") else { return entry }
            guard let modifiers = item.read(kAXMenuItemCmdModifiersAttribute) as? NSNumber else { return nil }
            guard modifiers.intValue == chord.modifiers else { return entry }
            guard item.bool(kAXEnabledAttribute) == true, !item.sensitive else { return nil }
            entry.title = item.rawLabel
            entry.matches = true
            return entry
        }
        guard let found = MenuPath.only(below: menus, read: read) else { return nil }
        var facts = RiskControl(found.item, chain: [found.item], window: context.window, bundle: context.bundle)
        facts.menuBar = found.heading
        facts.menuParents = found.parents
        facts.surface = .menu
        return facts
    }

    private func shortcutMenuMatch(_ keys: String, root: AXUIElement, window: AXUIElement,
                                   bundle: String) -> (facts: RiskControl, command: AXUIElement)? {
        guard let chord = ActionRisk.menuKey(keys),
              let bar = root.element(kAXMenuBarAttribute),
              let headings = bar.read(kAXChildrenAttribute) as? [AXUIElement], headings.count <= 32 else { return nil }
        let deadline = ContinuousClock.now + .milliseconds(350)
        var remaining = 512
        var menus: [(title: String, menu: AXUIElement)] = []
        for heading in headings {
            guard heading.string(kAXRoleAttribute) == kAXMenuBarItemRole,
                  let below = heading.read(kAXChildrenAttribute) as? [AXUIElement], below.count == 1 else { return nil }
            menus.append((heading.rawLabel, below[0]))
        }
        func read(_ item: AXUIElement) -> MenuPath.Entry<AXUIElement>? {
            guard remaining > 0, ContinuousClock.now < deadline else { return nil }
            remaining -= 1
            let role = item.string(kAXRoleAttribute)
            guard role == kAXMenuRole || role == kAXMenuItemRole else { return nil }
            var entry = MenuPath.Entry<AXUIElement>()
            var children: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(item, kAXChildrenAttribute as CFString, &children)
            if status == .success, let nodes = children as? [AXUIElement], nodes.count <= remaining {
                entry.children = nodes
            } else if role == kAXMenuRole || ![AXError.noValue, .attributeUnsupported].contains(status) {
                return nil
            }
            guard role == kAXMenuItemRole else { return entry }
            entry.title = entry.children.isEmpty ? "" : item.rawLabel
            var value: CFTypeRef?
            let keyStatus = AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &value)
            if keyStatus == .noValue || keyStatus == .attributeUnsupported { return entry }
            guard keyStatus == .success, let key = value as? String else { return nil }
            guard key.lowercased() == chord.key || (keys == "shift+cmd+=" && key == "+") else { return entry }
            guard let modifiers = item.read(kAXMenuItemCmdModifiersAttribute) as? NSNumber else { return nil }
            guard modifiers.intValue == chord.modifiers else { return entry }
            guard item.bool(kAXEnabledAttribute) == true, !item.sensitive, item.supports(kAXPressAction) else { return nil }
            entry.title = item.rawLabel
            entry.matches = true
            return entry
        }
        guard let found = MenuPath.only(below: menus, read: read) else { return nil }
        var facts = RiskControl(found.item, chain: [found.item], window: window, bundle: bundle)
        facts.menuBar = found.heading
        facts.menuParents = found.parents
        facts.surface = .menu
        return (facts, found.item)
    }

    private func shortcutGeneral(_ action: DesktopAction, in context: GeneralContext) async -> DesktopResult {
        guard context.mode == .drive else { return .refused(pointerNeededMessage) }
        guard action.element == nil, let raw = action.args.keys, let keys = ActionRisk.canonicalKeys(raw) else {
            return .refused("Unknown shortcut.", refresh: true)
        }
        let window = context.window, identity = binding, field = focused
        func find() -> (facts: RiskControl, command: AXUIElement)? {
            shortcutMenuMatch(keys, root: context.root, window: window, bundle: context.bundle)
        }
        let match = find()
        let menuItem = match?.facts ?? shortcutItem(keys, in: context)
        // Press the matching native menu item directly instead of sending keys so a web
        // page cannot catch it and focus cannot move in between (and background works).
        let command = match?.command
        guard !context.behind || command != nil else {
            return .refused("The shortcut changed. Nothing was sent.", refresh: true)
        }
        let movement = paragraphSelection
        if let movement {
            guard command == nil, activeLayer == nil, !context.repeated, let field, isObservedEditor(field),
                  movement.accepts(action, bundle: context.bundle, field: field) else {
                return .refused("Check the TextEdit selection.")
            }
        }
        let events = command == nil && movement == nil ? KeyDelivery.events(keys) : []
        guard let events else {
            return .refused("This shortcut does not match the current keyboard layout.", refresh: true)
        }
        let editorKey = ActionRisk.editsWithKey(keys)
        let roleAtStart = editorKey ? field?.string(kAXRoleAttribute) : nil
        let bindReturn = keys.split(separator: "+").last == "return" && ActionRisk.needsReturnBinding(context.bundle)
        let editsText = ActionRisk.bindsShortcutEditor(role: roleAtStart, bindReturn: bindReturn)
        let standaloneSearch = bindReturn && roleAtStart == "AXSearchField"
        func editorIdentity() -> AXEditorIdentity<AXUIElement>? {
            guard editsText, let field else { return nil }
            let text: String
            if standaloneSearch {
                // Read-only Return evidence. Do not make this role generally editable.
                guard field.string(kAXRoleAttribute) == roleAtStart, !field.sensitive,
                      field.bool(kAXEnabledAttribute) != false,
                      let value = field.read(kAXValueAttribute) as? String else { return nil }
                text = value
            } else {
                guard let value = field.editorText else { return nil }
                text = value
            }
            let range = field.selectedRange
            if standaloneSearch {
                guard let range, AXPresentationPolicy.editorRange(range, in: text) != nil else { return nil }
            }
            return AXEditorIdentity(pid: context.target.processIdentifier, scope: scopeID, window: window,
                field: field, focus: focused, selection: range, text: text)
        }
        let original = editorIdentity()
        let destination = editsText ? editDestination : nil
        func editorMatches() -> Bool {
            guard editsText else { return true }
            guard let destination, let original else { return false }
            return editDestination == destination && editorIdentity() == original
        }
        let selection = editsText ? original?.selection : (editorKey && field?.sensitive == false ? field?.selectedRange : nil)
        let approvedDest = context.authority.activeRevision.map {
            isApprovedSave(revision: $0, bundle: context.bundle, window: window)
        } ?? false
        func returnBinding() -> ActionRisk.ReturnBinding<AXUIElement>? {
            guard bindReturn, let field, context.owns(field) else { return nil }
            let owner = activeLayer ?? window
            guard let chain = path(field, through: owner) else { return nil }
            let target = RiskControl(field, chain: chain, window: window, bundle: context.bundle)
            let layer = RiskControl(owner, chain: [owner], window: window, bundle: context.bundle)
            var button: AXUIElement?
            var facts: RiskControl?
            if layer.surface == .dialog || target.surface == .dialog {
                guard let item = owner.element(kAXDefaultButtonAttribute), context.owns(item),
                      let pathToOwner = path(item, through: owner) else { return nil }
                button = item
                facts = RiskControl(item, chain: pathToOwner, window: window, bundle: context.bundle)
            }
            guard context.root.element(kAXFocusedUIElementAttribute) == field,
                  button == nil || owner.element(kAXDefaultButtonAttribute) == button else { return nil }
            return .init(focus: field, target: target, owner: owner, layer: layer, button: button, buttonFacts: facts)
        }
        let originalReturn = returnBinding()
        func risk() -> ActionRisk {
            let owner = activeLayer ?? window
            let freshReturn = returnBinding()
            if bindReturn && originalReturn?.matches(freshReturn) != true { return .unknownReturn }
            let layer = freshReturn?.layer ?? RiskControl(owner, chain: [owner], window: window, bundle: context.bundle)
            let role = activeLayer?.string(kAXRoleAttribute)
            // Secure input belongs to whichever app is in front. It matters only when keys are sent.
            guard field.map({ !$0.sensitive }) ?? true, command != nil || !IsSecureEventInputEnabled() else {
                return .refuse("Canopy does not type into secure fields.")
            }
            let editor = field.flatMap { field -> RiskControl? in
                guard standaloneSearch || field.editable else { return nil }
                return freshReturn?.target ?? RiskControl(field, chain: path(field, through: owner) ?? [field],
                                                           window: window, bundle: context.bundle)
            }
            if freshReturn?.target.isSearchField == true && original?.selection == nil { return .unknownReturn }
            if editsText && (editor?.role != roleAtStart || original == nil || destination == nil) {
                return .refuse("Canopy cannot verify the document and selection.")
            }
            if keys == "return", layer.surface == .window, editor?.surface == .window,
               returnNamesFolder(in: context) { return .run }
            if !bindReturn, let menuItem, command != nil {
                let quiet = QuietMenu.risk(menuItem, parents: menuItem.menuParents,
                                           appleSigned: isAppleSigned(context.target, bundle: context.bundle),
                                           windowClear: windowIsClear(window),
                                           privateFolder: QuietMenu.isNewFolder(menuItem) && folder(shownIn: window) != nil)
                if quiet == .run { return .run }
            }
            // A web view can expose a button role but intercept Tab itself.
            let nativeFocus = ActionRisk.tabMovesFocus(roleAtStart) &&
                path(field, through: window)?.allSatisfy { !["", "AXWebArea"].contains($0.string(kAXRoleAttribute)) } == true
            let decision = ActionRisk.shortcut(keys, bundle: context.bundle, field: editor,
                inMenu: role == kAXMenuRole || role == "AXPopover",
                inDialog: layer.surface == .dialog || editor?.surface == .dialog, menuItem: menuItem,
                selection: selection, nativeFocusRole: nativeFocus ? roleAtStart : nil,
                approvedDestination: approvedDest, returnTarget: freshReturn?.target, layer: layer,
                defaultButton: freshReturn?.buttonFacts)
            return gated(decision, .keys(keys), on: editor, chain: field.flatMap { path($0, through: owner) } ?? [])
        }
        let naming = keys == "return" && returnNamesFolder(in: context)
        defer { madeFolder = nil }
        guard command != nil || CGPreflightPostEventAccess() else {
            return .refused("Accessibility permission is needed for shortcuts")
        }
        let textAtStart = editsText ? field?.editorText : nil
        let expectedNewline = (keys == "return" && editsText) ? {
            guard let sel = original?.selection, let textAtStart else { return nil as String? }
            return Self.inserting("\n", into: textAtStart, selection: sel)
        }() : nil
        let wasEdited = keys == "cmd+s" ? window.bool("AXEdited") : nil
        let docURL: URL? = keys == "cmd+s" ? ((window.read(kAXDocumentAttribute) as? URL)
            ?? (window.read(kAXDocumentAttribute) as? String).flatMap(URL.init(string:))) : nil
        let textBeforeSave = keys == "cmd+s" ? field?.editorText : nil
        let untitledSave = action.args.save_stamp?.hasPrefix("untitled:") == true
        func matchesEdit() -> Bool {
            guard let stamp = action.args.save_stamp else { return true }
            guard keys == "cmd+s", let field, let textBeforeSave,
                  untitledSave ? action.args.review == "required" :
                      docURL?.absoluteString.utf8.elementsEqual(window.documentReference.utf8) == true,
                  field.editorText?.utf8.elementsEqual(textBeforeSave.utf8) == true,
                  textEditStamp(action, in: context, field: field, text: textBeforeSave) == stamp,
                  context.sameFocus(), observationCurrent(identity) else { return false }
            return true
        }
        guard matchesEdit() else { return .refused("Check the edited document before saving.") }
        let committedLabel = (keys == "return" && editsText) ? textAtStart : nil
        let fieldLabelAtStart = field?.rawLabel ?? ""
        let previewPageBefore = (keys == "return" && context.bundle.lowercased() == "com.apple.preview" &&
                                 ActionRisk.normalized(fieldLabelAtStart) == "page")
            ? Self.previewPageNumber(in: window) : nil
        let boundSelection = currentSelection(in: window)
        func selectionMatches() -> Bool {
            boundSelection.complete && boundSelection.matches(currentSelection(in: window))
        }
        func reviewed() -> ActionRisk {
            let decision = boundSelection.review(risk())
            let sited = webFrames.site(field)?.review(decision) ?? decision
            return movement == nil ? sited : sited.raised(to: .ask("Select the previous paragraph in TextEdit?"))
        }
        let stepRisk = reviewed()
        let listCovered = !untitledSave && movement == nil && !context.repeated && consumeListGrant(action: action, target: context.target,
                                                                bundle: context.bundle, window: window,
                                                                control: field, currentText: field?.editorText, risk: stepRisk)
        var opening = GeneralAction.WindowOpening<AXUIElement>(menuItem)
        var before: AXChangeProbe?
        let commandFrame = command.map(Self.recordedFrame) ?? []
        let fieldFrame = field.map(Self.recordedFrame) ?? []
        let fieldRole = field?.string(kAXRoleAttribute) ?? ""
        var result = await GeneralAction.perform(action, authority: context.authority,
            risk: listCovered ? .run : stepRisk, repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: confirmation(action, title: "Press " + ActionConfirmation.quoted(keys, limit: .max) + "?",
                                  detail: windowDetail(window) + (menuItem.map { ($0.menuParents + [$0.label]).map { " · " + ActionConfirmation.quoted($0, limit: .max) }.joined() } ?? ""),
                                  place: boundSelection.summary,
                                  controlName: movement.map { "Select and bold “" + $0.preview + "”. I won’t skip blank lines." },
                                  in: context),
            selectionMatches: selectionMatches, selectionReady: context.selectionReady,
            current: {
                context.sameFocus() && observationCurrent(identity) && (context.behind || context.target.isActive) &&
                    (field.map { context.owns($0) } ?? true) &&
                    (!editorKey || (field?.string(kAXRoleAttribute) == roleAtStart && field?.selectedRange == selection)) &&
                    editorMatches()
            },
            recheck: {
                let now = find()
                guard now?.facts == menuItem || (now == nil && shortcutItem(keys, in: context) == menuItem),
                      now?.command == match?.command else { return .refuse("The shortcut changed.") }
                let fresh = reviewed()
                return listCovered && fresh == stepRisk ? .run : fresh
            }, prepare: { before = AXChangeProbe(root: context.root, target: field) },
            requireVerification: movement != nil || (action.args.save_stamp != nil && !untitledSave),
            grounded: { opening.grounded(context.groundedWindows()) },
            openedWindow: { context.openedWindow(opening) },
            precommit: {
                guard matchesEdit() else { return .refused("Check the edited document before saving.") }
                if let command {
                    if let field, self.webFrames.contains(field),
                       let refusal = self.coverHold(field, role: fieldRole, observed: fieldFrame, kind: action.kind,
                                                   mode: context.mode, window: window) { return refusal }
                    return self.coverHold(command, role: kAXMenuItemRole as String,
                                          observed: commandFrame, kind: action.kind,
                                          mode: context.mode, window: window)
                }
                if let field {
                    return self.coverHold(field, role: fieldRole, observed: fieldFrame,
                                          kind: action.kind, mode: context.mode, window: window)
                }
                return self.applyPinnedStale() ? .refused("Observed layout changed", refresh: true) : nil
            },
            finalTargetMatches: {
                !bindReturn || originalReturn?.matchesForDispatch(stillCurrent: context.stillCurrent,
                    readBinding: returnBinding, editorMatches: editorMatches,
                    readFocus: { context.root.element(kAXFocusedUIElementAttribute) }) == true
            },
            write: {
                guard matchesEdit() else { return .unknown }
                opening.freezeBeforeWrite()
                if let movement { return movement.write(to: field) }
                if let command { return command.pressOnce() }
                // Always release the key, even if Stop arrives in between.
                for event in events { event.postToPid(context.target.processIdentifier) }
                return .delivered
            }, effect: {
                if let movement {
                    guard let field, context.sameWindow(), context.owns(field) else { return .none }
                    return movement.readback(editor: field, focused: context.root.element(kAXFocusedUIElementAttribute),
                                             range: field.selectedRange, text: field.editorText)
                }
                if naming, madeFolder?.folder.isNamed == true { return .verified("The new folder has its name") }
                if let expectedNewline, let field, context.owns(field), let now = field.editorText,
                   now.utf8.elementsEqual(expectedNewline.utf8) {
                    return .verified("AX newline insertion matched")
                }
                if keys == "cmd+s" {
                    // The person must choose the name and location. Never credit a disk write here.
                    if untitledSave {
                        let sheets = window.read("AXSheets") as? [AXUIElement]
                        return sheets?.isEmpty == false ? .changed : .none
                    }
                    // Read-back without touching or closing any other open document.
                    if let docURL, let textBeforeSave,
                       TextEditSaveProof.diskMatches(docURL, text: textBeforeSave), matchesEdit() {
                        return .verified("Saved document matched exact text")
                    }
                    if action.args.save_stamp != nil { return .none }
                    if wasEdited == true, window.bool("AXEdited") == false {
                        return .verified("AX document saved state verified")
                    }
                }
                if keys == "return" {
                    let bundleLower = context.bundle.lowercased()
                    if bundleLower == "com.apple.finder" {
                        if let committedLabel, !committedLabel.isEmpty,
                           context.root.element(kAXFocusedUIElementAttribute) != field,
                           Self.hasControl(in: window, role: kAXTextFieldRole, label: committedLabel) {
                            return .verified("AX renamed item matched")
                        }
                        if !editsText, let next = context.root.element(kAXFocusedUIElementAttribute), context.owns(next),
                           next.string(kAXRoleAttribute) == kAXTextFieldRole, next.editable {
                            return .verified("AX rename editor focused")
                        }
                    } else if bundleLower == "com.apple.reminders", let committedLabel, !committedLabel.isEmpty,
                              ActionRisk.normalized(fieldLabelAtStart) == "title",
                              context.root.element(kAXFocusedUIElementAttribute) != field,
                              Self.hasControl(in: window, role: kAXCheckBoxRole, label: committedLabel) {
                        return .verified("AX reminder item matched")
                    } else if bundleLower == "com.apple.preview",
                              ActionRisk.normalized(fieldLabelAtStart) == "page",
                              context.root.element(kAXFocusedUIElementAttribute) != field,
                              GeneralAction.verifiedPageNavigation(
                                  requested: committedLabel,
                                  previousPage: previewPageBefore,
                                  currentPage: Self.previewPageNumber(in: window)
                              ) {
                        return .verified("AX page navigation matched")
                    }
                }
                return before.map { AXChangeProbe(root: context.root, target: field).differs(from: $0) } == true ? .changed : .none
            }, evidence: command == nil ? "Pressed the shortcut once." : "Chose the matching menu item once.")
        if result.verified, result.evidence == "Saved document matched exact text" {
            result.editStamp = action.args.save_stamp
        }
        if listCovered {
            approvedActionID = action.id
            settleListGrant(result)
        }
        await trackWindow(opening, result: result, context: context)
        return result
    }

    /// A fallback for apps that publish no control at a visible target. What is
    /// under the point is unknown, so the user always sees it and decides.
    private func pixelGeneral(_ action: DesktopAction, in context: GeneralContext) async -> DesktopResult {
        let window = context.window, identity = binding, pid = context.target.processIdentifier
        guard context.mode == .drive, activeLayer == nil, action.element == nil,
              let (bound, generation) = visualFrame, generation == captureGeneration, let stream = visualStream,
              mediaRequirement == .imageRequired, bound.scope == boundScope, bound.scope.windowID > 0,
              let permit = action.permit, bound.seq > 0, permit.frameSeq == Int(bound.seq),
              permit.windowID == bound.scope.windowID, permit.captureGeneration == generation,
              let x = action.args.x, let y = action.args.y, let name = action.args.target,
              let point = bound.scope.axPoint(fromImagePixel: CGPoint(x: x, y: y), imageSizePx: bound.imageSizePx),
              bound.scope.bounds.contains(point), bound.scope.display?.bounds.contains(point) == true else {
            return .refused("Clicking a spot needs Act, your pointer and a current picture of the window")
        }
        func hitTarget() -> AXUIElement? {
            var hit: AXUIElement?
            var owner: pid_t = 0
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                                   &hit) == .success, let hit,
                  AXUIElementGetPid(hit, &owner) == .success, owner == pid,
                  hit == window || hit.element(kAXWindowAttribute) == window else { return nil }
            return hit
        }
        guard let target = hitTarget() else { return .refused("Something else covers that point", refresh: true) }
        guard !handles.contains(where: { $0.value == target && snapshots[$0.key]?.role != "AXScrollArea" }) else {
            return .refused("That point is a listed control. Use ax_press with its number.", refresh: true)
        }
        guard let frame = stream.latest(since: bound.timestamp), frame.scope == bound.scope,
              stream.matches(bound), CGPreflightPostEventAccess() else {
            return .refused("The window image changed", refresh: true)
        }
        func facts() -> RiskControl {
            RiskControl(target, chain: path(target, through: window) ?? [target], window: window, bundle: context.bundle)
        }
        let seen = facts()
        let targetFrame = Self.recordedFrame(target)
        func risk() -> ActionRisk {
            gated(GeneralAction.recheck(seen, facts()) { .pixel($0, described: name) }, .press, on: seen,
                  chain: path(target, through: window) ?? [])
        }
        let picture = ActionConfirmation.Picture(jpeg: frame.jpeg, point: CGPoint(x: x, y: y),
            size: CGPoint(x: bound.imageSizePx.width, y: bound.imageSizePx.height))
        let ask = confirmation(action, title: "Click the marked point?",
                               detail: windowDetail(window), link: seen, picture: picture, in: context)
        var before: AXChangeProbe?
        return await GeneralAction.perform(action, authority: context.authority, risk: risk(), repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: ask.map { ask in { reason in
                guard await ask(reason) else { return false }
                // The question can outlast the sample. Look at the window once more.
                _ = try? await stream.frame(since: Date().timeIntervalSince1970)
                return true
            } },
            current: {
                context.sameFocus() && observationCurrent(identity) && context.target.isActive &&
                    captureGeneration == generation && boundScope == bound.scope &&
                    AXTreeCrawler.frameAttribute(window) == bound.scope.bounds && hitTarget() == target &&
                    stream.matches(bound)
            }, recheck: risk, prepare: { before = AXChangeProbe(root: context.root, target: nil) },
            ready: context.stillCurrent,
            grounded: context.grounded,
            precommit: {
                // Test the actual click point, which can differ from the element midpoint.
                if self.applyPinnedStale() || Self.recordedFrame(target) != targetFrame {
                    return .refused("Observed layout changed", refresh: true)
                }
                guard hitTarget() == target else {
                    return .refused(TargetRefusal.covered.message, refresh: true)
                }
                return nil
            },
            pixelImageMatches: { stream.matches(bound) },
            write: {
                guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                       mouseCursorPosition: point, mouseButton: .left) else { return .unknown }
                visualFrame = nil
                for event in [down, up] {
                    event.flags = []
                    event.setIntegerValueField(.eventSourceUserData, value: HumanTakeoverConfig().injectedEventMagicTag)
                    event.setIntegerValueField(.mouseEventClickState, value: 1)
                    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(bound.scope.windowID))
                    event.postToPid(pid)
                }
                return .delivered
            }, effect: {
                let accessible = before.map { AXChangeProbe(root: context.root, target: nil).differs(from: $0) } == true
                return accessible || !stream.matches(bound) && stream.hasNewerPixels(than: bound) ? .changed : .none
            }, evidence: "Clicked the approved point once.")
    }

    func requestedMenuView(_ request: QuietMenu.RequestedView?, for action: DesktopAction,
                           bundle: String, repeated: Bool, topLevel: Bool, label: String) -> QuietMenu.RequestedView? {
        guard let request, !repeated, bundle == "com.apple.Preview", topLevel,
              request.matches(action), label == request.label else { return nil }
        return request
    }

    // worksBehind permits a menu route without activation. It says nothing
    // about which app and window actually have focus when we check the risk.
    func requestedViewIsForeground<Window: Equatable>(
        mode: BrainExecutionMode, active: Bool, pid: pid_t, frontmost: pid_t?,
        window: Window, focused: Window?
    ) -> Bool {
        generalActions && mode == .drive && active && frontmost == pid && focused == window &&
            generalConsent?() == true && confirmAction != nil
    }

    private func performMail<Handle>(_ action: DesktopAction, using workflow: MailWorkflow<Handle>,
                                     authority: LiveExecutionAuthority, repeated: Bool) async -> DesktopResult {
        guard generalActions, generalConsent?() == true, confirmAction != nil,
              let grant = inputTargets.grant else {
            workflow.reviewState.clear()
            return .refused("Mail needs Drive consent and local approval.")
        }
        let identity = binding
        let result = await workflow.run(action, grant: grant.id, authority: authority, repeated: repeated, pace: actionPace, sleep: paceSleep,
            review: { title, plan in
                self.manipulationApproval(action, app: "Mail", title: title, detail: plan, picture: nil,
                                          authority: authority, identity: identity)
            }, update: { request, deadline in
                self.approvedActionID = nil
                guard let show = self.reviewMailUpdate else { return .withdrawn }
                let revision = authority.activeRevision
                return await show(request, deadline) {
                    revision != nil && authority.activeRevision == revision &&
                        self.manipulationCurrent(action, authority: authority, identity: identity)
                }
            }, risk: {
                guard self.manipulationCurrent(action, authority: authority, identity: identity) else {
                    return .refuse("Mail review expired.")
                }
                return self.gated(.ask("Review this Mail step and its scope."), .press, on: nil, roles: [])
            })
        if !result.ok, result.dispatchCertainty == .notSent { approvedActionID = nil }
        return result
    }

    private func menuGeneral(_ action: DesktopAction, in context: GeneralContext,
                             request: QuietMenu.RequestedView?) async -> DesktopResult {
        guard action.element == nil, let section = action.args.target, let item = action.args.value else {
            return .refused("A named menu and item are required")
        }
        func find() -> (heading: AXUIElement, menu: AXUIElement, command: AXUIElement, parents: [AXUIElement])? {
            guard let bar = context.root.element(kAXMenuBarAttribute),
                  let heading = AXPresentationControls.child(bar, role: kAXMenuBarItemRole, title: section),
                  var menu = AXPresentationControls.child(heading, role: kAXMenuRole) else { return nil }
            func entry(_ title: String) -> AXUIElement? {
                guard let items = menu.read(kAXChildrenAttribute) as? [AXUIElement], items.count <= 256,
                      let index = MenuPath.match(title, in: items.map(\.rawLabel)) else { return nil }
                let found = items[index]
                return found.string(kAXRoleAttribute) == kAXMenuItemRole && !found.sensitive &&
                    found.bool(kAXEnabledAttribute) == true ? found : nil
            }
            // An item can have " > " in its own name, so the whole name comes first.
            if let command = entry(item) { return (heading, menu, command, []) }
            guard let steps = MenuPath.steps(item) else { return nil }
            var parents: [AXUIElement] = []
            for step in steps.dropLast() {
                guard let parent = entry(step),
                      let submenu = AXPresentationControls.child(parent, role: kAXMenuRole) else { return nil }
                parents += [menu, parent]
                menu = submenu
            }
            return steps.last.flatMap(entry).map { (heading, menu, $0, parents) }
        }
        guard let (heading, menu, command, parents) = find() else {
            return .refused("That menu item is missing, unavailable or not unique.", refresh: true)
        }
        guard AXPresentationControls.child(command, role: kAXMenuRole) == nil,
              command.supports(kAXPressAction) else {
            return .refused("That item opens another menu. Name the item inside it, such as \"Font > Bold\".", refresh: true)
        }
        let label = command.rawLabel, identity = binding
        let view = requestedMenuView(request, for: action, bundle: context.bundle, repeated: context.repeated,
                                     topLevel: parents.isEmpty, label: label)
        func viewItem(_ view: QuietMenu.RequestedView, after: Bool) -> AXUIElement? {
            var owner: pid_t = 0
            guard let bar = context.root.element(kAXMenuBarAttribute),
                  AXPresentationControls.child(bar, role: kAXMenuBarItemRole, title: "View") == heading,
                  AXPresentationControls.child(heading, role: kAXMenuRole) == menu,
                  let entries = menu.read(kAXChildrenAttribute) as? [AXUIElement], entries.count <= 128,
                  let index = view.uniqueIndex(in: entries.map(\.rawLabel), after: after),
                  entries[index].string(kAXRoleAttribute) == kAXMenuItemRole,
                  entries[index].string(kAXTitleAttribute) == (after ? view.inverse : view.label),
                  AXUIElementGetPid(entries[index], &owner) == .success,
                  owner == context.target.processIdentifier else { return nil }
            return entries[index]
        }
        func viewInFront() -> Bool {
            // AX may block. Recheck the active process after the window read.
            let focused = context.root.element(kAXFocusedWindowAttribute)
            return requestedViewIsForeground(
                mode: context.mode, active: context.target.isActive, pid: context.target.processIdentifier,
                frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                window: context.window, focused: focused)
        }
        let thumbnails = context.bundle == "com.apple.Preview" && section == "View" &&
            (label == "Thumbnails" || item == "Thumbnails")
        if thumbnails && (label != "Thumbnails" || item != label || !parents.isEmpty) {
            return .refused("Check the exact Preview Thumbnails menu item.")
        }
        let thumbnailRevision = context.authority.activeRevision
        var thumbnailBindingLost = false
        func thumbnailSelection(afterPress: Bool) -> PreviewThumbnails.Selection? {
            guard !thumbnailBindingLost else { return nil }
            let selection = PreviewThumbnails.read(current: {
                guard let permit = action.permit, permit.cmdID == action.id,
                      let windowID = permit.windowID, windowID != 0, boundScope?.windowID == windowID,
                      let thumbnailRevision, !context.behind,
                      let now = find(), now.parents.isEmpty,
                      now.heading == heading, now.menu == menu, now.command == command,
                      command.string(kAXTitleAttribute) == "Thumbnails",
                      (afterPress ? context.sameWindow() : context.sameFocus()), viewInFront(),
                      observationCurrent(identity), !Task.isCancelled,
                      context.authority.activeRevision == thumbnailRevision,
                      permit.expiresAt > Date().timeIntervalSince1970 else { return false }
                return true
            }, sample: {
                var owner: pid_t = 0
                guard AXUIElementGetPid(command, &owner) == .success, owner == context.target.processIdentifier,
                      let entries = menu.read(kAXChildrenAttribute) as? [AXUIElement], entries.count <= 256,
                      let index = entries.firstIndex(of: command),
                      PreviewThumbnails.uniqueItem(entries.map(\.rawLabel), index: index) else { return nil }
                var value: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(command, kAXMenuItemMarkCharAttribute as CFString, &value)
                return PreviewThumbnails.selection(status: status, mark: value as? String)
            })
            // Do not retry a lost binding or an ambiguous mark during settling.
            if selection == nil { thumbnailBindingLost = true }
            return selection
        }
        func currentView() -> QuietMenu.RequestedView? {
            guard let view, !hasSensitiveContent,
                  view.current(observation: binding, revision: context.authority.activeRevision),
                  viewItem(view, after: false) == command, viewInFront() else { return nil }
            return view
        }
        let inverse = AXPresentationPolicy.inverseMenu(section: section, item: label)
        if !generalActions {
            guard let inverse, label == item, !AXPresentationControls.hasTitle(menu, inverse) else {
                return .refused("This client can only change a reversible View setting.")
            }
        }
        func facts() -> RiskControl {
            var control = RiskControl(command, chain: [command, menu] + parents.reversed() + [heading],
                                      window: context.window, bundle: context.bundle)
            control.menuBar = heading.rawLabel
            control.surface = .menu
            return control
        }
        let seen = facts()
        let parentTitles = parents.map(\.rawLabel).filter { !$0.isEmpty }
        func risk() -> ActionRisk {
            // Found in this app's own menu bar, which no page can draw.
            gated(GeneralAction.recheck(seen, facts()) { item in
                let signed = isAppleSigned(context.target, bundle: context.bundle)
                let clear = windowIsClear(context.window)
                if parentTitles.isEmpty,
                   QuietMail.allowsSave(item, madeByTask: isMadeMailDraft(target: context.target, window: context.window),
                                        appleSigned: signed, windowClear: clear,
                                        recipients: mailRecipients(in: context.window)) {
                    return .run
                }
                return QuietMenu.risk(item, parents: parentTitles, appleSigned: signed,
                                      windowClear: clear,
                                      privateFolder: QuietMenu.isNewFolder(item) && folder(shownIn: context.window) != nil,
                                      requestedView: currentView())
            }, .press, on: seen, chain: [command, menu] + parents.reversed() + [heading, context.root])
        }
        let isMailSave = parentTitles.isEmpty && QuietMail.allowsSave(
            seen, madeByTask: isMadeMailDraft(target: context.target, window: context.window),
            appleSigned: isAppleSigned(context.target, bundle: context.bundle),
            windowClear: windowIsClear(context.window),
            recipients: mailRecipients(in: context.window))
        let boundSelection = currentSelection(in: context.window)
        func selectionMatches() -> Bool {
            boundSelection.complete && boundSelection.matches(currentSelection(in: context.window))
        }
        func reviewed() -> ActionRisk { boundSelection.review(risk()) }
        let parent = parentTitles.isEmpty && QuietMenu.isNewFolder(seen) ? folder(shownIn: context.window) : nil
        var opening = GeneralAction.WindowOpening<AXUIElement>(parents.isEmpty ? seen : nil)
        let known = Array(handles.values)
        let commandFrame = Self.recordedFrame(command)
        let initialMark = command.read(kAXMenuItemMarkCharAttribute) as? String
        let bold = paragraphBold
        let makingBold = bold != nil
        let boldText = bold?.preview
        let boldProof = bold?.proof()
        if makingBold && (boldText == nil || boldProof == nil || !ParagraphBold.unmarked(command)) {
            return .refused("Check the selection and whether Bold is already on.")
        }
        let previousFocus = context.root.element(kAXFocusedUIElementAttribute)
        var before: AXChangeProbe?, pressed = Date()
        let decision = reviewed()
        let quietView = decision == .run ? view : nil
        let result = await GeneralAction.perform(action, authority: context.authority, risk: decision, repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: confirmation(action, title: "Choose " + ActionConfirmation.quoted(label, limit: .max) + " in the " +
                                  ActionConfirmation.quoted(section, limit: .max) + " menu?",
                                  detail: windowDetail(context.window) + parentTitles
                                      .map { " · " + ActionConfirmation.quoted($0, limit: .max) }.joined(),
                                  place: boundSelection.summary, controlName: boldText.map { "Make “" + $0 + "” bold" },
                                  in: context),
            selectionMatches: selectionMatches, selectionReady: context.selectionReady,
            current: {
                guard context.sameFocus(), observationCurrent(identity), let now = find() else { return false }
                if makingBold && !ParagraphBold.unmarked(command) { return false }
                if quietView != nil && (now.heading != heading || now.menu != menu) { return false }
                return now.command == command && now.parents == parents && command.rawLabel == label
            },
            recheck: reviewed, prepare: { before = AXChangeProbe(root: context.root, target: nil) },
            requireVerification: thumbnails || makingBold || !generalActions || quietView != nil,
            requestDeadline: quietView?.deadline,
            grounded: { opening.grounded(context.groundedWindows()) && (quietView == nil || viewInFront()) },
            openedWindow: { context.openedWindow(opening) },
            precommit: {
                @MainActor func hold() -> DesktopResult? {
                    self.coverHold(command, role: kAXMenuItemRole as String, observed: commandFrame,
                                   kind: action.kind, mode: context.mode, window: context.window)
                }
                if let bold { return bold.precommit(root: context.root, hold: hold) }
                if let refusal = hold() { return refusal }
                if thumbnails { return PreviewThumbnails.precommit(thumbnailSelection(afterPress: false)) }
                return nil
            },
            write: {
                opening.freezeBeforeWrite()
                pressed = Date()
                return command.pressOnce()
            }, effect: {
                if thumbnails { return PreviewThumbnails.effect(thumbnailSelection(afterPress: true)) }
                if let bold {
                    guard let boldProof, find()?.command == command else { return .none }
                    return bold.readback(boldProof, root: context.root,
                                         mark: command.read(kAXMenuItemMarkCharAttribute) as? String)
                }
                if let view = quietView {
                    guard viewItem(view, after: true) != nil else { return .none }
                    return .verified("AX menu changed to its inverse")
                }
                if let inverse, find() == nil,
                   AXPresentationControls.child(menu, role: kAXMenuItemRole, title: inverse) != nil {
                    return .verified("AX menu changed to its inverse")
                }
                if let initialMark, let mark = command.read(kAXMenuItemMarkCharAttribute) as? String,
                   mark != initialMark, find()?.command == command {
                    return .verified("AX menu checkmark changed")
                }
                if section == "File", label == "New Folder",
                   let next = context.root.element(kAXFocusedUIElementAttribute),
                   context.owns(next), next != previousFocus, next.string(kAXRoleAttribute) == kAXTextFieldRole, next.editable {
                    return .verified("AX new folder editor focused")
                }
                if section == "Go", label.hasPrefix("Go to Page"),
                   let next = context.root.element(kAXFocusedUIElementAttribute),
                   context.owns(next), next != previousFocus, next.string(kAXRoleAttribute) == kAXTextFieldRole,
                   ActionRisk.normalized(next.rawLabel) == "page" {
                    return .verified("AX page dialog focused")
                }
                return before.map { AXChangeProbe(root: context.root, target: nil).differs(from: $0) } == true
                    ? .changed : .none
            }, evidence: isMailSave ? QuietMail.savedReceipt : "Chose the menu item once.")
        if generalActions, result.dispatchCertainty == .dispatched || result.verified, let parent {
            await recordNewFolder(in: parent, since: pressed, known: known, context: context)
        }
        await trackWindow(opening, result: result, context: context)
        return result
    }

    private static func webArea(in window: AXUIElement) -> AXUIElement? {
        var queue = [window], offset = 0
        while offset < queue.count, offset < 120 {
            let node = queue[offset]; offset += 1
            if node.string(kAXRoleAttribute) == "AXWebArea" { return node }
            if let children = node.read(kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(max(0, 120 - queue.count)))
            }
        }
        return nil
    }

    private static func hasControl(in window: AXUIElement, role: String, label: String) -> Bool {
        var queue = [window], offset = 0
        while offset < queue.count, offset < 200 {
            let node = queue[offset]; offset += 1
            if node.string(kAXRoleAttribute) == role, node.rawLabel == label { return true }
            if let children = node.read(kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(max(0, 200 - queue.count)))
            }
        }
        return false
    }

    /// Best-effort read-back of Preview's displayed page number from the window title
    /// (e.g. "doc.pdf (page 4 of 5)") or page indicator control.
    private static func previewPageNumber(in window: AXUIElement) -> Int? {
        let pattern = #/\bpage\s+(\d+)\s+of\s+\d+\b/#.ignoresCase()
        if let match = window.string(kAXTitleAttribute).firstMatch(of: pattern),
           let page = Int(match.1), page >= 1 {
            return page
        }
        var queue = [window], offset = 0
        while offset < queue.count, offset < 120 {
            let node = queue[offset]; offset += 1
            let role = node.string(kAXRoleAttribute)
            if role == kAXStaticTextRole || role == kAXTextFieldRole {
                let text = node.string(kAXValueAttribute)
                if let match = text.firstMatch(of: pattern), let page = Int(match.1), page >= 1 {
                    return page
                }
            }
            if let children = node.read(kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(max(0, 120 - queue.count)))
            }
        }
        return nil
    }

    /// Everything that could be mistaken for the approved control, read fresh.
    private func evidence(rows wantsRows: Bool, in context: GeneralContext) -> Result<(DesktopObservation, WindowCaptureScope), TargetRefusal> {
        let deadline = ContinuousClock.now + .milliseconds(700)
        let budget = AXReadBudget(deadline: deadline), root = activeLayer ?? context.window
        let scan = AXTraversal.scan([root], limit: Self.generalScanLimit, withinBudget: { budget.available }, children: children)
        // One cache for this look only. The look after the answer makes its own.
        let cache = AXReadCache.window(), reader = reader(cache)
        let layer = transientLayer(root: context.root, window: context.window, observed: activeLayer == nil ? scan : nil,
                                   deadline: deadline, cache: cache)
        guard layer.1 == .complete else { return .failure(.incompleteScan) }
        guard layer.0 == activeLayer else { return .failure(.windowChanged) }
        let found = AXWindowScan(scan, root: root, bundle: context.bundle, general: true, reader: budget.limiting(reader),
                                 label: { budget.available ? cache.rawLabel($0) : "" }, withinBudget: { budget.available })
        guard budget.available else { return .failure(.incompleteScan) }
        if let refusal = found.approvalRefusal(layer: layer.1) { return .failure(refusal) }
        // A row and a button with one name are different things, so each is compared with its own kind.
        let rows = wantsRows
            ? AXScreenReading(scan.nodes, complete: true, root: root, reader: reader, focused: focused,
                              selectedRows: { _ in [] }, withinBudget: { budget.available }).rows : []
        guard budget.available else { return .failure(.incompleteScan) }
        let known = Dictionary(handles.map { ($0.value, $0.key) }, uniquingKeysWith: min)
        let rowNames = Dictionary(grouping: rows, by: \.name)
        func item(_ node: AXUIElement, role: String, name: String, shared: Bool) -> AXElementSnapshot {
            let frame = AXTreeCrawler.frameAttribute(node) ?? .zero
            let ref = known[node] ?? evidenceRefs[node] ?? {
                defer { nextReference += 1 }
                evidenceRefs[node] = nextReference
                return nextReference
            }()
            return AXElementSnapshot(ref: ref, role: role, label: name,
                                     frame: [frame.minX, frame.minY, frame.width, frame.height],
                                     enabled: node.bool(kAXEnabledAttribute) != false, ambiguous: shared)
        }
        let elements = wantsRows
            ? rows.map { item($0.node, role: kAXRowRole, name: $0.name, shared: (rowNames[$0.name]?.count ?? 0) > 1) }
            : found.controls.map { node in
                let name = node.rawLabel
                return item(node, role: node.string(kAXRoleAttribute), name: name, shared: found.groups[name] != nil)
            }
        guard let bounds = AXTreeCrawler.frameAttribute(context.window),
              let id = VerifiedTarget.frontWindowID(pid: context.target.processIdentifier, bounds: bounds) else {
            return .failure(.windowChanged)
        }
        let display = DisplayGeometry.containing(windowBounds: bounds, in: WindowDisplay.currentDisplayGeometries())
        return .success((DesktopObservation(bundleID: context.bundle, elements: elements, scopeID: scopeID,
                                            layer: activeLayer.map { $0.string(kAXRoleAttribute) }),
                         WindowCaptureScope(pid: context.target.processIdentifier, bundle: context.bundle,
                                            windowID: id, bounds: bounds, display: display)))
    }

    /// An answer can take half a minute. Prove from fresh evidence that it still
    /// names the same control in the same place, with a new picture when the
    /// plan was made from one. A control without a name keeps the handle checks only.
    private func approvalIdentity(_ ref: Int, name: String, in context: GeneralContext) -> GeneralAction.Identity? {
        guard generalActions, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let isRow = snapshots[ref]?.role == kAXRowRole, shared = snapshots[ref]?.sameLabel != nil, layer = layerFrame, binding = binding
        let pictured = visualFrame.map { $0.0.hasScopedImage } == true ? visualStream : nil
        var original: (DesktopObservation, WindowCaptureScope)?
        func check(_ now: (DesktopObservation, WindowCaptureScope), frame: VisualFrameBinding?) -> TargetRefusal? {
            guard let original, self.binding == binding else { return .windowChanged }
            if shared {
                guard original.1 == now.1 else { return .windowChanged }
                let before = original.0.elements.filter { $0.label == name }, after = now.0.elements.filter { $0.label == name }
                guard before == after else { return .neighboursChanged }
                return VerifiedTarget.hasLookAlike(name, in: now.0.elements) ? .lookAlike : nil
            }
            let result: Result<AXElementSnapshot, TargetRefusal>
            if let frame, let pictured {
                result = VerifiedTarget.reidentify(
                    ref: ref, from: original.0, in: now.0, originalScope: original.1, currentScope: now.1, frame: frame,
                    generation: pictured.generation, layoutRevision: pictured.currentLayoutRevision,
                    sequence: frame.seq, now: Date().timeIntervalSince1970, fullNames: true, surface: layer)
            } else {
                result = VerifiedTarget.reidentify(ref: ref, from: original.0, in: now.0, originalScope: original.1,
                                                   currentScope: now.1, fullNames: true, surface: layer)
            }
            if case .failure(let refusal) = result { return refusal }
            return nil
        }
        return .init(before: { [self] in
            switch evidence(rows: isRow, in: context) {
            case .failure(let refusal): return refusal
            case .success(let found):
                original = found
                return check(found, frame: nil)
            }
        }, after: { [self] in
            let answered = Date().timeIntervalSince1970
            guard case .success(let found) = evidence(rows: isRow, in: context) else { return .incompleteScan }
            guard let pictured else { return check(found, frame: nil) }
            guard let picture = try? await pictured.frame(since: answered), pictured.isCurrent(picture) else { return .staleFrame }
            return check(found, frame: VisualFrameBinding(picture, layoutRevision: pictured.currentLayoutRevision))
        })
    }

    /// Selects one row of a native list by replacing the selection. It never opens it.
    private func selectRow(_ action: DesktopAction, row: AXUIElement, snapshot: AXElementSnapshot,
                           in context: GeneralContext) async -> DesktopResult {
        guard generalActions, context.mode == .drive else { return .refused(pointerNeededMessage) }
        guard action.args.value == snapshot.label, let name = fullNames[snapshot.ref], let chain = ancestry[snapshot.ref],
              let list = row.element(kAXParentAttribute),
              [kAXTableRole, kAXOutlineRole].contains(list.string(kAXRoleAttribute)),
              !chain.contains(where: { $0.string(kAXRoleAttribute) == "AXWebArea" }),
              list.accepts(kAXSelectedRowsAttribute) else {
            return .refused("This row cannot be selected. Choose another control.", refresh: true)
        }
        if let focused, focused.editable, path(focused, through: list) != nil {
            return .refused("Finish the name you are editing first.", refresh: true)
        }
        let window = context.window, identity = binding
        func selected() -> [AXUIElement]? { list.read(kAXSelectedRowsAttribute) as? [AXUIElement] }
        guard let before = selected() else { return .refused("The selection is not readable.", refresh: true) }
        guard before != [row] else { return .refused("This is already selected.", refresh: true) }
        // The name checks here and the app's own row policy both apply. The stricter answer wins.
        let decision = AXRowSelection.risk(bundle: context.bundle, row: snapshot, name: name, selected: before.count,
                                           dialog: activeLayer != nil)
            .raised(to: QuietRowSelection.risk(.init(
                bundle: context.bundle, appleSigned: isAppleSigned(context.target, bundle: context.bundle),
                windowClear: windowIsClear(window),
                container: QuietRowSelection.container(bundle: context.bundle, label: list.rawLabel,
                                                       identifier: list.string(kAXIdentifierAttribute)),
                rowName: name, rowEnabled: snapshot.enabled, rowSecure: snapshot.secure, canSetSelection: true,
                sameNameCount: snapshot.sameLabel == nil ? 1 : 2, previouslySelectedCount: before.count,
                isLockedNote: context.bundle == "com.apple.Notes"
                    && ActionRisk.words(snapshot.detail ?? "").contains("locked"))))
        var seen = 0
        return await GeneralAction.perform(action, authority: context.authority, risk: decision, repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: confirmation(action, title: "Select " + ActionConfirmation.quoted(name, limit: .max) + "?",
                                  detail: windowDetail(window), place: snapshot.sameLabel?.place,
                                  mark: AXTreeCrawler.frameAttribute(row), controlName: name, in: context),
            identity: approvalIdentity(snapshot.ref, name: name, in: context),
            current: { [self] in
                guard context.sameFocus(), observationCurrent(identity), !row.sensitive, selected() == before,
                      path(row, through: activeLayer ?? window) == chain, row.string(kAXRoleAttribute) == kAXRowRole,
                      row.bool(kAXEnabledAttribute) != false, currentName(row, role: kAXRowRole) == name,
                      let frame = AXTreeCrawler.frameAttribute(row) else { return false }
                return snapshot.frame == [frame.minX, frame.minY, frame.width, frame.height]
            }, recheck: { decision }, ready: context.stillCurrent,
            grounded: { context.owns(row) && context.owns(list) && context.grounded() },
            precommit: {
                self.coverHold(row, role: snapshot.role, observed: snapshot.frame, kind: action.kind,
                               mode: context.mode, window: window)
            },
            write: {
                AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success
                    ? .delivered : .unknown
            }, effect: { [self] in
                guard selected() == [row], currentName(row, role: kAXRowRole) == name else {
                    seen = 0
                    return selected() == before ? .none : .changed
                }
                seen += 1
                // Some lists put the old selection back a moment later.
                return seen > 1 ? .verified("AX row selected") : .changed
            }, evidence: "Selected the row once.")
    }

    private func controlsMenuCurrent(_ context: GeneralContext, menu: AXUIElement) -> Bool {
        guard context.grounded(), scopeMatches(root: context.root, window: context.window) else { return false }
        let layer = transientLayer(root: context.root, window: context.window)
        return layer.1 == .complete && layer.0 == menu
    }

    private func selectGeneral(_ action: DesktopAction, control: AXUIElement, snapshot: AXElementSnapshot,
                               in context: GeneralContext) async -> DesktopResult {
        guard let choice = action.args.value, let chain = ancestry[snapshot.ref],
              snapshot.role == kAXPopUpButtonRole, control.supports(kAXPressAction) else {
            return .refused("Use an observed pop-up button", refresh: true)
        }
        // An open pop-up menu takes focus, so it stays a foreground action.
        guard context.mode == .drive else { return .refused(pointerNeededMessage) }
        let window = context.window, identity = binding, label = control.rawLabel
        func value() -> String { control.string(kAXValueAttribute) }
        guard value() != choice else { return .refused("This is already selected.", refresh: true) }
        func facts() -> RiskControl { RiskControl(control, chain: chain, window: window, bundle: context.bundle) }
        let seen = facts()
        var named = RiskControl(role: kAXMenuItemRole, label: choice, bundle: context.bundle, surface: .menu)
        named.web = seen.web
        named.isChoice = true
        named.choiceOf = label
        let expected = ActionRisk.press(named)
        func risk() -> ActionRisk {
            gated(GeneralAction.recheck(seen, facts()) {
                let base = generalActions ? ActionRisk.drivePress($0) : .press($0)
                return base.raised(to: expected)
            }, .press, on: seen, chain: chain)
        }
        let approved = risk()
        let ask = confirmation(action, title: "Choose " + ActionConfirmation.quoted(choice, limit: .max) + " for " +
                               ActionConfirmation.quoted(label, limit: .max) + "?", detail: windowDetail(window), in: context)
        var before: AXChangeProbe?
        return await GeneralAction.perform(action, authority: context.authority, risk: approved, repeated: context.repeated,
            pace: actionPace, sleep: paceSleep,
            confirm: ask, identity: approvalIdentity(snapshot.ref, name: label, in: context),
            current: { unchanged(control, snapshot, label: label, chain: chain, identity: identity, in: context) },
            recheck: risk, prepare: { before = AXChangeProbe(root: context.root, target: control) },
            ready: context.stillCurrent, requireVerification: !generalActions,
            grounded: { context.owns(control) && context.grounded() },
            precommit: {
                self.coverHold(control, role: snapshot.role, observed: snapshot.frame, kind: action.kind,
                               mode: context.mode, window: window)
            },
            write: { [self] in
                @MainActor func close(_ menu: AXUIElement, _ reason: String) -> GeneralAction.Delivery {
                    guard !Task.isCancelled, controlsMenuCurrent(context, menu: menu),
                          let permit = action.permit, permit.expiresAt > Date().timeIntervalSince1970,
                          context.authority.commitWrite() else { return .unknown }
                    return AXUIElementPerformAction(menu, kAXCancelAction as CFString) == .success ? .abandoned(reason) : .unknown
                }
                /// Opens the menu and reads the real item. Nothing is chosen yet.
                @MainActor func open() async -> (menu: AXUIElement, option: AXUIElement?, risk: ActionRisk)? {
                    _ = control.pressOnce()
                    var menu: AXUIElement?
                    let deadline = ContinuousClock.now + .milliseconds(600)
                    while !Task.isCancelled, .now < deadline {
                        menu = AXPresentationControls.child(control, role: kAXMenuRole)
                        if menu != nil { break }
                        try? await Task.sleep(for: .milliseconds(30))
                    }
                    guard let menu else { return nil }
                    guard let item = readOption(menu) else { return (menu, nil, .run) }
                    return (menu, item.option, item.risk)
                }
                @MainActor func readOption(_ menu: AXUIElement) -> (option: AXUIElement, risk: ActionRisk)? {
                    guard let option = AXPresentationControls.child(menu, role: kAXMenuItemRole, title: choice),
                          option.bool(kAXEnabledAttribute) == true, !option.sensitive, option.supports(kAXPressAction),
                          AXPresentationControls.child(option, role: kAXMenuRole) == nil else { return nil }
                    var facts = RiskControl(option, chain: [option, menu, control], window: window, bundle: context.bundle)
                    facts.surface = .menu
                    facts.isChoice = true
                    return (option, generalActions ? .drivePress(facts) : .press(facts))
                }
                guard var found = await open() else { return .unknown }
                var askedAgain = false
                if found.option != nil, GeneralAction.needsChoiceReview(found.risk, expected: expected, approved: approved) {
                    // The item says something its name did not. That is a new question.
                    guard case .ask(let reason) = found.risk, let ask else {
                        return close(found.menu, "Opened and closed the menu. Canopy cannot make this choice.")
                    }
                    let closed = close(found.menu, "Opened and closed the menu. You did not approve the choice.")
                    guard case .abandoned = closed, await ask(reason) else { return closed }
                    guard !Task.isCancelled, context.target.isActive, observationCurrent(identity),
                          context.stillCurrent(), context.grounded(), GeneralAction.same(seen, facts()),
                          unchanged(control, snapshot, label: label, chain: chain, identity: identity, in: context)
                    else {
                        return .abandoned("Opened and closed the menu. The window changed before the choice.")
                    }
                    // The menu is closed. This approval is another await before the popup is pressed again.
                    if let refusal = coverHold(
                        control, role: snapshot.role, observed: snapshot.frame, kind: action.kind,
                        mode: context.mode, window: window
                    ) {
                        return .abandoned("Opened and closed the menu. " + refusal.message)
                    }
                    guard let permit = action.permit,
                          permit.expiresAt > Date().timeIntervalSince1970, context.authority.commitWrite() else {
                        return .abandoned("Opened and closed the menu. The window changed before the choice.")
                    }
                    let agreed = found.risk
                    guard let again = await open() else { return .unknown }
                    guard again.risk == agreed else { return close(again.menu, "Opened and closed the menu. The choice changed.") }
                    (found, askedAgain) = (again, true)
                }
                guard let option = found.option else {
                    return close(found.menu, "Opened and closed the menu. That choice is not in it.")
                }
                guard controlsMenuCurrent(context, menu: found.menu),
                      AXPresentationControls.child(control, role: kAXMenuRole) == found.menu,
                      let fresh = readOption(found.menu), fresh.option == option, fresh.risk == found.risk,
                      context.target.isActive, control.element(kAXWindowAttribute) == window, control.rawLabel == label,
                      observationCurrent(identity), !Task.isCancelled,
                      context.grounded(),
                      let permit = action.permit, permit.expiresAt > Date().timeIntervalSince1970,
                      context.authority.commitWrite() else {
                    return close(found.menu, "Opened and closed the menu. The choice needs another look.")
                }
                let delivery = option.pressOnce()
                // After the second question only the matching selection counts as proof.
                return askedAgain ? .unknown : delivery
            }, effect: {
                if value() == choice { return .verified("AX dropdown selection matched") }
                return before.map { AXChangeProbe(root: context.root, target: control).differs(from: $0) } == true
                    ? .changed : .none
            }, evidence: "Chose the menu item once.")
    }

    private func isObservedEditor(_ field: AXUIElement) -> Bool {
        handles.contains { ref, element in
            element == field && snapshots[ref]?.focused == true && snapshots[ref]?.ambiguous != true
        }
    }

    static func inserting(_ text: String, into value: String, selection: NSRange) -> String? {
        guard let range = AXPresentationPolicy.editorRange(selection, in: value) else { return nil }
        return value.replacingCharacters(in: range, with: text)
    }

    private func verify(_ evidence: String, check: () -> Bool) async -> DesktopResult {
        let deadline = ContinuousClock.now + .milliseconds(600)
        while !Task.isCancelled, .now < deadline {
            if check(), .now < deadline { return .success(evidence) }
            try? await Task.sleep(until: min(deadline, .now + .milliseconds(50)), clock: .continuous)
        }
        return .failure("Effect could not be verified")
    }
}

extension AXUIElement {
    func read(_ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &value) == .success else { return nil }
        return value
    }

    func element(_ key: String) -> AXUIElement? {
        guard let value = read(key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    var documentReference: String {
        let value = read(kAXDocumentAttribute)
        return (value as? URL)?.absoluteString ?? (value as? String) ?? ""
    }

    func string(_ key: String) -> String { read(key) as? String ?? "" }
    func bool(_ key: String) -> Bool? { (read(key) as? NSNumber)?.boolValue }

    var binaryState: Int? {
        guard let n = read(kAXValueAttribute) as? NSNumber, n.doubleValue == 0 || n.doubleValue == 1 else { return nil }
        return n.intValue
    }

    var rawLabel: String {
        let title = string(kAXTitleAttribute)
        return title.isEmpty ? string(kAXDescriptionAttribute) : title
    }

    var editable: Bool {
        [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(string(kAXRoleAttribute))
            && !sensitive && bool(kAXEnabledAttribute) != false
    }

    var sensitive: Bool {
        AXTreeCrawler.isSecureField(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute),
                                    title: string(kAXTitleAttribute), descriptionText: string(kAXDescriptionAttribute))
    }

    var selectedRange: NSRange? {
        guard let value = read(kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func set(_ key: String, _ value: CFTypeRef, authority: LiveExecutionAuthority) -> Bool {
        authority.commitWrite() && AXUIElementSetAttributeValue(self, key as CFString, value) == .success
    }
}

/// Stop issuing Accessibility calls once the traversal budget runs out.
/// Callers discard the whole result, including any partially read names.
struct AXReadBudget {
    let deadline: ContinuousClock.Instant?
    var available: Bool { deadline.map { .now < $0 && !Task.isCancelled } ?? true }

    func motionRead<Node, Value>(of node: Node, now: () -> ContinuousClock.Instant = { .now },
                            configure: (Node, Float) -> Bool, read: (Node) -> Value?) -> Value? {
        // AX timeouts are per handle. A child or freshly returned ancestor may never
        // have had its role read. Never pass zero (the default timeout) on expiry.
        guard let deadline, !Task.isCancelled else { return nil }
        let remaining = min(now().duration(to: deadline), .milliseconds(40))
        guard remaining > .zero else { return nil }
        let seconds = Float(Double(remaining.components.attoseconds) / 1e18)
        guard configure(node, seconds), !Task.isCancelled, now() < deadline,
              let result = read(node), !Task.isCancelled, now() < deadline else { return nil }
        return result
    }

    func limiting<Node>(_ reader: AXNodeReader<Node>) -> AXNodeReader<Node> {
        guard deadline != nil else { return reader }
        return .init(text: { available ? reader.text($0, $1) : "" },
                     frame: { available ? reader.frame($0) : nil },
                     parent: { available ? reader.parent($0) : nil },
                     children: { available ? reader.children($0, $1) : ([], .unavailable) },
                     acceptsText: { !available || reader.acceptsText($0) },
                     selected: { available ? reader.selected($0, $1, $2) : nil })
    }
}


private extension Array {
    func firstUnique(where matches: (Element) -> Bool) -> Element? {
        let candidates = filter(matches)
        return candidates.count == 1 ? candidates.first : nil
    }
}
