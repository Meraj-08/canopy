import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Native capability descriptors and composition")
struct NativeCapabilityRegistryTests {

    // MARK: - Helpers

    private func makeDesktopAction(
        kind: String,
        args: [String: Any] = [:],
        element: Int? = nil
    ) throws -> DesktopAction {
        var payload: [String: Any] = [
            "cmd_id": "test-\(kind)",
            "kind": kind,
            "args": args
        ]
        if let element {
            payload["element"] = element
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(DesktopAction.self, from: data)
    }

    private func sampleRouteAction(for descriptor: NativeCapabilityDescriptor) throws -> (DesktopAction, String) {
        switch descriptor.capability {
        case "open":
            return (try makeDesktopAction(kind: "open", args: ["target": "textedit"]), "com.apple.TextEdit")
        case "inspect":
            return (try makeDesktopAction(kind: "inspect", args: ["app": "textedit"]), "com.apple.TextEdit")
        case "verify":
            return (try makeDesktopAction(kind: "verify", args: ["expect": "com.apple.TextEdit"]), "com.apple.TextEdit")
        case "new_document":
            return (try makeDesktopAction(kind: "new_document"), "com.apple.TextEdit")
        case "move_window":
            return (try makeDesktopAction(kind: "move_window", args: ["app": "textedit", "position": "left half"]), "com.apple.TextEdit")
        case "maximize":
            return (try makeDesktopAction(kind: "maximize", args: ["target": "textedit"]), "com.apple.TextEdit")
        case "minimize":
            return (try makeDesktopAction(kind: "minimize", args: ["target": "textedit"]), "com.apple.TextEdit")
        case "focus":
            return (try makeDesktopAction(kind: "focus", element: 1), "com.apple.TextEdit")
        case "scroll":
            return (try makeDesktopAction(kind: "scroll", args: ["x": 100, "y": 100, "dx": 0, "dy": -300]), "com.apple.Safari")
        case "ax_press":
            return (try makeDesktopAction(kind: "ax_press", element: 2), "com.apple.Safari")
        case "click":
            return (try makeDesktopAction(kind: "click", element: 2), "com.apple.Safari")
        case "menu":
            return (try makeDesktopAction(kind: "menu", args: ["target": "View", "value": "Show Sidebar"]), "com.apple.finder")
        case "press":
            return (try makeDesktopAction(kind: "press", args: ["keys": "cmd+a"]), "com.apple.TextEdit")
        case "select":
            return (try makeDesktopAction(kind: "select", args: ["value": "Large"], element: 3), "com.apple.Preview")
        case "drag":
            return (try makeDesktopAction(kind: "drag", args: ["value": "50"], element: 4), "com.apple.Preview")
        case "type":
            return (try makeDesktopAction(kind: "type", args: ["text": "hello"]), "com.apple.TextEdit")
        case "ax_set":
            return (try makeDesktopAction(kind: "ax_set", args: ["value": "hello"], element: 5), "com.apple.TextEdit")
        case "pixel_click":
            return (try makeDesktopAction(kind: "pixel_click", args: ["x": 200, "y": 200, "target": "Button"]), "com.apple.Safari")
        case "reviewed_click":
            return (try makeDesktopAction(kind: "reviewed_click", args: ["x": 50, "y": 50, "target": "7", "expect": "7"]), "com.apple.calculator")
        case "reviewed_drag":
            return (try makeDesktopAction(kind: "reviewed_drag", args: ["x": 10, "y": 10, "dx": 80, "dy": 10, "target": "selection", "expect": "hello"]), "com.apple.TextEdit")
        case "visual_click":
            return (try makeDesktopAction(kind: "visual_click", args: ["x": 20, "y": 20, "target": "Show Sidebar", "expect": "Hide Sidebar"]), "com.apple.finder")
        case "lesson_press":
            return (try makeDesktopAction(kind: "lesson_press", args: ["expect": "Background Removed"], element: 6), "com.adobe.Photoshop")
        case "everyday":
            return (try makeDesktopAction(kind: "everyday", args: ["operation": "new_note"]), "com.apple.Notes")
        case "mail":
            return (try makeDesktopAction(kind: "mail", args: ["operation": "search", "target": "Work", "value": "Inbox", "text": "invoice", "review": "required"]), "com.apple.mail")
        case "visual_act":
            return (try makeDesktopAction(kind: "visual_act", args: ["operation": "click", "x": 120, "y": 180, "target": "Canvas button"]), "com.apple.freeform")
        case "canvas":
            return (try makeDesktopAction(kind: "canvas", args: ["canvas_op": "zoom", "x": 200, "y": 200, "dy": 120, "modifiers": "cmd"]), "com.apple.freeform")
        case "cross_drag":
            return (try makeDesktopAction(kind: "cross_drag", args: ["x": 100, "y": 100, "dx": 800, "dy": 200, "app": "Finder", "dest_app": "Preview", "expect": "chart.png"]), "com.apple.finder")
        case "display_focus":
            return (try makeDesktopAction(kind: "display_focus", args: ["display": "primary", "app": "Safari"]), "com.apple.Safari")
        case "open_url":
            return (try makeDesktopAction(kind: "open_url", args: ["target": "https://example.com"]), "com.apple.Safari")
        case "open_folder":
            return (try makeDesktopAction(kind: "open_folder", args: ["target": "~/Documents"]), "com.apple.finder")
        default:
            Issue.record("Missing route test fixture for \(descriptor.capability)")
            return (try makeDesktopAction(kind: descriptor.capability), "com.apple.TextEdit")
        }
    }

    // MARK: - 1. Inventory truthfulness & zero drift with ActionRisk.route

    @Test func everyDescriptorMapsTruthfullyToExistingActionRiskRoute() throws {
        let all = NativeCapabilityRegistry.all
        #expect(all.count == 30)
        #expect(Set(all.map(\.capability)).count == all.count)

        for descriptor in all {
            #expect(!descriptor.verification.isEmpty)
            #expect(!descriptor.allowedModes.isEmpty)
            if descriptor.undoSupported {
                #expect(descriptor.undoMechanism != nil)
            } else {
                #expect(descriptor.undoMechanism == nil)
            }
            for alt in descriptor.alternatives {
                #expect(NativeCapabilityRegistry.descriptor(for: alt) != nil,
                        "Alternative \(alt) for \(descriptor.capability) must be a real capability")
            }

            let (action, bundle) = try sampleRouteAction(for: descriptor)
            let route = ActionRisk.route(
                action,
                bundle: bundle,
                general: descriptor.requiresGeneralActions,
                reviewedEdit: false
            )
            let resolvedRoute = try #require(
                route,
                "ActionRisk.route must accept \(descriptor.capability) for \(bundle)"
            )
            #expect(
                descriptor.pathway.matches(resolvedRoute),
                "Descriptor pathway \(descriptor.pathway) drifted from ActionRisk.route \(resolvedRoute) for \(descriptor.capability)"
            )

            // When generalActions is required (and no reviewed edit lease), ActionRisk.route must refuse with general=false.
            if descriptor.requiresGeneralActions {
                let nonGeneralRoute = ActionRisk.route(action, bundle: bundle, general: false, reviewedEdit: false)
                #expect(nonGeneralRoute == nil, "\(descriptor.capability) must require generalActions in ActionRisk.route")
                if descriptor.allowsReviewedEditLease {
                    let leaseRoute = ActionRisk.route(action, bundle: bundle, general: false, reviewedEdit: true)
                    #expect(leaseRoute != nil, "\(descriptor.capability) should allow reviewedEdit lease")
                }
            }
        }

        // Every ManipulationDispatch.kinds entry must be inventoried under .manipulation.
        for kind in ManipulationDispatch.kinds {
            let desc = try #require(NativeCapabilityRegistry.descriptor(for: kind))
            #expect(desc.pathway == .manipulation)
            #expect(desc.requiresGeneralActions)
        }
    }

    @Test func unroutedBrainAndOverlayCommandsAreAbsentFromNativeRegistry() throws {
        let nonNativeKinds = [
            "move", "double", "hold_mouse", "release_mouse", "point",
            "hold", "release", "ax_read", "wait", "undo",
            "say", "done", "task", "note",
            "box", "circle", "ellipse", "line", "arrow", "stroke", "answer", "clear",
            "document.insert_image", "keynote.create_slide"
        ]
        for kind in nonNativeKinds {
            #expect(NativeCapabilityRegistry.descriptor(for: kind) == nil)
            let action = try makeDesktopAction(kind: kind)
            #expect(ActionRisk.route(action, bundle: "com.apple.TextEdit", general: true) == nil)
        }
    }

    // MARK: - 2. A2 schema compatibility & wire JSON export

    @Test func wireCatalogMatchesCoordinatedNineKeySchema() throws {
        let data = try NativeCapabilityRegistry.wireCatalogJSON()
        let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(raw.count == NativeCapabilityRegistry.all.count)

        let expectedKeys: Set<String> = [
            "capability", "parameters", "requires", "produces",
            "verification", "risk", "undo_supported", "recovery", "alternatives"
        ]
        for item in raw {
            #expect(Set(item.keys) == expectedKeys)
        }

        // Spot-check Swift-truth properties shared with A2.
        let byCap = Dictionary(uniqueKeysWithValues: raw.compactMap { entry -> (String, [String: Any])? in
            guard let cap = entry["capability"] as? String else { return nil }
            return (cap, entry)
        })
        #expect(byCap["maximize"]?["requires"] as? [String] == ["active_app", "observed_window"])
        #expect(byCap["maximize"]?["undo_supported"] as? Bool == true)
        #expect(byCap["maximize"]?["recovery"] as? String == "undo_if_recorded")
        #expect(byCap["move_window"]?["undo_supported"] as? Bool == true)
        #expect(byCap["move_window"]?["recovery"] as? String == "undo_if_recorded")
        #expect(byCap["minimize"]?["undo_supported"] as? Bool == false)
        #expect(byCap["focus"]?["produces"] as? [String] == ["observed_window", "focused_field"])
        #expect(byCap["new_document"]?["produces"] as? [String] == ["observed_window", "focused_field"])
        #expect(byCap["open_url"]?["recovery"] as? String == "reobserve_no_retry")
    }

    // MARK: - 3. Advisory risk authority & DispatchCertainty recovery contract

    @Test func advisoryRiskCanNeverLowerNativeActionRisk() {
        let ask = ActionRisk.ask("Confirm destructive action.")
        let refuse = ActionRisk.refuse("Protected app.")

        for advisory in AdvisoryCapabilityRisk.allCases {
            #expect(NativeRiskAuthority.enforce(advisory: advisory, native: ask) == ask)
            #expect(NativeRiskAuthority.enforce(advisory: advisory, native: refuse) == refuse)
        }
        #expect(NativeRiskAuthority.enforce(advisory: .readOnly, native: .run) == .run)
        #expect(NativeRiskAuthority.enforce(advisory: .navigation, native: .run) == .run)
        #expect(NativeRiskAuthority.enforce(advisory: .localEdit, native: .run) == .run)
        #expect(NativeRiskAuthority.enforce(advisory: .approvalRequired, native: .run).asks)
    }

    @Test func recoveryDirectivesDependSolelyOnDispatchCertainty() throws {
        let typeDesc = try #require(NativeCapabilityRegistry.descriptor(for: "type"))
        #expect(typeDesc.recoveryDirective(for: .observedEffect) == .none)
        #expect(typeDesc.recoveryDirective(for: .notSent, retryable: true) == .reobserve)
        #expect(typeDesc.recoveryDirective(for: .notSent, retryable: false) == .replan)
        #expect(typeDesc.recoveryDirective(for: .dispatched) == .reobserveWithoutRetry)
        #expect(typeDesc.recoveryDirective(for: .possiblySent) == .stopAndReview)

        let openURL = try #require(NativeCapabilityRegistry.descriptor(for: "open_url"))
        #expect(openURL.verificationCertainty == .dispatched)
        #expect(openURL.recovery == .reobserveNoRetry)
        #expect(openURL.recoveryDirective(for: .dispatched) == .reobserveWithoutRetry)
        #expect(openURL.recoveryDirective(for: .possiblySent) == .stopAndReview)

        // Completed read-only inspection (DesktopResult.inspection) must return .none,
        // while refusals keep .replan / .reobserve.
        let inspected = DesktopResult.inspection("Active window com.apple.TextEdit")
        let inspectDesc = try #require(NativeCapabilityRegistry.descriptor(for: "inspect"))
        let verifyDesc = try #require(NativeCapabilityRegistry.descriptor(for: "verify"))
        #expect(inspectDesc.recoveryDirective(for: inspected.dispatchCertainty, retryable: inspected.retryable, verified: inspected.verified) == .none)
        #expect(verifyDesc.recoveryDirective(for: inspected.dispatchCertainty, retryable: inspected.retryable, verified: inspected.verified) == .none)
        #expect(inspectDesc.recoveryDirective(for: .notSent, retryable: false, verified: false) == .replan)
        #expect(inspectDesc.recoveryDirective(for: .notSent, retryable: true, verified: false) == .reobserve)
        // A mutation reporting .notSent must never become .none even if verified is erroneously true.
        #expect(typeDesc.recoveryDirective(for: .notSent, retryable: false, verified: true) == .replan)

        // Mail read/search return DesktopResult.inspection (.notSent, verified: true); using
        // ValidatedCapabilityStep.expectedVerificationCertainty yields .none, while Mail archive
        // keeps .replan on .notSent.
        let mailSearchPlan: [CapabilityPlanStep] = [
            .init(cmdID: "ms1", capability: "mail", parameters: [
                "operation": .string("search"), "target": .string("Work"), "value": .string("Inbox"),
                "text": .string("invoice"),
            ])
        ]
        let mailSteps = try NativeCapabilityValidator.validatePlan(
            mailSearchPlan,
            context: .init(mode: .drive, generalActions: true, initialFacts: [.observedWindow, .textSharing], initialApp: "mail")
        ).get()
        let searchStep = try #require(mailSteps.first)
        #expect(searchStep.expectedVerificationCertainty == .notSent)
        #expect(searchStep.descriptor.recoveryDirective(
            for: inspected.dispatchCertainty,
            retryable: inspected.retryable,
            verified: inspected.verified,
            expectedCertainty: searchStep.expectedVerificationCertainty
        ) == .none)
        let mailDesc = searchStep.descriptor
        #expect(mailDesc.recoveryDirective(
            for: .notSent, retryable: false, verified: true, expectedCertainty: .observedEffect
        ) == .replan)
    }

    // MARK: - 4. Representative cross-app compositions

    @Test func safariToTextEditCrossAppCompositionFromA2PlanJSON() throws {
        let planJSON = Data("""
        [
          {"cmd_id": "c1", "capability": "open", "parameters": {"target": "safari"}, "depends_on": []},
          {"cmd_id": "c2", "capability": "inspect", "parameters": {"app": "safari"}, "depends_on": ["c1"]},
          {"cmd_id": "c3", "capability": "scroll", "parameters": {"x": 400, "y": 300, "dx": 0, "dy": -600}, "depends_on": ["c2"]},
          {"cmd_id": "c4", "capability": "open", "parameters": {"target": "textedit"}, "depends_on": ["c3"]},
          {"cmd_id": "c5", "capability": "new_document", "parameters": {}, "depends_on": ["c4"]},
          {"cmd_id": "c6", "capability": "type", "parameters": {"text": "Top 3 flights summary"}, "depends_on": ["c5"]},
          {"cmd_id": "c7", "capability": "verify", "parameters": {"expect": "com.apple.TextEdit"}, "depends_on": ["c6"]}
        ]
        """.utf8)

        let result = NativeCapabilityValidator.decodeAndValidatePlan(json: planJSON)
        let steps = try result.get()
        #expect(steps.count == 7)
        #expect(steps.map(\.cmdID) == ["c1", "c2", "c3", "c4", "c5", "c6", "c7"])
        #expect(steps[0].resolvedBundle == "com.apple.Safari")
        #expect(steps[3].resolvedBundle == "com.apple.TextEdit")
        #expect(steps[4].descriptor.capability == "new_document")
        #expect(steps[5].expectedVerificationCertainty == .observedEffect)
        #expect(steps[6].expectedVerificationCertainty == .notSent)
    }

    @Test func finderToPreviewCrossDragAndWindowPlacementUndoComposition() throws {
        let steps: [CapabilityPlanStep] = [
            .init(cmdID: "s1", capability: "open", parameters: ["target": .string("finder")]),
            .init(cmdID: "s2", capability: "inspect", parameters: ["app": .string("finder")], dependsOn: ["s1"]),
            .init(cmdID: "s3", capability: "move_window", parameters: [
                "app": .string("finder"), "position": .string("left half")
            ], dependsOn: ["s2"]),
            .init(cmdID: "s4", capability: "cross_drag", parameters: [
                "x": .int(120), "y": .int(200), "dx": .int(920), "dy": .int(260),
                "app": .string("Finder"), "dest_app": .string("Preview"),
                "expect": .string("chart.png")
            ], dependsOn: ["s3"]),
            .init(cmdID: "s5", capability: "inspect", parameters: ["app": .string("finder")], dependsOn: ["s4"]),
            .init(cmdID: "s6", capability: "move_window", parameters: [
                "app": .string("finder"), "position": .string("undo"), "value": .string("s3")
            ], dependsOn: ["s5"])
        ]

        let validated = try NativeCapabilityValidator.validatePlan(steps).get()
        #expect(validated.count == 6)
        #expect(validated[2].descriptor.undoSupported)
        #expect(validated[3].resolvedBundle == "com.apple.Preview")
        #expect(validated[5].resolvedBundle == "com.apple.finder")
    }

    @Test func a2SixStepTraceAndStaleTypeRejectionAfterMutation() throws {
        let sixStepJSON = Data("""
        [
          {"cmd_id": "step-1", "capability": "open", "parameters": {"target": "textedit"}, "depends_on": []},
          {"cmd_id": "step-2", "capability": "inspect", "parameters": {"app": "textedit"}, "depends_on": ["step-1"]},
          {"cmd_id": "step-3", "capability": "focus", "parameters": {"element_ref": 4}, "depends_on": ["step-2"]},
          {"cmd_id": "step-4", "capability": "type", "parameters": {"text": "Hello"}, "depends_on": ["step-3"]},
          {"cmd_id": "step-5", "capability": "inspect", "parameters": {"app": "textedit"}, "depends_on": ["step-4"]},
          {"cmd_id": "step-6", "capability": "verify", "parameters": {"expect": "Hello"}, "depends_on": ["step-5"]}
        ]
        """.utf8)
        let validated = try NativeCapabilityValidator.decodeAndValidatePlan(json: sixStepJSON).get()
        #expect(validated.count == 6)
        #expect(validated[2].descriptor.produces == [.observedWindow, .focusedField])
        #expect(validated[5].expectedVerificationCertainty == .notSent)

        // Verify unique AX label directly after `type` without re-inspecting fails because `type` invalidated `observed_window`.
        let staleLabelVerify: [CapabilityPlanStep] = [
            .init(cmdID: "step-1", capability: "open", parameters: ["target": .string("textedit")]),
            .init(cmdID: "step-2", capability: "inspect", parameters: ["app": .string("textedit")], dependsOn: ["step-1"]),
            .init(cmdID: "step-3", capability: "focus", parameters: ["element_ref": .int(4)], dependsOn: ["step-2"]),
            .init(cmdID: "step-4", capability: "type", parameters: ["text": .string("Hello")], dependsOn: ["step-3"]),
            .init(cmdID: "step-5", capability: "verify", parameters: ["expect": .string("Hello")], dependsOn: ["step-4"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(staleLabelVerify)
                == .failure(.missingPrerequisite(cmdID: "step-5", capability: "verify", fact: .observedWindow))
        )

        // Exact-case bundle parity with DesktopActionExecutor.swift:2583 (`action.args.expect == bundle`).
        let lowercaseBundleVerify: [CapabilityPlanStep] = [
            .init(cmdID: "v1", capability: "open", parameters: ["target": .string("TextEdit")]),
            .init(cmdID: "v2", capability: "verify", parameters: ["expect": .string("com.apple.textedit")], dependsOn: ["v1"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(lowercaseBundleVerify)
                == .failure(.missingPrerequisite(cmdID: "v2", capability: "verify", fact: .observedWindow))
        )

        // A2 coordinated cross-app trace: TextEdit -> new_document -> type -> Finder -> inspect -> maximize.
        let a2CrossAppValid: [CapabilityPlanStep] = [
            .init(cmdID: "a", capability: "open", parameters: ["target": .string("TextEdit")]),
            .init(cmdID: "b", capability: "new_document", dependsOn: ["a"]),
            .init(cmdID: "c", capability: "type", parameters: ["text": .string("Sample")], dependsOn: ["b"]),
            .init(cmdID: "d", capability: "open", parameters: ["target": .string("Finder")], dependsOn: ["c"]),
            .init(cmdID: "e", capability: "inspect", parameters: ["app": .string("Finder")], dependsOn: ["d"]),
            .init(cmdID: "f", capability: "maximize", parameters: ["target": .string("Finder")], dependsOn: ["e"])
        ]
        #expect((try? NativeCapabilityValidator.validatePlan(a2CrossAppValid).get().count) == 6)

        // A2 coordinated invalid trace: TextEdit focus/window invalidated by Finder activation.
        let a2CrossAppInvalid: [CapabilityPlanStep] = [
            a2CrossAppValid[0],
            a2CrossAppValid[1],
            a2CrossAppValid[2],
            a2CrossAppValid[3],
            .init(cmdID: "e", capability: "type", parameters: ["text": .string("Sample")], dependsOn: ["b", "d"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(a2CrossAppInvalid)
                == .failure(.missingPrerequisite(cmdID: "e", capability: "type", fact: .observedWindow))
        )
    }

    @Test func mailSearchPrepareArchiveCompositionEnforcesOneUseReview() throws {
        let context = CapabilityCompositionContext(
            mode: .drive,
            generalActions: true,
            initialFacts: [.textSharing]
        )
        let validPlan: [CapabilityPlanStep] = [
            .init(cmdID: "m1", capability: "open", parameters: ["target": .string("mail")]),
            .init(cmdID: "m2", capability: "inspect", parameters: ["app": .string("mail")], dependsOn: ["m1"]),
            .init(cmdID: "m3", capability: "mail", parameters: [
                "operation": .string("search"),
                "target": .string("Work"),
                "value": .string("Inbox"),
                "text": .string("newsletter")
            ], dependsOn: ["m2"]),
            .init(cmdID: "m4", capability: "inspect", parameters: ["app": .string("mail")], dependsOn: ["m3"]),
            .init(cmdID: "m5", capability: "mail", parameters: [
                "operation": .string("prepare"),
                "target": .string("Work"),
                "value": .string("Inbox"),
                "text": .string("newsletter"),
                "count": .int(2)
            ], dependsOn: ["m4"]),
            .init(cmdID: "m6", capability: "mail", parameters: [
                "operation": .string("archive"),
                "target": .string("Work"),
                "value": .string("Inbox"),
                "text": .string("newsletter"),
                "count": .int(2)
            ], dependsOn: ["m5"])
        ]

        let validated = try NativeCapabilityValidator.validatePlan(validPlan, context: context).get()
        #expect(validated[2].expectedVerificationCertainty == .notSent)
        #expect(validated[4].expectedVerificationCertainty == .observedEffect)
        #expect(validated[5].expectedVerificationCertainty == .observedEffect)

        // Skipping `prepare` before `archive` must be rejected.
        let archiveWithoutPrepare: [CapabilityPlanStep] = [
            validPlan[0],
            validPlan[1],
            .init(cmdID: "m6", capability: "mail", parameters: [
                "operation": .string("archive"),
                "target": .string("Work"),
                "value": .string("Inbox"),
                "text": .string("newsletter"),
                "count": .int(2)
            ], dependsOn: ["m2"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(archiveWithoutPrepare, context: context)
                == .failure(.missingPrerequisite(cmdID: "m6", capability: "mail", fact: .mailPrepared))
        )
    }

    // MARK: - 5. Rejection of unavailable actions, stale state, and unsafe parameters

    @Test func rejectsUnavailableBriefCapabilitiesAndUnallowlistedApps() {
        // Brief example: Keynote is NOT in OpenGoalReview.applications, and document.insert_image is not a real executor command.
        let keynotePlan: [CapabilityPlanStep] = [
            .init(cmdID: "k1", capability: "open", parameters: ["target": .string("Keynote")])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(keynotePlan)
                == .failure(.unsupportedApp(cmdID: "k1", app: "Keynote"))
        )

        let terminalPlan: [CapabilityPlanStep] = [
            .init(cmdID: "t1", capability: "open", parameters: ["target": .string("Terminal")])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(terminalPlan)
                == .failure(.unsupportedApp(cmdID: "t1", app: "Terminal"))
        )

        let protectedPlan: [CapabilityPlanStep] = [
            .init(cmdID: "p1", capability: "open", parameters: ["target": .string("com.apple.securityagent")])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(protectedPlan)
                == .failure(.protectedApp(cmdID: "p1", bundle: "com.apple.securityagent"))
        )

        let fabricatedCap: [CapabilityPlanStep] = [
            .init(cmdID: "f1", capability: "document.insert_image", parameters: [:])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(fabricatedCap)
                == .failure(.unsupportedCapability(cmdID: "f1", capability: "document.insert_image"))
        )
    }

    @Test func rejectsStaleCrossAppDependenciesAndMissingPrerequisites() {
        // Switching to TextEdit invalidates Safari's observed_window, so focusing a Safari element ref fails.
        let staleRefAfterAppSwitch: [CapabilityPlanStep] = [
            .init(cmdID: "s1", capability: "open", parameters: ["target": .string("safari")]),
            .init(cmdID: "s2", capability: "inspect", parameters: ["app": .string("safari")], dependsOn: ["s1"]),
            .init(cmdID: "s3", capability: "open", parameters: ["target": .string("textedit")], dependsOn: ["s2"]),
            .init(cmdID: "s4", capability: "focus", parameters: ["element_ref": .int(7)], dependsOn: ["s2", "s3"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(staleRefAfterAppSwitch)
                == .failure(.missingPrerequisite(cmdID: "s4", capability: "focus", fact: .observedWindow))
        )

        // maximize requires observed_window (DesktopActionExecutor checks window before .window route).
        let maximizeWithoutInspect: [CapabilityPlanStep] = [
            .init(cmdID: "w1", capability: "open", parameters: ["target": .string("textedit")]),
            .init(cmdID: "w2", capability: "maximize", parameters: ["target": .string("textedit")], dependsOn: ["w1"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(maximizeWithoutInspect)
                == .failure(.missingPrerequisite(cmdID: "w2", capability: "maximize", fact: .observedWindow))
        )

        // type requires focused_field even when observed_window is present.
        let typeWithoutFocus: [CapabilityPlanStep] = [
            .init(cmdID: "t1", capability: "open", parameters: ["target": .string("textedit")]),
            .init(cmdID: "t2", capability: "inspect", parameters: ["app": .string("textedit")], dependsOn: ["t1"]),
            .init(cmdID: "t3", capability: "type", parameters: ["text": .string("hello")], dependsOn: ["t2"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(typeWithoutFocus)
                == .failure(.missingPrerequisite(cmdID: "t3", capability: "type", fact: .focusedField))
        )

        // Missing depends_on edge after a prior mutation violates single-writer desktop ordering.
        let missingEdge: [CapabilityPlanStep] = [
            .init(cmdID: "e1", capability: "open", parameters: ["target": .string("textedit")]),
            .init(cmdID: "e2", capability: "inspect", parameters: ["app": .string("textedit")], dependsOn: [])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(missingEdge)
                == .failure(.missingMutationOrdering(cmdID: "e2", capability: "inspect", lastMutation: "e1"))
        )

        // Missing depends_on edge on a read-only producer (`inspect`) triggers missingDependencyLink.
        let missingReadEdge: [CapabilityPlanStep] = [
            .init(cmdID: "r1", capability: "open", parameters: ["target": .string("textedit")]),
            .init(cmdID: "r2", capability: "inspect", parameters: ["app": .string("textedit")], dependsOn: ["r1"]),
            .init(cmdID: "r3", capability: "focus", parameters: ["element_ref": .int(2)], dependsOn: ["r1"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(missingReadEdge)
                == .failure(.missingDependencyLink(cmdID: "r3", capability: "focus", fact: .observedWindow, producer: "r2"))
        )
    }

    @Test func rejectsAppScopedModeAndParameterViolations() {
        // new_document is strictly com.apple.TextEdit.
        let notesNewDoc: [CapabilityPlanStep] = [
            .init(cmdID: "n1", capability: "open", parameters: ["target": .string("notes")]),
            .init(cmdID: "n2", capability: "new_document", dependsOn: ["n1"])
        ]
        if case .failure(.appConstraintViolation(cmdID: "n2", capability: "new_document", _, _)) =
            NativeCapabilityValidator.validatePlan(notesNewDoc) {
        } else {
            Issue.record("Expected appConstraintViolation for new_document in Notes")
        }

        // AX scroll is vertical-only (dx == 0, dy != 0, -4000...4000).
        if case .failure(.invalidParameter(cmdID: "sc1", capability: "scroll", parameter: "dx", _)) =
            NativeCapabilityValidator.validateParameters(
                capability: "scroll",
                parameters: ["x": .int(100), "y": .int(100), "dx": .int(80), "dy": .int(0)],
                cmdID: "sc1"
            ) {
        } else {
            Issue.record("Expected horizontal AX scroll to be rejected")
        }

        if case .failure(.invalidParameter(cmdID: "sc2", capability: "scroll", parameter: "dy", _)) =
            NativeCapabilityValidator.validateParameters(
                capability: "scroll",
                parameters: ["x": .int(100), "y": .int(100), "dx": .int(0), "dy": .int(5000)],
                cmdID: "sc2"
            ) {
        } else {
            Issue.record("Expected out-of-range vertical AX scroll to be rejected")
        }

        // Unsafe URLs and folders mirror OpenTargetValidator.
        for badURL in ["javascript:alert(1)", "file:///etc/passwd", "http://127.0.0.1:8765/admin", "https://user:pass@example.com"] {
            if case .failure(.invalidParameter(_, capability: "open_url", parameter: "target", _)) =
                NativeCapabilityValidator.validateParameters(capability: "open_url", parameters: ["target": .string(badURL)]) {
            } else {
                Issue.record("Expected unsafe URL \(badURL) to be rejected")
            }
        }
        for badFolder in ["/etc", "~/Library/Preferences", "~/../etc", "~/Applications/Canopy.app", "~/.ssh"] {
            if case .failure(.invalidParameter(_, capability: "open_folder", parameter: "target", _)) =
                NativeCapabilityValidator.validateParameters(capability: "open_folder", parameters: ["target": .string(badFolder)]) {
            } else {
                Issue.record("Expected unsafe folder \(badFolder) to be rejected")
            }
        }

        // Mode & generalActions gating.
        let editPlan: [CapabilityPlanStep] = [
            .init(cmdID: "g1", capability: "open", parameters: ["target": .string("textedit")]),
            .init(cmdID: "g2", capability: "new_document", dependsOn: ["g1"]),
            .init(cmdID: "g3", capability: "type", parameters: ["text": .string("hi")], dependsOn: ["g2"])
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(
                editPlan,
                context: .init(mode: .drive, generalActions: false, reviewedEditLease: false)
            ) == .failure(.requiresGeneralActions(cmdID: "g3", capability: "type"))
        )
        // With a reviewed EditLease, type is admitted even when generalActions == false.
        #expect(
            (try? NativeCapabilityValidator.validatePlan(
                editPlan,
                context: .init(mode: .drive, generalActions: false, reviewedEditLease: true)
            ).get().count) == 3
        )
        // Dry-run and guide modes must reject execution steps.
        #expect(
            NativeCapabilityValidator.validatePlan(
                editPlan,
                context: .init(mode: .guide, generalActions: true)
            ) == .failure(.modeNotAllowed(cmdID: "g1", capability: "open", mode: .guide))
        )

        // JSON boolean coercion must fail closed.
        let boolJSON = Data("""
        [{"cmd_id":"b1","capability":"focus","parameters":{"element_ref":true},"depends_on":[]}]
        """.utf8)
        if case .failure(.malformedPlanJSON) = NativeCapabilityValidator.decodeAndValidatePlan(json: boolJSON) {
        } else {
            Issue.record("Expected JSON boolean parameter to be rejected")
        }
    }

    // MARK: - 6. Capability discovery

    @Test func discoveryFiltersByFactsModeGeneralFlagAndBundle() {
        let fromScratch = NativeCapabilityRegistry.discover(
            available: [],
            mode: .drive,
            generalActions: false
        )
        #expect(fromScratch.map(\.capability) == ["open"])

        let generalFromScratch = Set(
            NativeCapabilityRegistry.discover(
                available: [],
                mode: .drive,
                generalActions: true
            ).map(\.capability)
        )
        #expect(generalFromScratch == ["open", "display_focus", "open_url", "open_folder"])

        let mailOnly = NativeCapabilityRegistry.discover(
            available: [.observedWindow, .textSharing],
            produces: .mailStateUpdated,
            mode: .drive,
            generalActions: true,
            bundle: "com.apple.mail"
        )
        #expect(mailOnly.map(\.capability) == ["mail"])

        let mailInTextEdit = NativeCapabilityRegistry.discover(
            available: [.observedWindow, .textSharing],
            produces: .mailStateUpdated,
            mode: .drive,
            generalActions: true,
            bundle: "com.apple.TextEdit"
        )
        #expect(mailInTextEdit.isEmpty)

        // Protected bundles never match any capability.
        let protectedCaps = NativeCapabilityRegistry.discover(bundle: "com.apple.securityagent")
        #expect(protectedCaps.isEmpty)
    }

    @Test func editTextMatchesNativePolicyWhileVerifyStaysStrict() {
        let validEditSamples = [
            "milk\neggs",
            "line1\r\nline2",
            "col1\tcol2",
            "क\u{094D}\u{200C}ष",   // Hindi ZWNJ (U+200C)
            "र\u{094D}\u{200D}य",   // Hindi ZWJ (U+200D)
            "👩\u{200D}💻",          // Joined emoji (U+200D)
        ]
        for sample in validEditSamples {
            if case .success = NativeCapabilityValidator.validateParameters(
                capability: "type",
                parameters: ["text": .string(sample)]
            ) {
            } else {
                Issue.record("Expected type.text to accept \(String(reflecting: sample))")
            }
            if case .success = NativeCapabilityValidator.validateParameters(
                capability: "ax_set",
                parameters: ["element_ref": .int(1), "value": .string(sample)]
            ) {
            } else {
                Issue.record("Expected ax_set.value to accept \(String(reflecting: sample))")
            }
        }

        // Control chars and bidi overrides must still fail closed for edits.
        let disallowedEditSamples = [
            "a\u{0000}b",
            "a\u{0007}b",
            "a\u{202E}b",
            "a\u{2066}b",
            "   \n\t  ",
        ]
        for bad in disallowedEditSamples {
            if case .failure(.invalidParameter(_, capability: "type", parameter: "text", _)) =
                NativeCapabilityValidator.validateParameters(
                    capability: "type",
                    parameters: ["text": .string(bad)]
                ) {
            } else {
                Issue.record("Expected type.text to reject \(String(reflecting: bad))")
            }
            if case .failure(.invalidParameter(_, capability: "ax_set", parameter: "value", _)) =
                NativeCapabilityValidator.validateParameters(
                    capability: "ax_set",
                    parameters: ["element_ref": .int(1), "value": .string(bad)]
                ) {
            } else {
                Issue.record("Expected ax_set.value to reject \(String(reflecting: bad))")
            }
        }

        // verify.expect stays strict (rejects multiline, tab, joiners, control chars, and bidi overrides).
        for strictBad in validEditSamples + disallowedEditSamples {
            if case .failure(.invalidParameter(_, capability: "verify", parameter: "expect", _)) =
                NativeCapabilityValidator.validateParameters(
                    capability: "verify",
                    parameters: ["expect": .string(strictBad)]
                ) {
            } else {
                Issue.record("Expected verify.expect to remain strict and reject \(String(reflecting: strictBad))")
            }
        }

        // Confirm native approval policy stays authoritative:
        // multiline/tab still require ask, while joined Hindi/emoji text runs normally.
        let textEditField = RiskControl(
            role: "AXTextArea",
            label: "Document",
            bundle: "com.apple.TextEdit"
        )
        for askSample in ["milk\neggs", "line1\r\nline2", "col1\tcol2"] {
            if case .ask = ActionRisk.text(askSample, into: textEditField, replaces: false) {
            } else {
                Issue.record("Expected ActionRisk.text to ask on \(String(reflecting: askSample))")
            }
        }
        for runSample in ["क\u{094D}\u{200C}ष", "र\u{094D}\u{200D}य", "👩\u{200D}💻"] {
            #expect(
                ActionRisk.text(runSample, into: textEditField, replaces: false) == .run,
                "Expected ActionRisk.text to allow \(String(reflecting: runSample))"
            )
        }
        for bad in disallowedEditSamples where bad != "   \n\t  " {
            if case .refuse = ActionRisk.text(bad, into: textEditField, replaces: false) {
            } else {
                Issue.record("Expected ActionRisk.text to refuse \(String(reflecting: bad))")
            }
        }
    }

    @Test func generalBackgroundModeAmbientInvalidationAndManipulationRulesMatchDispatch() {
        // 1) General sessions outside Drive mode must reject non-isolated routes in both validatePlan and discover.
        let bgPlan: [CapabilityPlanStep] = [
            .init(cmdID: "i1", capability: "inspect", parameters: ["app": .string("safari")]),
            .init(cmdID: "p1", capability: "ax_press", parameters: ["element_ref": .int(2)], dependsOn: ["i1"]),
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(
                bgPlan,
                context: .init(mode: .background, generalActions: true, initialApp: "safari")
            ) == .failure(.modeNotAllowed(cmdID: "i1", capability: "inspect", mode: .background))
        )
        #expect(
            NativeCapabilityRegistry.discover(mode: .background, generalActions: true).isEmpty
        )

        // 2) Facts supplied via initialFacts must be invalidated by mutations just like produced facts.
        let doublePress: [CapabilityPlanStep] = [
            .init(cmdID: "a1", capability: "ax_press", parameters: ["element_ref": .int(2)]),
            .init(cmdID: "a2", capability: "ax_press", parameters: ["element_ref": .int(3)], dependsOn: ["a1"]),
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(
                doublePress,
                context: .init(
                    mode: .drive,
                    generalActions: true,
                    initialFacts: [.observedWindow],
                    initialApp: "safari"
                )
            ) == .failure(.missingPrerequisite(cmdID: "a2", capability: "ax_press", fact: .observedWindow))
        )
        let doubleArchive: [CapabilityPlanStep] = [
            .init(cmdID: "m1", capability: "mail", parameters: [
                "operation": .string("archive"), "target": .string("Work"), "value": .string("Inbox"),
                "text": .string("invoice"), "count": .int(2),
            ]),
            .init(cmdID: "m2", capability: "mail", parameters: [
                "operation": .string("archive"), "target": .string("Work"), "value": .string("Inbox"),
                "text": .string("invoice"), "count": .int(2),
            ], dependsOn: ["m1"]),
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(
                doubleArchive,
                context: .init(
                    mode: .drive,
                    generalActions: true,
                    initialFacts: [.observedWindow, .textSharing, .mailPrepared],
                    initialApp: "mail"
                )
            ) == .failure(.missingPrerequisite(cmdID: "m2", capability: "mail", fact: .observedWindow))
        )
        // Even after re-inspecting, ambient mailPrepared was consumed by m1 and must not be reused.
        let archiveInspectArchive: [CapabilityPlanStep] = [
            .init(cmdID: "m1", capability: "mail", parameters: [
                "operation": .string("archive"), "target": .string("Work"), "value": .string("Inbox"),
                "text": .string("invoice"), "count": .int(2),
            ]),
            .init(cmdID: "mi", capability: "inspect", parameters: ["app": .string("mail")], dependsOn: ["m1"]),
            .init(cmdID: "m2", capability: "mail", parameters: [
                "operation": .string("archive"), "target": .string("Work"), "value": .string("Inbox"),
                "text": .string("invoice"), "count": .int(2),
            ], dependsOn: ["mi"]),
        ]
        #expect(
            NativeCapabilityValidator.validatePlan(
                archiveInspectArchive,
                context: .init(
                    mode: .drive,
                    generalActions: true,
                    initialFacts: [.observedWindow, .textSharing, .mailPrepared],
                    initialApp: "mail"
                )
            ) == .failure(.missingPrerequisite(cmdID: "m2", capability: "mail", fact: .mailPrepared))
        )

        // 3) ManipulationDispatch required fields for canvas draw/zoom/pan and visual_act coordinate-space clicks.
        if case .failure(.missingParameter(_, capability: "canvas", parameter: "dx")) =
            NativeCapabilityValidator.validateParameters(
                capability: "canvas",
                parameters: ["canvas_op": .string("draw"), "x": .int(10), "y": .int(10), "points": .string("10,10;50,50")]
            ) {
        } else {
            Issue.record("Expected canvas draw without dx/dy to be rejected")
        }
        if case .failure(.invalidParameter(_, capability: "canvas", parameter: "points", _)) =
            NativeCapabilityValidator.validateParameters(
                capability: "canvas",
                parameters: ["canvas_op": .string("draw"), "x": .int(10), "y": .int(10), "dx": .int(60), "dy": .int(60), "points": .string("10,10;50,50")]
            ) {
        } else {
            Issue.record("Expected canvas draw with mismatched end point to be rejected")
        }
        if case .failure(.missingParameter(_, capability: "canvas", parameter: "modifiers")) =
            NativeCapabilityValidator.validateParameters(
                capability: "canvas",
                parameters: ["canvas_op": .string("zoom"), "x": .int(10), "y": .int(10), "dy": .int(120)]
            ) {
        } else {
            Issue.record("Expected canvas zoom without modifier to be rejected")
        }
        if case .failure(.missingParameter(_, capability: "canvas", parameter: "value")) =
            NativeCapabilityValidator.validateParameters(
                capability: "canvas",
                parameters: ["canvas_op": .string("pan"), "x": .int(10), "y": .int(10), "dx": .int(40), "dy": .int(40)]
            ) {
        } else {
            Issue.record("Expected canvas pan without value to be rejected")
        }
        if case .failure(.invalidParameter(_, capability: "canvas", parameter: "modifiers", _)) =
            NativeCapabilityValidator.validateParameters(
                capability: "canvas",
                parameters: ["canvas_op": .string("pan"), "x": .int(10), "y": .int(10), "dx": .int(40), "dy": .int(40), "value": .string("space"), "modifiers": .string("cmd")]
            ) {
        } else {
            Issue.record("Expected canvas pan with modifiers to be rejected")
        }
        if case .failure(.missingParameter(_, capability: "visual_act", parameter: "button")) =
            NativeCapabilityValidator.validateParameters(
                capability: "visual_act",
                parameters: ["operation": .string("click"), "x": .int(10), "y": .int(10), "target": .string("OK"), "value": .string("normalized"), "display": .string("primary")]
            ) {
        } else {
            Issue.record("Expected visual_act coordinate-space click without button to be rejected")
        }
        if case .success = NativeCapabilityValidator.validateParameters(
            capability: "canvas",
            parameters: ["canvas_op": .string("draw"), "x": .int(10), "y": .int(10), "dx": .int(50), "dy": .int(50), "points": .string("10,10;50,50")]
        ) {
        } else {
            Issue.record("Expected valid canvas draw matching start/end points to succeed")
        }

        // Additional ManipulationDispatch visual_act and canvas handwriting combinations.
        let invalidVisualCombos: [(String, [String: CapabilityValue], String)] = [
            ("move with modifiers", ["operation": .string("move"), "x": .int(10), "y": .int(10), "target": .string("Canvas"), "modifiers": .string("cmd")], "modifiers"),
            ("double with right button", ["operation": .string("double"), "x": .int(10), "y": .int(10), "target": .string("Item"), "button": .string("right")], "button"),
            ("double with count 3", ["operation": .string("double"), "x": .int(10), "y": .int(10), "target": .string("Item"), "count": .int(3)], "count"),
            ("triple with right button", ["operation": .string("triple"), "x": .int(10), "y": .int(10), "target": .string("Item"), "button": .string("right")], "button"),
            ("triple with count 2", ["operation": .string("triple"), "x": .int(10), "y": .int(10), "target": .string("Item"), "count": .int(2)], "count"),
            ("right with left button", ["operation": .string("right"), "x": .int(10), "y": .int(10), "target": .string("Item"), "button": .string("left")], "button"),
            ("right with count 2", ["operation": .string("right"), "x": .int(10), "y": .int(10), "target": .string("Item"), "count": .int(2)], "count"),
            ("middle with right button", ["operation": .string("middle"), "x": .int(10), "y": .int(10), "target": .string("Item"), "button": .string("right")], "button"),
            ("middle with count 2", ["operation": .string("middle"), "x": .int(10), "y": .int(10), "target": .string("Item"), "count": .int(2)], "count"),
        ]
        for (label, params, badParam) in invalidVisualCombos {
            if case .failure(.invalidParameter(_, capability: "visual_act", parameter: let p, _)) =
                NativeCapabilityValidator.validateParameters(capability: "visual_act", parameters: params),
               p == badParam {
            } else {
                Issue.record("Expected visual_act '\(label)' to fail on parameter '\(badParam)'")
            }
        }
        if case .failure(.invalidParameter(_, capability: "canvas", parameter: "modifiers", _)) =
            NativeCapabilityValidator.validateParameters(
                capability: "canvas",
                parameters: [
                    "canvas_op": .string("handwriting"), "x": .int(10), "y": .int(10),
                    "dx": .int(100), "dy": .int(60), "value": .string("Hello"), "modifiers": .string("shift"),
                ]
            ) {
        } else {
            Issue.record("Expected canvas handwriting with modifiers to be rejected")
        }
    }
}
