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
}
