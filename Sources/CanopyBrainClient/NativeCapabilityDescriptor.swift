import Foundation

/// Typed precondition and postcondition facts for planning and composition.
///
/// Facts are planning predictions contingent on Swift verifying each command
/// against fresh native state. They never grant execution authority, replace
/// live AX/window identity, or authorize retrying a possibly dispatched write.
public enum NativeCapabilityFact: String, Codable, Hashable, CaseIterable, Sendable {
    // Shared core facts aligned with Python `canopy_brain.capability_registry.Fact`.
    case activeApp = "active_app"
    case observedWindow = "observed_window"
    case focusedField = "focused_field"
    case editedText = "edited_text"
    case maximizedWindow = "maximized_window"
    case scrolledWindow = "scrolled_window"
    case verifiedResult = "verified_result"

    // Native macOS facts for real execution pathways beyond the initial 9-op subset.
    case positionedWindow = "positioned_window"
    case minimizedWindow = "minimized_window"
    case controlActivated = "control_activated"
    case menuInvoked = "menu_invoked"
    case shortcutApplied = "shortcut_applied"
    case selectionChanged = "selection_changed"
    case sliderAdjusted = "slider_adjusted"
    case scopedImage = "scoped_image"
    case lessonReview = "lesson_review"
    case textSharing = "text_sharing"
    case mailPrepared = "mail_prepared"
    case everydayCompleted = "everyday_completed"
    case mailStateUpdated = "mail_state_updated"
    case manipulationApplied = "manipulation_applied"
    case canvasUpdated = "canvas_updated"
    case crossAppTransferred = "cross_app_transferred"
    case externalHandoff = "external_handoff"
}

/// Strictly advisory risk tier carried in capability descriptors for planning.
///
/// Advisory metadata can never grant rights or lower Swift's live native
/// `ActionRisk` decision (`.run` / `.ask` / `.refuse`).
public enum AdvisoryCapabilityRisk: String, Codable, Hashable, CaseIterable, Sendable {
    case readOnly = "read_only"
    case navigation = "navigation"
    case localEdit = "local_edit"
    case approvalRequired = "approval_required"
}

/// Describes how Swift's existing execution pathways enforce native risk at dispatch time.
public enum NativeRiskPolicy: String, Codable, Hashable, CaseIterable, Sendable {
    /// Read-only inspection; posts no desktop input (`DispatchCertainty.notSent`).
    case readOnlyInspection = "read_only_inspection"
    /// Allowlisted application activation checked by `DesktopAppLauncher` and `OpenGoalReview`.
    case allowlistedAppActivation = "allowlisted_app_activation"
    /// Native AX/window preconditions enforced directly before any write (`WindowPlacement`, `NewDocumentAction`, `AXDesktopEffect`).
    case nativePreconditionChecked = "native_precondition_checked"
    /// Classified live from macOS AX/window facts (`ActionRisk`, `GeneralAction`, `MenuPath`, `QuietFocus`).
    case liveAXPolicy = "live_ax_policy"
    /// Always requires explicit native confirmation before input (`MailWorkflow`, `EverydayAccessibility`, `ManipulationDispatch`, `ReviewedGesture`, `pixel_click`).
    case alwaysConfirmNative = "always_confirm_native"
}

/// Typed input parameter kinds matching Python wire arguments and Swift constraints.
public enum CapabilityParameterType: String, Codable, Hashable, CaseIterable, Sendable {
    // Shared core types aligned with Python `canopy_brain.capability_registry.Parameter`.
    case app = "app"
    case text = "text"
    case elementRef = "element_ref"
    case int = "int"

    // Native macOS parameter types enforced by existing Swift validators.
    case sliderPercent = "slider_percent"
    case windowPosition = "window_position"
    case url = "url"
    case folderPath = "folder_path"
    case keys = "keys"
    case operation = "operation"
    case displaySelector = "display_selector"
    case modifiers = "modifiers"
    case button = "button"
    case points = "points"
    case coordinateSpace = "coordinate_space"
    case commandID = "cmd_id"
}

/// 1:1 mapping to existing `ActionRisk.Route` execution pathways inside `DesktopActionExecutor`.
/// No new executor exists; every descriptor points to an existing Swift pathway.
public enum CapabilityExecutionPathway: String, Codable, Hashable, CaseIterable, Sendable {
    case activate
    case inspection
    case newDocument = "new_document"
    case window
    case navigation
    case button
    case menu
    case shortcut
    case choice
    case slider
    case text
    case pixel
    case reviewedGesture = "reviewed_gesture"
    case visual
    case everyday
    case mail
    case manipulation

    /// Verifies 1:1 correspondence with `ActionRisk.Route` without modifying `ActionRisk.swift`.
    func matches(_ route: ActionRisk.Route) -> Bool {
        switch (self, route) {
        case (.activate, .activate),
             (.inspection, .inspection),
             (.newDocument, .newDocument),
             (.window, .window),
             (.navigation, .navigation),
             (.button, .button),
             (.menu, .menu),
             (.shortcut, .shortcut),
             (.choice, .choice),
             (.slider, .slider),
             (.text, .text),
             (.pixel, .pixel),
             (.reviewedGesture, .reviewedGesture),
             (.visual, .visual),
             (.everyday, .everyday),
             (.mail, .mail),
             (.manipulation, .manipulation):
            return true
        default:
            return false
        }
    }
}

/// High-level recovery contract advertised in the wire descriptor.
/// Concrete post-execution behavior is always governed by `DispatchCertainty`.
public enum CapabilityRecoveryStrategy: String, Codable, Hashable, CaseIterable, Sendable {
    case reobserve = "reobserve"
    case reobserveNoRetry = "reobserve_no_retry"
    case undoIfRecorded = "undo_if_recorded"
    case stopAndReview = "stop_and_review"
}

/// Deterministic post-outcome directive derived solely from `DispatchCertainty`
/// (O1 decision: `DispatchCertainty` only, no additional journal).
public enum CapabilityRecoveryDirective: String, Equatable, Sendable {
    /// Action verified (`observed_effect`) or completed read-only inspection.
    case none
    /// Proven unsent (`not_sent`) and retryable after fresh observation.
    case reobserve
    /// Proven unsent (`not_sent`) and refused/declined; replan or stop. Alternatives
    /// are only candidates for a new plan, never automatic substitutions.
    case replan
    /// Accepted by the app (`dispatched`) without goal verification; observe before continuing, never retry blindly.
    case reobserveWithoutRetry = "reobserve_without_retry"
    /// Write may have occurred (`possibly_sent`); freeze affected work and require human review.
    case stopAndReview = "stop_and_review"
}

/// Exact 9-key JSON projection coordinated with Python `canopy_brain.capability_registry.Descriptor`.
///
/// Note on wire mapping: parameter key `"element_ref"` in planning descriptors maps to
/// top-level `"element"` on `DesktopAction` wire envelopes.
public struct CapabilityWireDescriptor: Codable, Equatable, Sendable {
    public let capability: String
    public let parameters: [String: String]
    public let requires: [String]
    public let produces: [String]
    public let verification: String
    public let risk: String
    public let undoSupported: Bool
    public let recovery: String
    public let alternatives: [String]

    enum CodingKeys: String, CodingKey {
        case capability, parameters, requires, produces, verification, risk, recovery, alternatives
        case undoSupported = "undo_supported"
    }

    public init(
        capability: String,
        parameters: [String: String],
        requires: [String],
        produces: [String],
        verification: String,
        risk: String,
        undoSupported: Bool,
        recovery: String,
        alternatives: [String]
    ) {
        self.capability = capability
        self.parameters = parameters
        self.requires = requires
        self.produces = produces
        self.verification = verification
        self.risk = risk
        self.undoSupported = undoSupported
        self.recovery = recovery
        self.alternatives = alternatives
    }
}

/// Native Swift capability descriptor grounded truthfully in an existing
/// `DesktopActionExecutor` / `ActionRisk.route` execution pathway.
public struct NativeCapabilityDescriptor: Equatable, Sendable, Identifiable {
    public var id: String { capability }

    /// Exact `CommandKind.value` string.
    public let capability: String
    /// Existing Swift execution pathway (`ActionRisk.Route`) that dispatches this capability.
    public let pathway: CapabilityExecutionPathway
    /// Required typed parameters (keyed by canonical parameter name).
    public let parameters: [String: CapabilityParameterType]
    /// Optional or sub-operation-dependent typed parameters.
    public let optionalParameters: [String: CapabilityParameterType]
    /// Precondition facts expected prior to dispatch.
    public let requires: [NativeCapabilityFact]
    /// Conditional postcondition facts produced only if Swift verifies the step.
    public let produces: [NativeCapabilityFact]
    /// Concise name of the real Swift verification check.
    public let verification: String
    /// Expected `DispatchCertainty` on normal success (`.observedEffect`, `.notSent`, or `.dispatched`).
    public let verificationCertainty: DispatchCertainty
    /// Strictly advisory planning risk; Swift always recomputes `ActionRisk` from live native facts.
    public let advisoryRisk: AdvisoryCapabilityRisk
    /// Real native enforcement policy used by Swift at dispatch time.
    public let nativeRiskPolicy: NativeRiskPolicy
    /// True only when an existing native inverse/undo pathway exists (e.g., `WindowHistory` for window placement).
    public let undoSupported: Bool
    /// Name of the real native undo pathway when `undoSupported == true`.
    public let undoMechanism: String?
    /// Advertised recovery contract for planning.
    public let recovery: CapabilityRecoveryStrategy
    /// Alternative capability IDs for replanning only; never automatic substitution after failure/uncertainty.
    public let alternatives: [String]
    /// Execution modes accepted by Swift for this pathway.
    public let allowedModes: Set<BrainExecutionMode>
    /// Whether `generalActions` must be enabled (unless `allowsReviewedEditLease` applies).
    public let requiresGeneralActions: Bool
    /// Whether a reviewed `EditLease` can authorize this pathway when `generalActions == false`.
    public let allowsReviewedEditLease: Bool
    /// Whether user text-sharing (`readsText` + `ReadContentGate`) is required.
    public let requiresTextSharing: Bool
    /// Whether Swift requires an Apple-signed process for this pathway.
    public let requiresAppleSigned: Bool
    /// Restricted bundle IDs when the pathway is app-specific (`nil` = any non-protected bundle).
    public let allowedBundles: Set<String>?
    /// Whether this capability mutates window/control state such that prior element refs become stale.
    public let invalidatesElementReferences: Bool

    public init(
        capability: String,
        pathway: CapabilityExecutionPathway,
        parameters: [String: CapabilityParameterType],
        optionalParameters: [String: CapabilityParameterType] = [:],
        requires: [NativeCapabilityFact],
        produces: [NativeCapabilityFact],
        verification: String,
        verificationCertainty: DispatchCertainty,
        advisoryRisk: AdvisoryCapabilityRisk,
        nativeRiskPolicy: NativeRiskPolicy,
        undoSupported: Bool,
        undoMechanism: String? = nil,
        recovery: CapabilityRecoveryStrategy,
        alternatives: [String] = [],
        allowedModes: Set<BrainExecutionMode>,
        requiresGeneralActions: Bool = false,
        allowsReviewedEditLease: Bool = false,
        requiresTextSharing: Bool = false,
        requiresAppleSigned: Bool = false,
        allowedBundles: Set<String>? = nil,
        invalidatesElementReferences: Bool = true
    ) {
        self.capability = capability
        self.pathway = pathway
        self.parameters = parameters
        self.optionalParameters = optionalParameters
        self.requires = requires
        self.produces = produces
        self.verification = verification
        self.verificationCertainty = verificationCertainty
        self.advisoryRisk = advisoryRisk
        self.nativeRiskPolicy = nativeRiskPolicy
        self.undoSupported = undoSupported
        self.undoMechanism = undoMechanism
        self.recovery = recovery
        self.alternatives = alternatives
        self.allowedModes = allowedModes
        self.requiresGeneralActions = requiresGeneralActions
        self.allowsReviewedEditLease = allowsReviewedEditLease
        self.requiresTextSharing = requiresTextSharing
        self.requiresAppleSigned = requiresAppleSigned
        self.allowedBundles = allowedBundles
        self.invalidatesElementReferences = invalidatesElementReferences
    }

    /// Exact 9-key wire descriptor aligned with Python `canopy_brain.capability_registry`.
    public var wireDescriptor: CapabilityWireDescriptor {
        CapabilityWireDescriptor(
            capability: capability,
            parameters: parameters.mapValues(\.rawValue),
            requires: requires.map(\.rawValue),
            produces: produces.map(\.rawValue),
            verification: verification,
            risk: advisoryRisk.rawValue,
            undoSupported: undoSupported,
            recovery: recovery.rawValue,
            alternatives: alternatives
        )
    }

    /// Maps an observed `DispatchCertainty` (with no extra journal) to a safe recovery directive.
    /// Pass `verified: result.verified` and `expectedCertainty: step.expectedVerificationCertainty`
    /// so completed read-only inspections (`inspect`, `verify`, Mail `read`/`search`, returning
    /// `DesktopResult.inspection`: `ok: true, verified: true, retryable: false, dispatchCertainty: .notSent`)
    /// return `.none`, while write steps and refusals never do.
    public func recoveryDirective(
        for certainty: DispatchCertainty,
        retryable: Bool = false,
        verified: Bool = false,
        expectedCertainty: DispatchCertainty? = nil
    ) -> CapabilityRecoveryDirective {
        let expected = expectedCertainty ?? verificationCertainty
        switch certainty {
        case .observedEffect:
            return .none
        case .notSent:
            if verified && expected == .notSent {
                return .none
            }
            return retryable ? .reobserve : .replan
        case .dispatched:
            return .reobserveWithoutRetry
        case .possiblySent:
            return .stopAndReview
        }
    }

    /// True if `bundle` is permitted by this descriptor (and never a protected macOS bundle).
    public func allowsBundle(_ bundle: String) -> Bool {
        guard !bundle.isEmpty, !ActionRisk.protected(bundle) else { return false }
        guard let allowedBundles else { return true }
        return allowedBundles.contains(where: { $0.caseInsensitiveCompare(bundle) == .orderedSame })
    }
}

/// Enforces the O1/Section 3 invariant that advisory descriptor metadata can never
/// weaken Swift's live native `ActionRisk` decision.
enum NativeRiskAuthority {
    static func enforce(
        advisory: AdvisoryCapabilityRisk,
        native: ActionRisk
    ) -> ActionRisk {
        switch advisory {
        case .approvalRequired:
            return native.raised(to: .ask("This native capability always requires confirmation."))
        case .readOnly, .navigation, .localEdit:
            // Advisory planning labels can never lower `.ask` or `.refuse` to `.run`.
            return native
        }
    }
}
