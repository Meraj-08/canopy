import Foundation
import Testing
@testable import Canopy

@Suite("Headless installed planner trial")
struct InstalledModelTrialTests {
    @Test func onlyTheTrialFlagInterceptsStartup() {
        let flag = InstalledModelTrial.flag
        #expect(InstalledModelTrial.launch(arguments: ["Canopy"], bundle: .main) == nil)
        #expect(InstalledModelTrial.launch(arguments: ["Canopy", "--canopy-production-e2e", "config"], bundle: .main) == nil)
        #expect(InstalledModelTrial.launch(arguments: ["Canopy", flag, "extra"], bundle: .main) == 2)
        #expect(InstalledModelTrial.launch(arguments: ["Canopy", flag], bundle: .main) == 2)
    }

    @Test func onlyTheBundledRuntimeAndModuleAreEligible() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let python = root.appending(path: "python/bin/python3")
        let module = root.appending(path: "brain/src/canopy_brain/installed_trial.py")
        for file in [python, module] {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data().write(to: module)
        #expect(InstalledModelTrial.command(resources: root) == nil)
        try manager.createSymbolicLink(atPath: python.path, withDestinationPath: "/bin/sh")
        #expect(InstalledModelTrial.command(resources: root) == nil)
        try manager.removeItem(at: python)
        try Data().write(to: python)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        let command = try #require(InstalledModelTrial.command(resources: root))
        #expect(command.first == python.resolvingSymlinksInPath().path)
        #expect(Array(command[1...3]) == ["-I", "-B", "-c"])
        #expect(command.last == root.resolvingSymlinksInPath().appending(path: "brain/src").path)
    }
}
