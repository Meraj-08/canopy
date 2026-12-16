import Testing
@testable import CanopyDesktop

struct PreflightTests {
    private func check(_ steps: [Intent], installed: Set<MacApp> = Set(MacApp.allCases),
                       running: [MacApp: Int] = [:], front: MacApp? = nil, ax: Bool = true) -> [PreflightFinding] {
        Preflight.check(steps, environment: .init(installed: installed, running: running,
                                                   front: front, accessibility: ax))
    }

    @Test func laterMissingAppsAreReportedBeforeStarting() {
        let findings = check([.trains, .saveResult, .savePDF], installed: [])
        #expect(findings.filter(\.blocked).map(\.index) == [2, 3])
        #expect(findings.contains { $0.message.contains("Canopy/Drafts") })
        #expect(findings.contains { $0.message.contains("Canopy/Exports") })
    }

    @Test func permissionsAreSpecificToTheOperation() {
        let steps: [Intent] = [.open(.textEdit, nil), .inspect(.textEdit), .read(.textEdit),
                               .open(.textEdit, .left), .minimize(.textEdit)]
        let findings = check(steps, ax: false)
        #expect(findings.filter(\.blocked).map(\.index) == [3, 4, 5])
        #expect(check(steps).allSatisfy { !$0.blocked })
    }

    @Test func trackTargetsAcrossOutputsAndWorkspaceChanges() {
        let steps: [Intent] = [.draft("Private text"), .read(.textEdit), .savePDF,
                               .inspect(.preview), .read(.textEdit)]
        let findings = check(steps)
        #expect(findings.filter(\.blocked).map(\.index) == [5])
        #expect(!findings.contains { $0.message.contains("Private text") })
        #expect(check([.game, .inspect(.textEdit)], front: .textEdit).contains { $0.blocked })
        #expect(check([.inspect(.textEdit)], front: .textEdit, ax: false).allSatisfy { !$0.blocked })
    }

    @Test func minimizeRequiresOneRunningTarget() {
        #expect(check([.minimize(.notes)]).contains { $0.blocked })
        #expect(check([.minimize(.notes)], running: [.notes: 2]).contains { $0.blocked })
        #expect(check([.open(.notes, nil), .minimize(.notes)]).allSatisfy { !$0.blocked })
    }

    @Test func networkDisclosuresKeepQueriesOutOfFindings() {
        let steps: [Intent] = [.weather("private"), .route("private"), .video("private"), .trains]
        let findings = check(steps)
        for (offset, host) in ["www.google.com", "www.google.com", "www.youtube.com", "www.ixigo.com"].enumerated() {
            #expect(findings.contains {
                $0.index == offset + 1 && $0.message.contains(host) && $0.message.contains("human check")
            })
        }
        #expect(!findings.contains { $0.message.contains("private") || $0.blocked })
    }

    @Test func searchNeedsPermissionAndDisclosesFieldWrite() {
        let findings = check([.native(.finder, .search("secret"), "")], ax: false)
        #expect(findings.contains { $0.blocked })
        #expect(findings.contains { $0.message.contains("search field") })
        #expect(!findings.contains { $0.message.contains("secret") })
    }
}
