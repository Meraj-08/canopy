import Foundation

/// Typed parameter value for offline capability plan steps decoded from JSON.
public enum CapabilityValue: Equatable, Hashable, Sendable, Codable {
    case string(String)
    case int(Int)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Reject booleans explicitly before Int so JSON `true`/`false` never coerces to 1/0.
        if (try? container.decode(Bool.self)) != nil {
            throw DecodingError.typeMismatch(
                CapabilityValue.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Boolean values are not valid capability parameters.")
            )
        }
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.typeMismatch(
                CapabilityValue.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected String or Int capability parameter.")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }
}

/// One step in a Python-authored capability plan, joined to Swift execution via `cmd_id`.
/// Matches A2's step contract `{cmd_id, capability, parameters, depends_on}`.
public struct CapabilityPlanStep: Codable, Equatable, Sendable {
    public let cmdID: String
    public let capability: String
    public let parameters: [String: CapabilityValue]
    public let dependsOn: [String]

    enum CodingKeys: String, CodingKey {
        case cmdID = "cmd_id"
        case capability
        case parameters
        case dependsOn = "depends_on"
    }

    public init(
        cmdID: String,
        capability: String,
        parameters: [String: CapabilityValue] = [:],
        dependsOn: [String] = []
    ) {
        self.cmdID = cmdID
        self.capability = capability
        self.parameters = parameters
        self.dependsOn = dependsOn
    }
}

/// Offline session snapshot for validating capability availability and composition.
/// Contains no live handles, credentials, or OS probes.
public struct CapabilityCompositionContext: Equatable, Sendable {
    public let mode: BrainExecutionMode
    public let generalActions: Bool
    public let reviewedEditLease: Bool
    public let initialFacts: Set<NativeCapabilityFact>
    /// Optional already-active app (canonical allowlist name or bundle ID).
    public let initialApp: String?
    /// Allowlisted app name -> bundle ID map (defaults to `OpenGoalReview.applications`).
    public let allowlistedApps: [String: String]

    public init(
        mode: BrainExecutionMode = .drive,
        generalActions: Bool = true,
        reviewedEditLease: Bool = false,
        initialFacts: Set<NativeCapabilityFact> = [],
        initialApp: String? = nil,
        allowlistedApps: [String: String]? = nil
    ) {
        self.mode = mode
        self.generalActions = generalActions
        self.reviewedEditLease = reviewedEditLease
        self.initialFacts = initialFacts
        self.initialApp = initialApp
        self.allowlistedApps = allowlistedApps ?? OpenGoalReview.applications
    }
}

/// Structured rejection reasons for unavailable capabilities, unmet prerequisites,
/// invalid parameters, or unsafe/stale cross-app compositions.
public enum CapabilityValidationError: Error, Equatable, Sendable {
    case emptyPlan
    case planTooLong(Int)
    case invalidCommandID(String)
    case duplicateCommandID(String)
    case invalidDependency(cmdID: String, dependency: String)
    case unsupportedCapability(cmdID: String, capability: String)
    case modeNotAllowed(cmdID: String, capability: String, mode: BrainExecutionMode)
    case requiresGeneralActions(cmdID: String, capability: String)
    case missingPrerequisite(cmdID: String, capability: String, fact: NativeCapabilityFact)
    case missingDependencyLink(cmdID: String, capability: String, fact: NativeCapabilityFact, producer: String)
    case missingMutationOrdering(cmdID: String, capability: String, lastMutation: String)
    case unsupportedApp(cmdID: String, app: String)
    case protectedApp(cmdID: String, bundle: String)
    case appConstraintViolation(cmdID: String, capability: String, activeBundle: String?, detail: String)
    case missingParameter(cmdID: String, capability: String, parameter: String)
    case unexpectedParameter(cmdID: String, capability: String, parameter: String)
    case invalidParameter(cmdID: String, capability: String, parameter: String, reason: String)
    case malformedPlanJSON(String)
}

/// Verified planning projection for one step in a validated composition.
public struct ValidatedCapabilityStep: Equatable, Sendable {
    public let cmdID: String
    public let descriptor: NativeCapabilityDescriptor
    public let resolvedBundle: String?
    public let expectedVerificationCertainty: DispatchCertainty
}

/// Inventory of every real native Mac operation routed by `ActionRisk.route` and
/// executed by `DesktopActionExecutor`. Contains no executor and dispatches no input.
public enum NativeCapabilityRegistry {
    public static let all: [NativeCapabilityDescriptor] = [
        // MARK: - App activation & inspection
        NativeCapabilityDescriptor(
            capability: "open",
            pathway: .activate,
            parameters: ["target": .app],
            requires: [],
            produces: [.activeApp],
            verification: "frontmost_app",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .allowlistedAppActivation,
            undoSupported: false,
            recovery: .reobserve,
            alternatives: ["display_focus"],
            allowedModes: [.drive],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "inspect",
            pathway: .inspection,
            parameters: ["app": .app],
            requires: [.activeApp],
            produces: [.observedWindow],
            verification: "target_window",
            verificationCertainty: .notSent,
            advisoryRisk: .readOnly,
            nativeRiskPolicy: .readOnlyInspection,
            undoSupported: false,
            recovery: .reobserve,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "verify",
            pathway: .inspection,
            parameters: ["expect": .text],
            requires: [.activeApp],
            produces: [.verifiedResult],
            verification: "bundle_or_unique_label",
            verificationCertainty: .notSent,
            advisoryRisk: .readOnly,
            nativeRiskPolicy: .readOnlyInspection,
            undoSupported: false,
            recovery: .reobserve,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: false
        ),

        // MARK: - Window & document management
        NativeCapabilityDescriptor(
            capability: "new_document",
            pathway: .newDocument,
            parameters: [:],
            requires: [.activeApp],
            produces: [.observedWindow, .focusedField],
            verification: "blank_document",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .nativePreconditionChecked,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            allowedBundles: ["com.apple.TextEdit"],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "move_window",
            pathway: .window,
            parameters: ["app": .app, "position": .windowPosition],
            optionalParameters: ["value": .commandID],
            requires: [.activeApp, .observedWindow],
            produces: [.positionedWindow],
            verification: "window_frame",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .nativePreconditionChecked,
            undoSupported: true,
            undoMechanism: "window_history_move_undo",
            recovery: .undoIfRecorded,
            alternatives: ["maximize"],
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "maximize",
            pathway: .window,
            parameters: ["target": .app],
            requires: [.activeApp, .observedWindow],
            produces: [.maximizedWindow],
            verification: "window_frame",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .nativePreconditionChecked,
            undoSupported: true,
            undoMechanism: "window_history_move_undo",
            recovery: .undoIfRecorded,
            alternatives: ["move_window"],
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "minimize",
            pathway: .window,
            parameters: ["target": .app],
            requires: [.activeApp, .observedWindow],
            produces: [.minimizedWindow],
            verification: "ax_minimized",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .nativePreconditionChecked,
            undoSupported: false,
            recovery: .reobserve,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),

        // MARK: - Navigation & semantic Accessibility controls
        NativeCapabilityDescriptor(
            capability: "focus",
            pathway: .navigation,
            parameters: ["element_ref": .elementRef],
            requires: [.observedWindow],
            produces: [.observedWindow, .focusedField],
            verification: "focused_element",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .reobserve,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: false
        ),
        NativeCapabilityDescriptor(
            capability: "scroll",
            pathway: .navigation,
            parameters: ["x": .int, "y": .int, "dx": .int, "dy": .int],
            optionalParameters: ["element_ref": .elementRef],
            requires: [.observedWindow],
            produces: [.scrolledWindow],
            verification: "scroll_position",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .nativePreconditionChecked,
            undoSupported: false,
            recovery: .reobserve,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "ax_press",
            pathway: .button,
            parameters: ["element_ref": .elementRef],
            requires: [.observedWindow],
            produces: [.controlActivated],
            verification: "control_effect_or_dispatch",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            alternatives: ["click"],
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "click",
            pathway: .button,
            parameters: ["element_ref": .elementRef],
            optionalParameters: ["button": .button, "count": .int, "modifiers": .modifiers],
            requires: [.observedWindow],
            produces: [.controlActivated],
            verification: "control_effect_or_dispatch",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            alternatives: ["ax_press"],
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "menu",
            pathway: .menu,
            parameters: ["target": .text, "value": .text],
            requires: [.observedWindow],
            produces: [.menuInvoked],
            verification: "menu_effect_or_dispatch",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "press",
            pathway: .shortcut,
            parameters: ["keys": .keys],
            optionalParameters: ["element_ref": .elementRef],
            requires: [.observedWindow],
            produces: [.shortcutApplied],
            verification: "shortcut_effect_or_dispatch",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "select",
            pathway: .choice,
            parameters: ["element_ref": .elementRef, "value": .text],
            requires: [.observedWindow],
            produces: [.selectionChanged],
            verification: "selection_matches",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "drag",
            pathway: .slider,
            parameters: ["element_ref": .elementRef, "value": .sliderPercent],
            requires: [.observedWindow],
            produces: [.sliderAdjusted],
            verification: "slider_value_matches",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .reobserve,
            allowedModes: [.drive, .background],
            invalidatesElementReferences: true
        ),

        // MARK: - Text editing (general mode or reviewed EditLease)
        NativeCapabilityDescriptor(
            capability: "type",
            pathway: .text,
            parameters: ["text": .text],
            optionalParameters: ["expect": .text],
            requires: [.observedWindow, .focusedField],
            produces: [.editedText],
            verification: "text_changed",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            alternatives: ["ax_set"],
            allowedModes: [.drive, .background],
            requiresGeneralActions: true,
            allowsReviewedEditLease: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "ax_set",
            pathway: .text,
            parameters: ["element_ref": .elementRef, "value": .text],
            optionalParameters: ["expect": .text],
            requires: [.observedWindow],
            produces: [.editedText],
            verification: "value_matches",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            alternatives: ["type"],
            allowedModes: [.drive, .background],
            requiresGeneralActions: true,
            allowsReviewedEditLease: true,
            invalidatesElementReferences: true
        ),

        // MARK: - Visual, reviewed gestures & lessons
        NativeCapabilityDescriptor(
            capability: "pixel_click",
            pathway: .pixel,
            parameters: ["x": .int, "y": .int, "target": .text],
            requires: [.observedWindow, .scopedImage],
            produces: [.controlActivated],
            verification: "pixel_click_dispatched_or_observed",
            verificationCertainty: .dispatched,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            alternatives: ["ax_press", "visual_act"],
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "reviewed_click",
            pathway: .reviewedGesture,
            parameters: ["x": .int, "y": .int, "target": .text, "expect": .text],
            requires: [.observedWindow, .scopedImage],
            produces: [.verifiedResult],
            verification: "ocr_or_ax_expected_effect",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            allowedBundles: ["com.apple.calculator", "com.apple.finder", "com.apple.Preview", "com.apple.TextEdit"],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "reviewed_drag",
            pathway: .reviewedGesture,
            parameters: ["x": .int, "y": .int, "dx": .int, "dy": .int, "target": .text, "expect": .text],
            requires: [.observedWindow, .scopedImage],
            produces: [.verifiedResult],
            verification: "selection_slider_or_file_move_verified",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "visual_click",
            pathway: .visual,
            parameters: ["x": .int, "y": .int, "target": .text, "expect": .text],
            requires: [.observedWindow, .scopedImage],
            produces: [.controlActivated],
            verification: "visual_button_title_changed",
            verificationCertainty: .observedEffect,
            advisoryRisk: .localEdit,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "lesson_press",
            pathway: .visual,
            parameters: ["element_ref": .elementRef, "expect": .text],
            requires: [.observedWindow, .lessonReview],
            produces: [.verifiedResult],
            verification: "lesson_control_or_status_observed",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            invalidatesElementReferences: true
        ),

        // MARK: - Everyday Apple-app and Mail structured pathways
        NativeCapabilityDescriptor(
            capability: "everyday",
            pathway: .everyday,
            parameters: ["operation": .operation],
            optionalParameters: [
                "item": .text,
                "new_name": .text,
                "destination": .text,
                "payload": .text
            ],
            requires: [.observedWindow, .textSharing],
            produces: [.everydayCompleted],
            verification: "everyday_ax_readback",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            requiresGeneralActions: true,
            requiresTextSharing: true,
            requiresAppleSigned: true,
            allowedBundles: ["com.apple.Notes", "com.apple.finder", "com.apple.TextEdit"],
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "mail",
            pathway: .mail,
            parameters: ["operation": .operation, "target": .text, "value": .text, "text": .text],
            optionalParameters: ["count": .int, "expect": .text],
            requires: [.observedWindow, .textSharing],
            produces: [.mailStateUpdated],
            verification: "mail_dual_readback_and_undo_menu",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            requiresGeneralActions: true,
            requiresTextSharing: true,
            requiresAppleSigned: true,
            allowedBundles: ["com.apple.mail"],
            invalidatesElementReferences: true
        ),

        // MARK: - Signed Desktop Manipulation (`ManipulationDispatch.kinds`)
        NativeCapabilityDescriptor(
            capability: "visual_act",
            pathway: .manipulation,
            parameters: ["operation": .operation, "x": .int, "y": .int, "target": .text],
            optionalParameters: [
                "dx": .int,
                "dy": .int,
                "button": .button,
                "count": .int,
                "modifiers": .modifiers,
                "display": .displaySelector,
                "value": .coordinateSpace
            ],
            requires: [.observedWindow, .scopedImage],
            produces: [.manipulationApplied],
            verification: "visual_coordinate_outcome",
            verificationCertainty: .dispatched,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            alternatives: ["ax_press", "pixel_click"],
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "canvas",
            pathway: .manipulation,
            parameters: ["canvas_op": .operation, "x": .int, "y": .int],
            optionalParameters: [
                "dx": .int,
                "dy": .int,
                "points": .points,
                "value": .text,
                "modifiers": .modifiers
            ],
            requires: [.observedWindow, .scopedImage],
            produces: [.canvasUpdated],
            verification: "canvas_pixel_diff_or_zoom",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "cross_drag",
            pathway: .manipulation,
            parameters: [
                "x": .int,
                "y": .int,
                "dx": .int,
                "dy": .int,
                "app": .app,
                "dest_app": .app,
                "expect": .text
            ],
            optionalParameters: [
                "modifiers": .modifiers,
                "display": .displaySelector,
                "dest_display": .displaySelector
            ],
            requires: [.observedWindow],
            produces: [.crossAppTransferred],
            verification: "destination_label_appeared",
            verificationCertainty: .observedEffect,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .stopAndReview,
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "display_focus",
            pathway: .manipulation,
            parameters: ["display": .displaySelector, "app": .app],
            requires: [],
            produces: [.activeApp, .observedWindow],
            verification: "display_window_focused",
            verificationCertainty: .observedEffect,
            advisoryRisk: .navigation,
            nativeRiskPolicy: .liveAXPolicy,
            undoSupported: false,
            recovery: .reobserve,
            alternatives: ["open"],
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "open_url",
            pathway: .manipulation,
            parameters: ["target": .url],
            requires: [],
            produces: [.externalHandoff],
            verification: "os_open_accepted",
            verificationCertainty: .dispatched,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .reobserveNoRetry,
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        ),
        NativeCapabilityDescriptor(
            capability: "open_folder",
            pathway: .manipulation,
            parameters: ["target": .folderPath],
            requires: [],
            produces: [.externalHandoff],
            verification: "os_open_accepted",
            verificationCertainty: .dispatched,
            advisoryRisk: .approvalRequired,
            nativeRiskPolicy: .alwaysConfirmNative,
            undoSupported: false,
            recovery: .reobserveNoRetry,
            allowedModes: [.drive],
            requiresGeneralActions: true,
            invalidatesElementReferences: true
        )
    ]

    private static let byCapability: [String: NativeCapabilityDescriptor] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.capability, $0) }
    )

    public static func descriptor(for capability: String) -> NativeCapabilityDescriptor? {
        byCapability[capability]
    }

    /// Discovers real native capabilities matching the supplied planning filters.
    public static func discover(
        available: Set<NativeCapabilityFact>? = nil,
        produces: NativeCapabilityFact? = nil,
        advisoryRisk: AdvisoryCapabilityRisk? = nil,
        mode: BrainExecutionMode? = nil,
        generalActions: Bool? = nil,
        reviewedEditLease: Bool = false,
        bundle: String? = nil
    ) -> [NativeCapabilityDescriptor] {
        all.filter { descriptor in
            if let available, !available.isSuperset(of: descriptor.requires) {
                return false
            }
            if let produces, !descriptor.produces.contains(produces) {
                return false
            }
            if let advisoryRisk, descriptor.advisoryRisk != advisoryRisk {
                return false
            }
            if let mode, !descriptor.allowedModes.contains(mode) {
                return false
            }
            if let generalActions {
                // DesktopActionExecutor.dispatch:2473 refuses general sessions outside Drive mode.
                if generalActions, let mode, mode != .drive {
                    return false
                }
                if !generalActions, descriptor.requiresGeneralActions {
                    guard descriptor.allowsReviewedEditLease && reviewedEditLease else { return false }
                }
            }
            if let bundle, !descriptor.allowsBundle(bundle) {
                return false
            }
            return true
        }
    }

    /// Exports the deterministic A2-aligned 9-key wire catalog JSON.
    public static func wireCatalogJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(all.map(\.wireDescriptor))
    }
}

/// Pure offline validator for native capability parameters and multi-step cross-app plans.
/// Performs zero I/O, opens no apps, and grants no execution authority.
public enum NativeCapabilityValidator {
    public static let maxPlanSteps = 128

    private static let commandIDAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.:-"
    )

    private static let everydayRequiredFields: [String: [String]] = [
        "heading_size": [],
        "italic": [],
        "underline": [],
        "replace_selection": ["item", "payload"],
        "new_note": [],
        "open": ["item"],
        "append": ["payload"],
        "insert": ["payload"],
        "heading": [],
        "bold": [],
        "checklist": [],
        "tick": ["item"],
        "select": ["item"],
        "rename": ["item", "new_name"],
        "new_folder": ["new_name"],
        "move_other": ["item"],
        "copy_other": ["item"],
        "move": ["item", "destination"],
        "copy": ["item", "destination"],
        "trash": ["item"]
    ]

    private static let everydayTextEditOps: Set<String> = [
        "heading_size", "italic", "underline", "replace_selection"
    ]
    private static let everydayFinderOps: Set<String> = [
        "select", "rename", "new_folder", "move", "copy", "move_other", "copy_other", "trash"
    ]
    private static let mailOperations: Set<String> = [
        "read", "search", "prepare", "archive", "category", "smart", "favorite"
    ]
    private static let visualActOperations: Set<String> = [
        "click", "double", "triple", "right", "middle", "move", "drag", "scroll"
    ]
    private static let canvasOperations: Set<String> = [
        "draw", "handwriting", "pan", "zoom", "resize", "marquee"
    ]
    private static let coordinateSpaces: Set<String> = [
        "ax", "display_local", "normalized", "backing_pixel"
    ]
    private static let canvasPanModes: Set<String> = ["space", "middle", "scroll"]
    private static let zoomModifiers: Set<String> = ["cmd", "ctrl", "alt"]
    private static let packageExtensions: Set<String> = [
        "app", "bundle", "pkg", "framework", "kext", "xcodeproj", "xcworkspace", "photoslibrary"
    ]

    public static func isValidCommandID(_ id: String) -> Bool {
        guard (1...128).contains(id.utf8.count) else { return false }
        return id.unicodeScalars.allSatisfy(commandIDAllowed.contains)
    }

    public static func resolveBundle(
        for appNameOrBundle: String,
        allowlistedApps: [String: String]? = nil
    ) -> String? {
        let apps = allowlistedApps ?? OpenGoalReview.applications
        let trimmed = appNameOrBundle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if let bundle = apps[lower] {
            return bundle
        }
        return apps.values.first { $0.lowercased() == lower }
    }

    /// Validates parameter names, types, and native invariants for one capability step.
    public static func validateParameters(
        capability: String,
        parameters: [String: CapabilityValue],
        cmdID: String = "step",
        allowlistedApps: [String: String]? = nil
    ) -> Result<NativeCapabilityDescriptor, CapabilityValidationError> {
        let apps = allowlistedApps ?? OpenGoalReview.applications
        guard let descriptor = NativeCapabilityRegistry.descriptor(for: capability) else {
            return .failure(.unsupportedCapability(cmdID: cmdID, capability: capability))
        }

        // Check required parameters exist and no unknown parameters are passed.
        for key in descriptor.parameters.keys.sorted() where parameters[key] == nil {
            return .failure(.missingParameter(cmdID: cmdID, capability: capability, parameter: key))
        }
        for key in parameters.keys.sorted()
            where descriptor.parameters[key] == nil && descriptor.optionalParameters[key] == nil {
            return .failure(.unexpectedParameter(cmdID: cmdID, capability: capability, parameter: key))
        }

        // Validate every supplied parameter against its typed contract.
        for key in parameters.keys.sorted() {
            guard let value = parameters[key],
                  let expectedType = descriptor.parameters[key] ?? descriptor.optionalParameters[key] else {
                continue
            }
            if let error = validateSingleParameter(
                key: key,
                value: value,
                type: expectedType,
                cmdID: cmdID,
                capability: capability,
                allowlistedApps: apps
            ) {
                return .failure(error)
            }
        }

        // Enforce real Swift cross-field constraints matching existing execution pathways.
        if let error = validateCapabilityConstraints(
            descriptor: descriptor,
            parameters: parameters,
            cmdID: cmdID,
            allowlistedApps: apps
        ) {
            return .failure(error)
        }

        return .success(descriptor)
    }

    /// Decodes an A2-format JSON plan array (`[{cmd_id, capability, parameters, depends_on}]`)
    /// and validates every step, prerequisite, dependency link, and cross-app transition.
    public static func decodeAndValidatePlan(
        json: Data,
        context: CapabilityCompositionContext = .init()
    ) -> Result<[ValidatedCapabilityStep], CapabilityValidationError> {
        let steps: [CapabilityPlanStep]
        do {
            steps = try JSONDecoder().decode([CapabilityPlanStep].self, from: json)
        } catch {
            return .failure(.malformedPlanJSON(error.localizedDescription))
        }
        return validatePlan(steps, context: context)
    }

    /// Validates a topologically ordered multi-step plan against real native capabilities,
    /// execution modes, cross-app transitions, and stale-reference invalidation rules.
    public static func validatePlan(
        _ steps: [CapabilityPlanStep],
        context: CapabilityCompositionContext = .init()
    ) -> Result<[ValidatedCapabilityStep], CapabilityValidationError> {
        guard !steps.isEmpty else { return .failure(.emptyPlan) }
        guard steps.count <= maxPlanSteps else { return .failure(.planTooLong(steps.count)) }

        var activeBundle: String?
        if let initialApp = context.initialApp {
            guard let bundle = resolveBundle(for: initialApp, allowlistedApps: context.allowlistedApps) else {
                if ActionRisk.protected(initialApp) {
                    return .failure(.protectedApp(cmdID: "initial", bundle: initialApp))
                }
                return .failure(.unsupportedApp(cmdID: "initial", app: initialApp))
            }
            if ActionRisk.protected(bundle) {
                return .failure(.protectedApp(cmdID: "initial", bundle: bundle))
            }
            activeBundle = bundle
        }

        // Track facts produced by prior steps (fact -> producing cmd_id) vs ambient context facts.
        var producedBy: [NativeCapabilityFact: String] = [:]
        var ambientFacts = context.initialFacts
        if activeBundle != nil {
            ambientFacts.insert(.activeApp)
        }

        var ancestors: [String: Set<String>] = [:]
        var lastMutation: String?
        // Track reversible window placement steps (cmd_id -> bundle) for `move_window undo`.
        var undoableWindowMoves: [String: String] = [:]
        var validated: [ValidatedCapabilityStep] = []
        validated.reserveCapacity(steps.count)

        for step in steps {
            guard isValidCommandID(step.cmdID) else {
                return .failure(.invalidCommandID(step.cmdID))
            }
            guard ancestors[step.cmdID] == nil else {
                return .failure(.duplicateCommandID(step.cmdID))
            }

            var seenDeps = Set<String>()
            var stepAncestors = Set<String>()
            for dep in step.dependsOn {
                guard isValidCommandID(dep), seenDeps.insert(dep).inserted, let depAncestors = ancestors[dep] else {
                    return .failure(.invalidDependency(cmdID: step.cmdID, dependency: dep))
                }
                stepAncestors.insert(dep)
                stepAncestors.formUnion(depAncestors)
            }
            ancestors[step.cmdID] = stepAncestors

            let descriptor: NativeCapabilityDescriptor
            switch validateParameters(
                capability: step.capability,
                parameters: step.parameters,
                cmdID: step.cmdID,
                allowlistedApps: context.allowlistedApps
            ) {
            case .success(let value): descriptor = value
            case .failure(let error): return .failure(error)
            }

            // Mode & generalActions gating matching ActionRisk.route / DesktopActionExecutor.
            guard descriptor.allowedModes.contains(context.mode) else {
                return .failure(.modeNotAllowed(cmdID: step.cmdID, capability: step.capability, mode: context.mode))
            }
            if descriptor.requiresGeneralActions && !context.generalActions {
                guard descriptor.allowsReviewedEditLease && context.reviewedEditLease else {
                    return .failure(.requiresGeneralActions(cmdID: step.cmdID, capability: step.capability))
                }
            }
            // DesktopActionExecutor.dispatch:2473 refuses every non-isolated route in general mode unless mode == .drive.
            if context.generalActions && context.mode != .drive {
                return .failure(.modeNotAllowed(cmdID: step.cmdID, capability: step.capability, mode: context.mode))
            }

            // Single active desktop writer: any later step must be ordered after the last mutation.
            if let lastMutation, !stepAncestors.contains(lastMutation) {
                return .failure(.missingMutationOrdering(
                    cmdID: step.cmdID,
                    capability: step.capability,
                    lastMutation: lastMutation
                ))
            }
            if descriptor.advisoryRisk != .readOnly {
                lastMutation = step.cmdID
            }

            // Dynamic prerequisites (e.g., verify unique label needs observed_window; mail archive needs mail_prepared).
            var requiredFacts = descriptor.requires
            if descriptor.capability == "verify", let expect = step.parameters["expect"]?.stringValue {
                // Match DesktopActionExecutor.swift:2583 exact equality (`action.args.expect == bundle`).
                let matchesActiveBundle = activeBundle == expect
                if !matchesActiveBundle && !requiredFacts.contains(.observedWindow) {
                    requiredFacts.append(.observedWindow)
                }
            }
            if descriptor.capability == "mail",
               step.parameters["operation"]?.stringValue == "archive" {
                requiredFacts.append(.mailPrepared)
            }

            // Verify every required fact is available and, if produced by a prior step, reachable via depends_on.
            for fact in requiredFacts {
                if let producer = producedBy[fact] {
                    guard stepAncestors.contains(producer) else {
                        return .failure(.missingDependencyLink(
                            cmdID: step.cmdID,
                            capability: step.capability,
                            fact: fact,
                            producer: producer
                        ))
                    }
                } else if !ambientFacts.contains(fact) {
                    return .failure(.missingPrerequisite(
                        cmdID: step.cmdID,
                        capability: step.capability,
                        fact: fact
                    ))
                }
            }

            // Resolve and enforce bundle constraints for the step.
            let stepBundle: String?
            switch descriptor.capability {
            case "open":
                guard let name = step.parameters["target"]?.stringValue,
                      let bundle = resolveBundle(for: name, allowlistedApps: context.allowlistedApps) else {
                    return .failure(.unsupportedApp(cmdID: step.cmdID, app: step.parameters["target"]?.stringValue ?? ""))
                }
                stepBundle = bundle
                activeBundle = bundle
                // Switching apps invalidates all prior window, focus, image, and Mail review facts.
                producedBy.removeAll()
                ambientFacts.subtract([.observedWindow, .focusedField, .scopedImage, .lessonReview, .mailPrepared])
                undoableWindowMoves.removeAll()

            case "display_focus":
                guard let name = step.parameters["app"]?.stringValue,
                      let bundle = resolveBundle(for: name, allowlistedApps: context.allowlistedApps) else {
                    return .failure(.unsupportedApp(cmdID: step.cmdID, app: step.parameters["app"]?.stringValue ?? ""))
                }
                stepBundle = bundle
                activeBundle = bundle
                producedBy.removeAll()
                ambientFacts.subtract([.observedWindow, .focusedField, .scopedImage, .lessonReview, .mailPrepared])
                undoableWindowMoves.removeAll()

            case "inspect", "maximize", "minimize", "move_window":
                let targetName = (step.parameters["app"] ?? step.parameters["target"])?.stringValue ?? ""
                guard let targetBundle = resolveBundle(for: targetName, allowlistedApps: context.allowlistedApps) else {
                    return .failure(.unsupportedApp(cmdID: step.cmdID, app: targetName))
                }
                guard activeBundle == targetBundle else {
                    return .failure(.appConstraintViolation(
                        cmdID: step.cmdID,
                        capability: descriptor.capability,
                        activeBundle: activeBundle,
                        detail: "Target app '\(targetName)' (\(targetBundle)) does not match active app."
                    ))
                }
                if descriptor.capability == "move_window",
                   step.parameters["position"]?.stringValue?.lowercased() == "undo" {
                    guard let originID = step.parameters["value"]?.stringValue,
                          let originBundle = undoableWindowMoves[originID],
                          originBundle == targetBundle,
                          stepAncestors.contains(originID) else {
                        return .failure(.invalidParameter(
                            cmdID: step.cmdID,
                            capability: descriptor.capability,
                            parameter: "value",
                            reason: "move_window undo requires a prior window placement cmd_id in the same app."
                        ))
                    }
                    undoableWindowMoves.removeValue(forKey: originID)
                }
                stepBundle = targetBundle

            case "everyday":
                guard let op = step.parameters["operation"]?.stringValue else {
                    return .failure(.missingParameter(cmdID: step.cmdID, capability: "everyday", parameter: "operation"))
                }
                let expectedBundle: String = if everydayTextEditOps.contains(op) {
                    "com.apple.TextEdit"
                } else if everydayFinderOps.contains(op) {
                    "com.apple.finder"
                } else {
                    "com.apple.Notes"
                }
                guard activeBundle == expectedBundle else {
                    return .failure(.appConstraintViolation(
                        cmdID: step.cmdID,
                        capability: "everyday",
                        activeBundle: activeBundle,
                        detail: "Everyday operation '\(op)' requires \(expectedBundle)."
                    ))
                }
                stepBundle = expectedBundle

            case "cross_drag":
                let srcName = step.parameters["app"]?.stringValue ?? ""
                let dstName = step.parameters["dest_app"]?.stringValue ?? ""
                guard let srcBundle = resolveBundle(for: srcName, allowlistedApps: context.allowlistedApps),
                      let dstBundle = resolveBundle(for: dstName, allowlistedApps: context.allowlistedApps) else {
                    return .failure(.unsupportedApp(cmdID: step.cmdID, app: "\(srcName) -> \(dstName)"))
                }
                if let activeBundle, activeBundle != srcBundle {
                    return .failure(.appConstraintViolation(
                        cmdID: step.cmdID,
                        capability: "cross_drag",
                        activeBundle: activeBundle,
                        detail: "cross_drag source app '\(srcName)' (\(srcBundle)) does not match active app."
                    ))
                }
                stepBundle = dstBundle

            case "open_url", "open_folder":
                stepBundle = nil

            default:
                if let allowedBundles = descriptor.allowedBundles {
                    guard let activeBundle,
                          allowedBundles.contains(where: { $0.caseInsensitiveCompare(activeBundle) == .orderedSame }) else {
                        return .failure(.appConstraintViolation(
                            cmdID: step.cmdID,
                            capability: descriptor.capability,
                            activeBundle: activeBundle,
                            detail: "\(descriptor.capability) requires one of: \(allowedBundles.sorted().joined(separator: ", "))."
                        ))
                    }
                }
                stepBundle = activeBundle
            }

            // Record reversible WindowHistory inverse eligibility for move_window (non-undo) and maximize.
            if descriptor.capability == "maximize" ||
                (descriptor.capability == "move_window" && step.parameters["position"]?.stringValue?.lowercased() != "undo"),
               let stepBundle {
                undoableWindowMoves[step.cmdID] = stepBundle
            }

            // Update postcondition facts, preserving app/ambient context while invalidating stale refs on mutation.
            if descriptor.invalidatesElementReferences && descriptor.capability != "open" && descriptor.capability != "display_focus" {
                let activeProducer = producedBy[.activeApp]
                let windowProducer = producedBy[.observedWindow]
                let textSharingProducer = producedBy[.textSharing]
                let preparedProducer = producedBy[.mailPrepared]
                let keepWindow = (descriptor.capability == "mail" && step.parameters["operation"]?.stringValue == "prepare")
                    || descriptor.capability == "move_window" || descriptor.capability == "maximize"
                producedBy.removeAll()
                if let activeProducer { producedBy[.activeApp] = activeProducer }
                if let textSharingProducer { producedBy[.textSharing] = textSharingProducer }
                // Mail prepare establishes the one-use review consumed by mail archive.
                if descriptor.capability == "mail" && step.parameters["operation"]?.stringValue == "prepare" {
                    if let windowProducer { producedBy[.observedWindow] = windowProducer }
                    producedBy[.mailPrepared] = step.cmdID
                    ambientFacts.remove(.lessonReview)
                } else if descriptor.capability == "mail" && step.parameters["operation"]?.stringValue == "archive" {
                    // Consumes mailPrepared (both produced and ambient); do not carry it forward.
                    _ = preparedProducer
                    ambientFacts.subtract([.observedWindow, .mailPrepared, .lessonReview])
                } else if keepWindow {
                    // Window remains observed in the same app for subsequent placement/undo checks.
                    if let windowProducer { producedBy[.observedWindow] = windowProducer }
                    ambientFacts.subtract([.mailPrepared, .lessonReview])
                } else {
                    ambientFacts.subtract([.observedWindow, .mailPrepared, .lessonReview])
                }
                ambientFacts.remove(.focusedField)
                if descriptor.capability != "inspect" {
                    ambientFacts.remove(.scopedImage)
                }
            }

            for fact in descriptor.produces {
                producedBy[fact] = step.cmdID
            }

            let expectedCertainty: DispatchCertainty
            if descriptor.capability == "mail",
               let op = step.parameters["operation"]?.stringValue,
               op == "read" || op == "search" {
                expectedCertainty = .notSent
            } else {
                expectedCertainty = descriptor.verificationCertainty
            }

            validated.append(ValidatedCapabilityStep(
                cmdID: step.cmdID,
                descriptor: descriptor,
                resolvedBundle: stepBundle,
                expectedVerificationCertainty: expectedCertainty
            ))
        }

        return .success(validated)
    }

    // MARK: - Private parameter validation helpers

    private static func validateSingleParameter(
        key: String,
        value: CapabilityValue,
        type: CapabilityParameterType,
        cmdID: String,
        capability: String,
        allowlistedApps: [String: String]
    ) -> CapabilityValidationError? {
        switch type {
        case .elementRef:
            guard let ref = value.intValue, ref > 0, ref <= Int(Int32.max) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "element_ref must be a positive 32-bit integer.")
            }
            return nil

        case .int:
            guard let number = value.intValue, number >= Int(Int32.min), number <= Int(Int32.max) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected 32-bit integer.")
            }
            return nil

        case .app:
            guard let name = value.stringValue, isPrintableNonEmpty(name, maxBytes: 256) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected non-empty application name.")
            }
            if ActionRisk.protected(name) {
                return .protectedApp(cmdID: cmdID, bundle: name)
            }
            guard let bundle = resolveBundle(for: name, allowlistedApps: allowlistedApps) else {
                return .unsupportedApp(cmdID: cmdID, app: name)
            }
            if ActionRisk.protected(bundle) {
                return .protectedApp(cmdID: cmdID, bundle: bundle)
            }
            return nil

        case .text:
            // Edit payloads match ActionRisk.textDecision: allow \n, \r, \t and
            // Hindi/emoji joiners (U+200C, U+200D) while still rejecting other
            // control characters and bidi overrides. Keep verify.expect and all
            // other .text parameters strict.
            let isEditPayload = (capability == "type" && key == "text") || (capability == "ax_set" && key == "value")
            if isEditPayload {
                guard let text = value.stringValue, isValidEditText(text, maxBytes: 4096) else {
                    return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                             reason: "Expected non-empty edit text (<= 4096 bytes) without disallowed control or bidi-override characters.")
                }
            } else {
                guard let text = value.stringValue, isPrintableNonEmpty(text, maxBytes: 4096) else {
                    return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                             reason: "Expected non-empty printable text (<= 4096 bytes).")
                }
            }
            return nil

        case .sliderPercent:
            guard let text = value.stringValue,
                  let percent = Int(text), String(percent) == text, (0...100).contains(percent) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Slider value must be an integer percentage string from 0 to 100.")
            }
            return nil

        case .windowPosition:
            guard let position = value.stringValue, isPrintableNonEmpty(position, maxBytes: 64) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected window placement position.")
            }
            let normalized = position.lowercased()
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            let dummy = CGRect(x: 0, y: 0, width: 800, height: 600)
            let workArea = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            guard normalized == "undo" || WindowPlacement.destination(position: normalized, window: dummy, workArea: workArea) != nil else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Unsupported window placement '\(position)'.")
            }
            return nil

        case .url:
            guard let raw = value.stringValue else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key, reason: "Expected URL string.")
            }
            switch OpenTargetValidator.validateURL(raw) {
            case .success: return nil
            case .failure(let error):
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: error.localizedDescription)
            }

        case .folderPath:
            guard let raw = value.stringValue else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key, reason: "Expected folder path string.")
            }
            if let reason = validateOfflineFolderPath(raw) {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key, reason: reason)
            }
            return nil

        case .keys:
            guard let keys = value.stringValue, isValidKeyChordOrSelection(keys) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Unsupported key chord or selection shortcut.")
            }
            return nil

        case .operation:
            guard let op = value.stringValue, isPrintableNonEmpty(op, maxBytes: 64) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected operation name.")
            }
            return nil

        case .displaySelector:
            guard let selector = value.stringValue, isPrintableNonEmpty(selector, maxBytes: 64) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected non-empty display selector.")
            }
            return nil

        case .modifiers:
            guard let raw = value.stringValue, !raw.isEmpty else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected non-empty modifier list.")
            }
            let parts = raw.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, MacKeyMapper.parseModifiers(parts) != nil else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Invalid or duplicate modifiers '\(raw)'.")
            }
            return nil

        case .button:
            guard let btn = value.stringValue, MouseClickRequest.allowedButtons.contains(btn.lowercased()) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Button must be left, right, or middle.")
            }
            return nil

        case .points:
            guard let raw = value.stringValue, isValidPointsList(raw) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected 2..256 semicolon-separated 'x,y' integer points.")
            }
            return nil

        case .coordinateSpace:
            guard let space = value.stringValue, coordinateSpaces.contains(space) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Coordinate space must be ax, display_local, normalized, or backing_pixel.")
            }
            return nil

        case .commandID:
            guard let refID = value.stringValue, isValidCommandID(refID) else {
                return .invalidParameter(cmdID: cmdID, capability: capability, parameter: key,
                                         reason: "Expected valid cmd_id reference.")
            }
            return nil
        }
    }

    private static func validateCapabilityConstraints(
        descriptor: NativeCapabilityDescriptor,
        parameters: [String: CapabilityValue],
        cmdID: String,
        allowlistedApps: [String: String]
    ) -> CapabilityValidationError? {
        switch descriptor.capability {
        case "scroll":
            // Matches AXDesktopEffect.scroll: vertical AXScrollBar only, dx == 0, dy != 0, -4000...4000.
            guard let dx = parameters["dx"]?.intValue, dx == 0 else {
                return .invalidParameter(cmdID: cmdID, capability: "scroll", parameter: "dx",
                                         reason: "Native AX scroll only supports vertical scrollbars (dx must be 0).")
            }
            guard let dy = parameters["dy"]?.intValue, dy != 0, (-4000...4000).contains(dy) else {
                return .invalidParameter(cmdID: cmdID, capability: "scroll", parameter: "dy",
                                         reason: "Vertical scroll dy must be non-zero within -4000...4000.")
            }

        case "move_window":
            let position = parameters["position"]?.stringValue?.lowercased()
            if position == "undo" && parameters["value"] == nil {
                return .missingParameter(cmdID: cmdID, capability: "move_window", parameter: "value")
            }
            if position != "undo" && parameters["value"] != nil {
                return .unexpectedParameter(cmdID: cmdID, capability: "move_window", parameter: "value")
            }

        case "click":
            if let count = parameters["count"]?.intValue, !(1...3).contains(count) {
                return .invalidParameter(cmdID: cmdID, capability: "click", parameter: "count",
                                         reason: "Click count must be 1..3.")
            }

        case "reviewed_click":
            guard let x = parameters["x"]?.intValue, let y = parameters["y"]?.intValue,
                  (0..<4096).contains(x), (0..<4096).contains(y) else {
                return .invalidParameter(cmdID: cmdID, capability: "reviewed_click", parameter: "x",
                                         reason: "Reviewed click coordinates must be in 0..<4096.")
            }

        case "reviewed_drag":
            guard let x = parameters["x"]?.intValue, let y = parameters["y"]?.intValue,
                  let dx = parameters["dx"]?.intValue, let dy = parameters["dy"]?.intValue,
                  [x, y, dx, dy].allSatisfy({ (0..<4096).contains($0) }),
                  (x, y) != (dx, dy) else {
                return .invalidParameter(cmdID: cmdID, capability: "reviewed_drag", parameter: "dx",
                                         reason: "Reviewed drag requires distinct coordinates in 0..<4096.")
            }

        case "everyday":
            guard let op = parameters["operation"]?.stringValue,
                  let requiredFields = everydayRequiredFields[op] else {
                return .invalidParameter(cmdID: cmdID, capability: "everyday", parameter: "operation",
                                         reason: "Unsupported everyday operation.")
            }
            let expectedKeys = Set(["operation"] + requiredFields)
            for key in expectedKeys.sorted() where parameters[key] == nil {
                return .missingParameter(cmdID: cmdID, capability: "everyday", parameter: key)
            }
            for key in parameters.keys.sorted() where !expectedKeys.contains(key) {
                return .unexpectedParameter(cmdID: cmdID, capability: "everyday", parameter: key)
            }
            for field in requiredFields {
                guard let val = parameters[field]?.stringValue,
                      val.trimmingCharacters(in: .whitespacesAndNewlines) == val,
                      val.utf8.count <= (field == "payload" ? 1024 : 255) else {
                    return .invalidParameter(cmdID: cmdID, capability: "everyday", parameter: field,
                                             reason: "Everyday field must be trimmed and within byte limit.")
                }
            }

        case "mail":
            guard let op = parameters["operation"]?.stringValue, mailOperations.contains(op) else {
                return .invalidParameter(cmdID: cmdID, capability: "mail", parameter: "operation",
                                         reason: "Unsupported Mail operation.")
            }
            let needsCount = op == "prepare" || op == "archive"
            if needsCount {
                guard let count = parameters["count"]?.intValue, (0...1000).contains(count) else {
                    return .invalidParameter(cmdID: cmdID, capability: "mail", parameter: "count",
                                             reason: "Mail prepare/archive requires keep count in 0...1000.")
                }
            } else if parameters["count"] != nil {
                return .unexpectedParameter(cmdID: cmdID, capability: "mail", parameter: "count")
            }
            for key in ["target", "value", "text"] {
                guard let s = parameters[key]?.stringValue,
                      s.trimmingCharacters(in: .whitespacesAndNewlines) == s,
                      s.unicodeScalars.count <= 96 else {
                    return .invalidParameter(cmdID: cmdID, capability: "mail", parameter: key,
                                             reason: "Mail scope fields must be trimmed and <= 96 characters.")
                }
            }

        case "visual_act":
            guard let op = parameters["operation"]?.stringValue, visualActOperations.contains(op) else {
                return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "operation",
                                         reason: "Unsupported visual_act operation.")
            }
            if op == "double" || op == "triple" {
                let expectedCount = op == "double" ? 2 : 3
                if (parameters["button"]?.stringValue ?? "left") != "left" {
                    return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "button",
                                             reason: "visual_act \(op) requires button 'left'.")
                }
                if (parameters["count"]?.intValue ?? expectedCount) != expectedCount {
                    return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "count",
                                             reason: "visual_act \(op) requires count \(expectedCount).")
                }
            } else if op == "right" || op == "middle" {
                if (parameters["button"]?.stringValue ?? op) != op {
                    return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "button",
                                             reason: "visual_act \(op) requires button '\(op)'.")
                }
                if (parameters["count"]?.intValue ?? 1) != 1 {
                    return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "count",
                                             reason: "visual_act \(op) requires count 1.")
                }
            } else if op == "move", parameters["modifiers"] != nil {
                return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "modifiers",
                                         reason: "visual_act move does not accept modifiers.")
            }
            if op == "drag" || op == "scroll" {
                guard let dx = parameters["dx"]?.intValue, let dy = parameters["dy"]?.intValue else {
                    return .missingParameter(cmdID: cmdID, capability: "visual_act", parameter: "dx")
                }
                if op == "drag", let x = parameters["x"]?.intValue, let y = parameters["y"]?.intValue,
                   (dx < 0 || dy < 0 || (dx, dy) == (x, y)) {
                    return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "dx",
                                             reason: "visual_act drag requires distinct non-negative end pixels.")
                }
            }
            if parameters["value"] != nil {
                guard parameters["display"] != nil else {
                    return .missingParameter(cmdID: cmdID, capability: "visual_act", parameter: "display")
                }
                guard let button = parameters["button"]?.stringValue else {
                    return .missingParameter(cmdID: cmdID, capability: "visual_act", parameter: "button")
                }
                guard MouseClickRequest.allowedButtons.contains(button) else {
                    return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "button",
                                             reason: "visual_act coordinate-space click requires a supported button.")
                }
            }
            if parameters["display"] != nil && !["click", "double", "triple", "right", "middle"].contains(op) {
                return .invalidParameter(cmdID: cmdID, capability: "visual_act", parameter: "display",
                                         reason: "A visual_act display selector requires a click operation.")
            }

        case "canvas":
            guard let op = parameters["canvas_op"]?.stringValue, canvasOperations.contains(op) else {
                return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "canvas_op",
                                         reason: "Unsupported canvas operation.")
            }
            switch op {
            case "zoom":
                guard let dy = parameters["dy"]?.intValue, dy != 0, (-2000...2000).contains(dy) else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "dy",
                                             reason: "Canvas zoom delta must be non-zero within -2000...2000.")
                }
                guard let mod = parameters["modifiers"]?.stringValue else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "modifiers")
                }
                guard zoomModifiers.contains(mod) else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "modifiers",
                                             reason: "Canvas zoom modifier must be cmd, ctrl, or alt.")
                }
            case "draw":
                guard let dx = parameters["dx"]?.intValue else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "dx")
                }
                guard let dy = parameters["dy"]?.intValue else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "dy")
                }
                guard let raw = parameters["points"]?.stringValue else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "points")
                }
                guard let x = parameters["x"]?.intValue, let y = parameters["y"]?.intValue,
                      let coords = parsePointsList(raw),
                      let first = coords.first, let last = coords.last,
                      first == (x, y), last == (dx, dy) else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "points",
                                             reason: "Canvas draw points must start at (x, y) and end at (dx, dy).")
                }
            case "handwriting":
                guard parameters["modifiers"] == nil else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "modifiers",
                                             reason: "Canvas handwriting does not accept modifiers.")
                }
                guard let x = parameters["x"]?.intValue, let y = parameters["y"]?.intValue,
                      let dx = parameters["dx"]?.intValue, let dy = parameters["dy"]?.intValue,
                      abs(dx - x) >= 16, abs(dy - y) >= 16 else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "dx",
                                             reason: "Canvas handwriting area must be at least 16x16 pixels.")
                }
                guard let text = parameters["value"]?.stringValue, text.count <= 200 else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "value",
                                             reason: "Canvas handwriting requires 1..200 printable characters.")
                }
            case "pan":
                guard parameters["dx"] != nil, parameters["dy"] != nil else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "dx")
                }
                guard parameters["modifiers"] == nil else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "modifiers",
                                             reason: "Canvas pan does not accept modifiers.")
                }
                guard let mode = parameters["value"]?.stringValue else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "value")
                }
                guard canvasPanModes.contains(mode) else {
                    return .invalidParameter(cmdID: cmdID, capability: "canvas", parameter: "value",
                                             reason: "Canvas pan mode must be space, middle, or scroll.")
                }
            case "resize", "marquee":
                guard parameters["dx"] != nil, parameters["dy"] != nil else {
                    return .missingParameter(cmdID: cmdID, capability: "canvas", parameter: "dx")
                }
            default:
                break
            }

        case "cross_drag":
            guard let x = parameters["x"]?.intValue, let y = parameters["y"]?.intValue,
                  let dx = parameters["dx"]?.intValue, let dy = parameters["dy"]?.intValue,
                  (x, y) != (dx, dy) else {
                return .invalidParameter(cmdID: cmdID, capability: "cross_drag", parameter: "dx",
                                         reason: "cross_drag requires distinct source and destination coordinates.")
            }
            guard let expect = parameters["expect"]?.stringValue, expect.count <= 96,
                  WindowCaptureScope.allowsText(expect), !AXControlPolicy.humanCheck(in: expect) else {
                return .invalidParameter(cmdID: cmdID, capability: "cross_drag", parameter: "expect",
                                         reason: "cross_drag requires a safe printable destination label <= 96 chars.")
            }
            _ = allowlistedApps

        default:
            break
        }
        return nil
    }

    private static func isValidEditText(_ text: String, maxBytes: Int) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, text.utf8.count <= maxBytes else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            if scalar == "\n" || scalar == "\r" || scalar == "\t"
                || scalar.value == 0x200C || scalar.value == 0x200D {
                return true
            }
            if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) {
                return false
            }
            if scalar.properties.generalCategory == .control {
                return false
            }
            return !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func isPrintableNonEmpty(_ text: String, maxBytes: Int) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, text.utf8.count <= maxBytes else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func isValidKeyChordOrSelection(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 48 else { return false }
        if ActionRisk.canonicalKeys(trimmed) != nil { return true }
        // Support repeated selection arrow syntax e.g. "shift+right x5".
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2,
              ActionRisk.canonicalKeys(String(parts[0])) != nil,
              parts[1].hasPrefix("x"),
              let repeatCount = Int(parts[1].dropFirst()),
              (2...20).contains(repeatCount) else { return false }
        return true
    }

    private static func parsePointsList(_ raw: String) -> [(Int, Int)]? {
        guard raw.utf8.count <= 4096 else { return nil }
        let pairs = raw.split(separator: ";", omittingEmptySubsequences: false)
        guard (2...CanvasRequest.maxDrawPoints).contains(pairs.count) else { return nil }
        var result: [(Int, Int)] = []
        result.reserveCapacity(pairs.count)
        for pair in pairs {
            let coords = pair.split(separator: ",", omittingEmptySubsequences: false)
            guard coords.count == 2, let px = Int(coords[0]), let py = Int(coords[1]) else { return nil }
            result.append((px, py))
        }
        return result
    }

    private static func isValidPointsList(_ raw: String) -> Bool {
        parsePointsList(raw) != nil
    }

    /// Pure offline syntactic check mirroring `OpenTargetValidator` without touching the filesystem.
    private static func validateOfflineFolderPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Folder path is empty." }
        guard trimmed.utf8.count <= OpenTargetValidator.maxPathLength else {
            return "Folder path exceeds maximum length."
        }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return "Folder path contains control characters."
        }
        guard trimmed.hasPrefix("~/") else {
            return "Offline folder target must be scoped inside the user's home directory ('~/...')."
        }
        let relative = String(trimmed.dropFirst(2))
        let components = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else {
            return "Folder path must name a subfolder inside home."
        }
        if components.contains("..") || components.contains(".") {
            return "Folder path traversal is forbidden."
        }
        if components.contains(where: { $0.hasPrefix(".") }) {
            return "Hidden folders are protected."
        }
        let protectedTop = Set(OpenTargetValidator.protectedTopLevelHomeDirs.map { $0.lowercased() })
        if let first = components.first, protectedTop.contains(first.lowercased()) {
            return "Top-level folder '\(first)' is protected."
        }
        for component in components {
            let ext = (component as NSString).pathExtension.lowercased()
            if packageExtensions.contains(ext) {
                return "Application bundles and file packages are forbidden."
            }
        }
        return nil
    }
}
