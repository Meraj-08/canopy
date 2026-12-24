import CanopyBrainClient
import SwiftUI

/// Shared by Settings and onboarding. No lookup or test request on Save.
struct CompatibleServerForm: View {
    static let label = "Compatible server"
    let save: (CompatibleServer, String) -> Bool
    @KitState private var address = ""
    @KitState private var model = ""
    @KitState private var input = ""
    @KitState private var output = ""
    @KitState private var key = ""
    @KitState private var failed = false
    @Environment(\.dismiss) private var dismiss

    private var server: CompatibleServer? {
        guard let read = Double(input), let write = Double(output) else { return nil }
        return CompatibleServer(baseURL: address, model: model, inputPerMillion: read, outputPerMillion: write)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compatible server").font(.canopyTitle)
            Text("Enter the base URL without /chat/completions. Use HTTPS unless the server runs on this Mac.")
            TextField("Base URL", text: $address)
            TextField("Model ID", text: $model)
            Text("Estimated US dollars per million tokens")
            HStack {
                TextField("Input price", text: $input)
                TextField("Output price", text: $output)
            }
            if let server {
                Text("Requests will go to").font(.canopyBody)
                Text(verbatim: server.recipient).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Enter a valid address, model ID and two positive prices.").foregroundStyle(.canopyTextSecondary)
            }
            SecureField("API key for this address", text: $key)
            if failed { Text("Couldn’t save this key. Check the server in Settings before trying again.") }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save key") {
                    guard let server else { return }
                    let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    key = ""
                    if save(server, value) { dismiss() } else { failed = true }
                }.disabled(server == nil || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.canopyPrimary)
            }
        }
        .padding(24).frame(width: 400)
        .background(.canopyCanvas)
        .onChange(of: address) { key = ""; failed = false }
        .onDisappear { key = "" }
    }
}
