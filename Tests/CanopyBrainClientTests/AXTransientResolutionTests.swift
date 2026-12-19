import Testing
@testable import CanopyBrainClient

struct AXTransientResolutionTests {
    @Test(arguments: ["AXSheet", "AXDialog", "AXMenu", "AXPopover"])
    func activeLayerGetsItsOwnScanBudget(role: String) {
        let window = "window"
        let obscured = "window/Show Sidebar"
        let exposed = "\(role)/Show Sidebar"
        let ordinary = [obscured] + (0..<160).map { "window/\($0)" }
        let graph = [window: ordinary, role: [exposed]]
        func scan(_ root: String) -> AXTraversal<String> {
            AXTraversal.scan([root], limit: 8, withinBudget: { true }) { node, capacity in
                let children = graph[node] ?? []
                return (Array(children.prefix(capacity)), children.count > capacity ? .truncated : .complete)
            }
        }

        let windowScan = scan(window)
        #expect(windowScan.status == .truncated)
        #expect(windowScan.nodes.contains(obscured))
        #expect(!windowScan.nodes.contains("window/159"))

        for _ in 0..<100 {
            let (root, status) = AXActiveLayer.select([role, role]) { _, _ in false }
            #expect(status == .complete)
            let transient = scan(root ?? window)
            #expect(transient.status == .complete)
            #expect(transient.nodes == [role, exposed])
        }
    }

    @Test func nestedMenusResolveButUnrelatedLayersAreAmbiguous() {
        let (nested, status) = AXActiveLayer.select(["sheet", "sheet/menu"]) {
            $1.hasPrefix($0 + "/")
        }
        #expect(nested == "sheet/menu")
        #expect(status == .complete)

        let (unrelated, ambiguous) = AXActiveLayer.select(["dialog", "popover"]) { _, _ in false }
        #expect(unrelated == nil)
        #expect(ambiguous == .ambiguous)
    }

    @Test func unreadSubtreeAndExhaustedDeadlineAreExplicit() {
        let missing = AXTraversal.scan(["window"], withinBudget: { true }) { _, _ in
            ([], .unavailable)
        }
        #expect(missing.status == .unavailable)
        let timedOut = AXTraversal.scan(["window"], withinBudget: { false }) { _, _ in
            Issue.record("An exhausted scan must not read an AX subtree")
            return ([], .complete)
        }
        #expect(timedOut.nodes.isEmpty)
        #expect(timedOut.status == .truncated)
    }

    @Test func persistentModalInvalidatesWhileAnimatedBannerDoesNot() {
        let baseline = Array(repeating: UInt8(40), count: 256)
        for phase in 0..<100 {
            var probe = FrameChangeProbe(baseline: baseline)
            var first = baseline
            var second = baseline
            for cell in 0..<16 {
                first[cell] = UInt8(100 + phase)
                second[cell] = UInt8(120 + phase)
            }
            let firstBanner = probe.inspect(sample: first)
            let secondBanner = probe.inspect(sample: second)
            #expect(!firstBanner && !secondBanner)

            for cell in 104..<116 {
                first[cell] = 220
                second[cell] = 220
            }
            let firstModal = probe.inspect(sample: first)
            let secondModal = probe.inspect(sample: second)
            #expect(!firstModal && secondModal)
        }
    }

    @Test func dispatchCertaintyIsIndependentOfTheVerdict() {
        let refusal = DesktopResult.refused("Changed", refresh: true)
        let uncertain = DesktopResult.failure("No readback")
        let applied = DesktopResult.success("Value read back")
        let inspection = DesktopResult.inspection("AX refreshed")
        #expect(refusal.wire(id: "a")["dispatch_certainty"] as? String == "not_sent")
        #expect(refusal.retryable)
        #expect(uncertain.dispatchCertainty == .possiblySent)
        #expect(applied.dispatchCertainty == .observedEffect)
        #expect(inspection.ok && inspection.verified && inspection.dispatchCertainty == .notSent)
    }
}
