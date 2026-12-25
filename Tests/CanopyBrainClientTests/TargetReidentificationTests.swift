import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Offline control reidentification")
struct TargetReidentificationTests {
    private let identity = UUID()
    private func scope(_ id: UInt32 = 9, x: Double = 0, scale: Double = 2) -> WindowCaptureScope {
        .init(pid: 20, bundle: "test.editor", windowID: id,
              bounds: CGRect(x: x, y: 0, width: 800, height: 600),
              display: .init(id: 3, widthPt: 1600, heightPt: 900, scale: scale))
    }

    private func button(_ ref: Int = 2, _ label: String = "Show Sidebar",
                        role: String = "AXButton", frame: [Double] = [10, 50, 80, 30],
                        secure: Bool = false) -> AXElementSnapshot {
        .init(ref: ref, role: role, label: label, frame: frame, secure: secure)
    }

    private func row(_ target: AXElementSnapshot) -> [AXElementSnapshot] {
        [button(1, "Back", frame: [10, 10, 80, 30]), target, button(3, "Next", frame: [10, 90, 80, 30])]
    }

    private func scan(_ elements: [AXElementSnapshot], status: String = "complete") -> DesktopObservation {
        .init(bundleID: "test.editor", elements: elements, scopeID: identity, scanStatus: status)
    }

    private func match(_ controls: [AXElementSnapshot], window: WindowCaptureScope? = nil,
                       status: String = "complete") -> Result<AXElementSnapshot, TargetRefusal> {
        VerifiedTarget.reidentify(ref: 2, from: scan(row(button())), in: scan(controls, status: status),
                                  originalScope: scope(), currentScope: window ?? scope())
    }

    @Test func movesResizesAndScrolls() {
        for frame in [[200.0, 50, 80, 30], [10, 50, 160, 35], [10, 300, 80, 30]] {
            let moved = button(frame: frame)
            #expect(match(row(moved) + [button(4, "Other")]) == .success(moved))
        }
        let moved = button(2, "साइडबार दिखाएँ", frame: [300, 45, 90, 30])
        let result = VerifiedTarget.reidentify(ref: 2, from: scan(row(button(2, moved.label))),
            in: scan(row(moved)), originalScope: scope(), currentScope: scope())
        #expect(result == .success(moved))
    }

    @Test func refusesUncertainEvidence() {
        let cases: [([AXElementSnapshot], TargetRefusal)] = [
            ([], .missing), (row(button(4)), .replaced), (row(button()) + [button(4)], .ambiguous),
            (row(button()) + [button(2, "Other")], .ambiguous),
            (row(button()) + [button(4, "Shоw Sidebar")], .lookAlike), // Cyrillic o
            (row(button(2, "Show Sidebar…")), .labelChanged),
            (row(button(role: "AXLink")), .roleChanged),
            ([button(5, "Back"), button(), button(3, "Next")], .neighboursChanged),
            (row(button(frame: [790, 10, 80, 30])), .outsideWindow),
            (row(button(frame: [.nan, 10, 80, 30])), .outsideWindow),
            (row(button(secure: true)), .protectedContent)
        ]
        for (controls, reason) in cases {
            #expect(match(controls) == .failure(reason))
            #expect(!reason.message.isEmpty)
        }
        #expect(match(row(button()), status: "truncated") == .failure(.incompleteScan))
        #expect(match(row(button()), window: scope(10)) == .failure(.windowChanged))
        #expect(match(row(button()), window: scope(0)) == .failure(.windowChanged))
        #expect(match(row(button()), window: scope(x: 1)) == .failure(.windowMoved))
        #expect(match(row(button()), window: scope(scale: 1)) == .failure(.displayChanged))
    }

    @Test func clippedNamesCannotProveIdentity() {
        let prefix = String(repeating: "View ", count: 19)
        let capped = prefix + "A"
        func verify(_ old: String, _ new: String, ref: Int = 2) -> Result<AXElementSnapshot, TargetRefusal> {
            let before = row(button(2, String(old.prefix(96))))
            let after = row(button(2, String(new.prefix(96))))
            return VerifiedTarget.reidentify(ref: ref, from: scan(before), in: scan(after),
                                              originalScope: scope(), currentScope: scope())
        }
        #expect(verify(prefix, prefix) == .success(button(2, prefix)))
        #expect(verify(capped, capped) == .failure(.incompleteLabel))
        #expect(verify(capped + "bc", capped + "de") == .failure(.incompleteLabel))
        #expect(verify(capped + "bc", capped + "de", ref: 1) == .failure(.incompleteLabel))
    }

    @Test func sharedLookAlikesVetoEitherScan() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "brain/tests/fixtures/target-lookalikes.json"))
        let pairs = try JSONDecoder().decode([[String]].self, from: data)
        try #require(pairs.count >= 15)
        for pair in pairs {
            try #require(pair.count == 2)
            for (label, competitor) in [(pair[0], pair[1]), (pair[1], pair[0])] {
                let clean = row(button(2, label))
                let ambiguous = clean + [button(4, competitor)]
                for (before, after) in [(clean, ambiguous), (ambiguous, clean)] {
                    let result = VerifiedTarget.reidentify(ref: 2, from: scan(before), in: scan(after),
                                                           originalScope: scope(), currentScope: scope())
                    #expect(result == .failure(.lookAlike), "Pair \(pair)")
                }
            }
        }
    }

    @Test func freshImageOnly() {
        let observation = scan(row(button()))
        func verify(_ time: Double, generation: UInt64 = 4, revision: UInt64 = 2,
                    sequence: UInt32 = 8, jpeg: Data = Data([1])) -> Result<AXElementSnapshot, TargetRefusal> {
            let frame = CapturedObservationFrame(seq: 8, jpeg: jpeg, captureGeneration: 4,
                scope: scope(), sample: Array(repeating: 0, count: 256), timestamp: time)
            return VerifiedTarget.reidentify(ref: 2, from: observation, in: observation,
                originalScope: scope(), currentScope: scope(), frame: .init(frame, layoutRevision: 2),
                generation: generation, layoutRevision: revision, sequence: sequence, now: 100)
        }
        #expect(verify(99) == .success(button()))
        for result in [verify(98), verify(101), verify(.nan), verify(99, generation: 5),
                       verify(99, revision: 3), verify(99, sequence: 9), verify(99, jpeg: Data())] {
            #expect(result == .failure(.staleFrame))
        }
    }

    @Test func offlineCost() throws {
        let controls = (1...160).map { button($0, "Item \($0)") }
        let original = scan(controls)
        var scans = [Duration](), matches = [Duration]()
        for _ in 0..<31 {
            let start = ContinuousClock.now
            let tree = AXTraversal<Int>.scan([0], withinBudget: { true }) { id, _ in
                (id == 0 ? Array(1..<160) : [], .complete)
            }
            let current = scan(tree.nodes.map { controls[$0] }, status: tree.status.rawValue)
            let split = ContinuousClock.now
            let found = VerifiedTarget.reidentify(ref: 80, from: original, in: current,
                                                  originalScope: scope(), currentScope: scope())
            let end = ContinuousClock.now
            #expect(try found.get().ref == 80)
            scans.append(split - start)
            matches.append(end - split)
        }
        print("Offline only, 160 generated nodes, median of 31: traversal \(scans.sorted()[15]), match \(matches.sorted()[15])")
    }

    @MainActor @Test func productionMovedControlMatcherReidentifiesOrStopsWhenCovered() {
        let moved = button(frame: [220, 60, 80, 30])
        let original = scan(row(button()))
        let current = scan(row(moved))
        let win = scope()

        let accepted = DesktopActionExecutor.resolveMovedControl(
            ref: 2, original: original, current: current,
            originalScope: win, currentScope: win, isCovered: { false }
        )
        #expect(accepted == .success(moved))

        let covered = DesktopActionExecutor.resolveMovedControl(
            ref: 2, original: original, current: current,
            originalScope: win, currentScope: win, isCovered: { true }
        )
        #expect(covered == .failure(.covered))
        #expect(!TargetRefusal.covered.message.isEmpty)

        var checkedCoverage = false
        let ambiguous = DesktopActionExecutor.resolveMovedControl(
            ref: 2, original: original, current: scan(row(moved) + [button(4, "Shоw Sidebar")]),
            originalScope: win, currentScope: win,
            isCovered: { checkedCoverage = true; return false }
        )
        #expect(ambiguous == .failure(.lookAlike))
        #expect(!checkedCoverage)

        let missingEvidence = DesktopActionExecutor.resolveMovedControl(
            ref: 2, original: nil, current: current,
            originalScope: win, currentScope: win, isCovered: { false }
        )
        #expect(missingEvidence == .failure(.unavailable))
    }

    @MainActor @Test func reidentificationObservationSharesWindowScanFilteringAndPrivacy() {
        struct Node: Hashable {
            let id: Int
            let role: String
            let subrole: String
            let label: String
            let frame: CGRect
            let parent: Int?
            let children: [Int]
            let enabled: Bool
            init(_ id: Int, _ role: String, _ label: String = "", subrole: String = "",
                 frame: CGRect = CGRect(x: 10, y: 10, width: 80, height: 30),
                 parent: Int? = nil, children: [Int] = [], enabled: Bool = true) {
                self.id = id; self.role = role; self.subrole = subrole; self.label = label
                self.frame = frame; self.parent = parent; self.children = children; self.enabled = enabled
            }
        }

        func build(_ nodes: [Node], general: Bool = true, controlLimit: Int = 160) -> DesktopObservation? {
            let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
            let traversal = AXTraversal(nodes: nodes, status: .complete)
            let reader = AXNodeReader<Node>(
                text: { node, attr in
                    switch attr {
                    case "AXRole": node.role
                    case "AXSubrole": node.subrole
                    case "AXTitle", "AXDescription": node.label
                    default: ""
                    }
                },
                frame: { $0.frame },
                parent: { $0.parent.flatMap { byID[$0] } },
                children: { node, _ in (node.children.compactMap { byID[$0] }, .complete) },
                acceptsText: { $0.role == "AXTextField" || $0.role == "AXTextArea" }
            )
            let found = AXWindowScan(traversal, root: nodes.first, bundle: "test.editor",
                                     general: general, reader: reader, label: { $0.label })
            return DesktopActionExecutor.reidentificationObservation(
                from: found, traversalStatus: .complete, layerStatus: .complete,
                bundle: "test.editor", scopeID: identity, layerRole: nil,
                general: general, controlLimit: controlLimit,
                roleOf: { $0.role }, subroleOf: { $0.subrole },
                rawLabelOf: { $0.label }, displayLabelOf: { $0 },
                frameOf: { $0.frame }, enabledOf: { $0.enabled },
                focusedOf: { _ in false }, presentationStateOf: { _, _ in nil },
                referenceFor: { node, _, _ in node.id }
            )
        }

        // Non-control container nodes are excluded and AXTabButton is shaped to AXTab.
        let cleanNodes = [
            Node(0, "AXWindow", "Main", frame: CGRect(x: 0, y: 0, width: 800, height: 600), children: [1]),
            Node(1, "AXGroup", "", frame: CGRect(x: 0, y: 0, width: 800, height: 600), parent: 0, children: [2, 3, 4]),
            Node(2, "AXButton", "Back", frame: CGRect(x: 10, y: 10, width: 80, height: 30), parent: 1),
            Node(3, "AXButton", "Show Sidebar", frame: CGRect(x: 200, y: 50, width: 80, height: 30), parent: 1),
            Node(4, "AXRadioButton", "Details", subrole: "AXTabButton",
                 frame: CGRect(x: 10, y: 90, width: 80, height: 30), parent: 1),
        ]
        let obs = build(cleanNodes)
        #expect(obs?.elements.map(\.ref) == [2, 3, 4])
        #expect(obs?.elements.map(\.role) == ["AXButton", "AXButton", "AXTab"])

        // Moved button matches the shaped baseline observation without neighbour/role drift.
        let baseline = scan([
            button(2, "Back", frame: [10, 10, 80, 30]),
            button(3, "Show Sidebar", frame: [10, 50, 80, 30]),
            button(4, "Details", role: "AXTab", frame: [10, 90, 80, 30]),
        ])
        let movedResult = DesktopActionExecutor.resolveMovedControl(
            ref: 3, original: baseline, current: obs,
            originalScope: scope(), currentScope: scope(), isCovered: { false }
        )
        let expectedMoved = AXElementSnapshot(
            ref: 3, role: "AXButton", label: "Show Sidebar",
            frame: [200, 50, 80, 30], enabled: true, focused: false, ambiguous: false
        )
        #expect(movedResult == .success(expectedMoved))

        // Human verification marker stops safely.
        let humanNodes = [
            Node(0, "AXWindow", "Main", children: [1, 2]),
            Node(1, "AXButton", "Show Sidebar", parent: 0),
            Node(2, "AXStaticText", "Verify you are human", parent: 0),
        ]
        #expect(build(humanNodes) == nil)

        // Secure/blocked field stops safely.
        let secureNodes = [
            Node(0, "AXWindow", "Main", children: [1, 2]),
            Node(1, "AXButton", "Show Sidebar", parent: 0),
            Node(2, "AXSecureTextField", "Password", parent: 0),
        ]
        #expect(build(secureNodes) == nil)

        // Disallowed text (e.g. secret token) stops safely in general mode.
        let secretNodes = [
            Node(0, "AXWindow", "Main", children: [1, 2]),
            Node(1, "AXButton", "Show Sidebar", parent: 0),
            Node(2, "AXButton", "sk-1234567890abcdef1234567890", parent: 0),
        ]
        #expect(build(secretNodes, general: true) == nil)

        // Truncated control count stops safely.
        #expect(build(cleanNodes, controlLimit: 2) == nil)
    }

    @MainActor @Test func movedRadioTabKeepsRawRoleInSnapshotsAndWireRoleInObservation() {
        struct Node: Hashable {
            let id: Int
            let role: String
            let subrole: String
            let label: String
            let frame: CGRect
            let parent: Int?
            let children: [Int]
        }
        let nodes = [
            Node(id: 0, role: "AXWindow", subrole: "", label: "Main",
                 frame: CGRect(x: 0, y: 0, width: 800, height: 600), parent: nil, children: [1, 2]),
            Node(id: 1, role: "AXButton", subrole: "", label: "Back",
                 frame: CGRect(x: 10, y: 10, width: 80, height: 30), parent: 0, children: []),
            Node(id: 2, role: "AXRadioButton", subrole: "AXTabButton", label: "Details",
                 frame: CGRect(x: 180, y: 50, width: 90, height: 30), parent: 0, children: []),
        ]
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let traversal = AXTraversal(nodes: nodes, status: .complete)
        let reader = AXNodeReader<Node>(
            text: { node, attr in
                switch attr {
                case "AXRole": node.role
                case "AXSubrole": node.subrole
                case "AXTitle", "AXDescription": node.label
                default: ""
                }
            },
            frame: { $0.frame },
            parent: { $0.parent.flatMap { byID[$0] } },
            children: { node, _ in (node.children.compactMap { byID[$0] }, .complete) },
            acceptsText: { _ in false }
        )
        let found = AXWindowScan(traversal, root: nodes.first, bundle: "test.editor",
                                 general: true, reader: reader, label: { $0.label })
        var unshaped: [Int: AXElementSnapshot] = [:]
        let current = DesktopActionExecutor.reidentificationObservation(
            from: found, traversalStatus: .complete, layerStatus: .complete,
            bundle: "test.editor", scopeID: identity, layerRole: nil,
            general: true, controlLimit: 160,
            roleOf: { $0.role }, subroleOf: { $0.subrole },
            rawLabelOf: { $0.label }, displayLabelOf: { $0 },
            frameOf: { $0.frame }, enabledOf: { _ in true },
            focusedOf: { _ in false }, presentationStateOf: { _, _ in nil },
            referenceFor: { node, _, _ in node.id },
            recordUnshaped: { unshaped[$0.ref] = $0 }
        )
        let original = scan([
            button(1, "Back", frame: [10, 10, 80, 30]),
            button(2, "Details", role: "AXTab", frame: [10, 50, 90, 30]),
        ])
        let resolved = DesktopActionExecutor.resolveMovedControl(
            ref: 2, original: original, current: current,
            originalScope: scope(), currentScope: scope(), isCovered: { false }
        )
        #expect(resolved == .success(AXElementSnapshot(
            ref: 2, role: "AXTab", label: "Details",
            frame: [180, 50, 90, 30], enabled: true, focused: false, ambiguous: false
        )))
        #expect(unshaped[2]?.role == "AXRadioButton")
        #expect(unshaped[2]?.frame == [180, 50, 90, 30])
    }
}
