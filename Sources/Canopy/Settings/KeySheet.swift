import CanopyBrainClient
import SwiftUI

struct KeySheet: View {
    typealias Test = @MainActor (APIKeyCandidate, String) async -> String?
    static let companies = ["OpenAI", "Anthropic", "Google", "DeepSeek", APIKeyCandidate.custom]
    let save: Test
    @Environment(\.dismiss) private var dismiss
    @KitState private var chosen: String
    @KitState private var model: String
    @KitState private var address = ""
    @KitState private var input = ""
    @KitState private var output = ""
    @KitState private var secret = ""
    @KitState private var problem: String?
    @KitState private var pending: Task<Void, Never>?

    init(company: String?, save: @escaping Test) {
        let name = company.flatMap { Self.companies.contains($0) ? $0 : nil } ?? Self.companies[0]
        _chosen = .init(initialValue: name)
        _model = .init(initialValue: APIKeyCandidate.models[name]?.first ?? "")
        self.save = save
    }

    private var server: CompatibleServer? {
        guard chosen == APIKeyCandidate.custom else { return nil }
        return CompatibleServer(baseURL: address, model: model, inputPerMillion: Double(input), outputPerMillion: Double(output))
    }

    var body: some View {
        let candidate = APIKeyCandidate(company: chosen, model: model, server: server)
        VStack(alignment: .leading, spacing: 14) {
            Text("Use an API key").font(.canopyTitle)
            VStack(alignment: .leading, spacing: 10) {
                Picker("Provider", selection: $chosen) {
                    ForEach(Self.companies, id: \.self) { Text($0).tag($0) }
                }.onChange(of: chosen) {
                    secret = ""
                    model = APIKeyCandidate.models[chosen]?.first ?? ""
                    problem = nil
                }
                if let options = APIKeyCandidate.models[chosen] {
                    Picker("Model", selection: $model) {
                        ForEach(options, id: \.self) { Text($0).tag($0) }
                    }
                } else {
                    TextField("Server URL (https://example.com/v1)", text: $address)
                        .onChange(of: address) { secret = ""; problem = nil }
                    Text("Use HTTPS or local loopback. Never put a key in the address or model name.")
                    TextField("Exact model ID", text: $model)
                    Text("Estimated USD per million tokens")
                    HStack {
                        TextField("Input price", text: $input)
                        TextField("Output price", text: $output)
                    }
                }
                SecureField("API key", text: $secret)
                if let candidate {
                    Text("Destination").font(.headline)
                    Text(verbatim: candidate.recipient).fixedSize(horizontal: false, vertical: true)
                    Text("Testing sends this key and a fixed test sentence to this provider. It may cost up to $0.01 at the estimated prices. Actual charges may differ.")
                    Text("If the model replies, Canopy will save the key in Keychain, go online and use this model for future tasks. Task text and allowed screen context may be sent and billed.")
                } else {
                    Text("Enter a valid server URL, model and two positive prices.")
                }
            }.disabled(pending != nil)
            Text(pending != nil ? "Testing connection…" : problem ?? "Not tested")
                .foregroundStyle(.canopyTextSecondary)
            HStack {
                Spacer()
                Button("Cancel") { pending?.cancel(); secret = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Test and use") {
                    guard let candidate, pending == nil else { return }
                    SettingsKeyEntry.submit(&secret, company: chosen) { _, key in
                        pending = Task { @MainActor in
                            let error = await save(candidate, key)
                            guard !Task.isCancelled else { return }
                            pending = nil
                            problem = error
                            if error == nil { dismiss() }
                        }
                    }
                }.disabled(pending != nil || candidate == nil || secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.canopyPrimary)
            }
        }
        .padding(24).frame(width: 470).background(.canopyCanvas)
        .onDisappear { pending?.cancel(); secret = "" }
    }
}
