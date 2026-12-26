import CryptoKit
import Foundation
import Security

/// Only an installed, Developer ID signed Canopy can hand off an automatic
/// update. Use the running code's team, never a value supplied by the feed.
struct UpdateInstaller {
    let launch: (_ tag: String) throws -> Void

    static func verifiedScript(at helper: URL, digest: String) throws -> String {
        let data = try Data(contentsOf: helper)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
              let script = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return script
    }

    static func installed() -> UpdateInstaller? {
        let app = Bundle.main.bundleURL
        let directory = app.deletingLastPathComponent()
        let helper = app.appending(path: "Contents/Resources/install.sh")
        let files = FileManager.default
        guard app.lastPathComponent == "Canopy.app",
              !app.path.hasPrefix("/Volumes/"), !app.path.contains("/AppTranslocation/"),
              files.isWritableFile(atPath: directory.path),
              files.isReadableFile(atPath: helper.path) else { return nil }

        var running: SecCode?
        var file: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        let policy = """
        anchor apple generic and identifier "dev.canopy.Canopy" and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecRequirementCreateWithString(policy as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(running, .noNetworkAccess, requirement) == errSecSuccess,
              SecCodeCopyStaticCode(running, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signed = info as? [String: Any],
              let plist = signed[kSecCodeInfoPList as String] as? [String: Any],
              let digest = plist["CanopyInstallerSHA256"] as? String,
              let team = signed[kSecCodeInfoTeamIdentifier as String] as? String,
              team.wholeMatch(of: /[A-Z0-9]{10}/) != nil else { return nil }

        return UpdateInstaller { tag in
            // Execute the exact bytes authenticated by the signed Info.plist,
            // without reopening the resource or inheriting test overrides.
            let script = try verifiedScript(at: helper, digest: digest)
            let process = Process()
            process.executableURL = URL(filePath: "/bin/bash")
            process.arguments = ["-c", script, "canopy-update", "--after-quit", String(ProcessInfo.processInfo.processIdentifier),
                                 "--team-id", team, "--version", tag, "--install-dir", directory.path]
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": files.homeDirectoryForCurrentUser.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
    }
}
