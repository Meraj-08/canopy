import Foundation

extension BrainLaunchPlan {
    // Match validate_subscription_chain before probing Python or touching a store.
    package var mixesSubscriptionRoutes: Bool {
        let specs = providerChain.components(separatedBy: ",")
        let subscriptions = specs.filter { spec in
            guard let vendor = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first
            else { return false }
            return ["codex-app-server", "codex-acp", "antigravity-acp", "grok-acp", "claude-code"]
                .contains(vendor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return !subscriptions.isEmpty && subscriptions.count != specs.count
    }

    /// Only the explicit planner chain is authorized. Speech, realtime, hints and
    /// Dexter have no independent remote opt-in in a managed launch plan.
    var plannerAccounts: [String] {
        guard !localOnly, !providerChain.isEmpty,
              !arguments.contains("--local-only"),
              let flag = arguments.firstIndex(of: "--provider"),
              arguments.dropFirst(flag + 1).first == providerChain else { return [] }
        var accounts: [String] = []
        for spec in providerChain.components(separatedBy: ",") {
            guard let model = PlannerModelSelection(providerSpec: spec) else { return [] }
            let account: String
            switch model.routeID {
            case "openai": account = "OPENAI_API_KEY"
            case "anthropic": account = "ANTHROPIC_API_KEY"
            case "gemini": account = "GEMINI_API_KEY"
            case "openrouter": account = "OPENROUTER_API_KEY"
            case "ollama", "lmstudio", "vllm": continue
            // Subscription routes cannot mix with API fallbacks in either order.
            // Discard the entire list before the first secret lookup.
            case "codex-app-server", "antigravity-acp", "grok-acp": return []
            default: return []
            }
            if !accounts.contains(account) { accounts.append(account) }
        }
        return accounts
    }
}

extension BrainProcessManager {
    // Build from scratch. Neither child inherits shell configuration, Python
    // hooks, cloud credentials, feature flags or executable search paths.
    static var probeEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1"]
    }

    static func launchEnvironment(plan: BrainLaunchPlan, token: String, secrets: any SecretStoring,
                                  verifiedExternalModelPath: String?) throws -> [String: String] {
        var env = probeEnvironment
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        env["HOME"] = try buffer.withUnsafeMutableBufferPointer { storage in
            guard getpwuid_r(getuid(), &entry, storage.baseAddress!, storage.count, &result) == 0,
                  let directory = result?.pointee.pw_dir, String(cString: directory).hasPrefix("/") else {
                throw BrainProtocolError.invalidEnvelope("Could not locate the local account directory.")
            }
            return String(cString: directory)
        }
        env["PYTHONPATH"] = plan.brainSourcePath
        env["CANOPY_OWNER_TOKEN"] = token
        configureBundledSpeech(in: &env, bundle: Bundle.main.bundleURL,
                               verifiedExternalModelPath: verifiedExternalModelPath, managedVoiceRoutes: true)
        for account in plan.plannerAccounts {
            try Task.checkCancellation()
            if let value = try? secrets.getSecret(for: account),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !value.contains("\0") {
                env[account] = value
            }
        }
        try Task.checkCancellation()
        return env
    }
}
