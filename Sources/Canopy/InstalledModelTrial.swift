import Darwin
import Foundation

enum InstalledModelTrial {
    static let flag = "--canopy-installed-model-trial-v1"

    /// nil means ordinary startup. A bad trial invocation must never fall through to the UI.
    static func launch(arguments: [String], bundle: Bundle) -> Int32? {
        guard arguments.dropFirst().contains(flag) else { return nil }
        guard arguments.count == 2, bundle.bundleIdentifier == "dev.canopy.Canopy",
              bundle.executableURL?.lastPathComponent == "Canopy",
              let resources = bundle.resourceURL,
              let command = command(resources: resources) else { return 2 }

        // Replace this process so the harness timeout also terminates inference.
        var argv = command.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard !argv.dropLast().contains(where: { $0 == nil }) else { return 2 }
        _ = execv(command[0], &argv)
        return 2
    }

    static func command(resources: URL) -> [String]? {
        let root = resources.resolvingSymlinksInPath()
        let python = root.appending(path: "python/bin/python3").resolvingSymlinksInPath()
        let source = root.appending(path: "brain/src")
        let module = source.appending(path: "canopy_brain/installed_trial.py").resolvingSymlinksInPath()
        guard python.path.hasPrefix(root.path + "/"), module.path.hasPrefix(root.path + "/"),
              FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: module.path) else { return nil }
        return [
            python.path, "-I", "-B", "-c",
            "import sys; sys.path.insert(0, sys.argv[1]); from canopy_brain.installed_trial import main; sys.exit(main())",
            source.path
        ]
    }
}
