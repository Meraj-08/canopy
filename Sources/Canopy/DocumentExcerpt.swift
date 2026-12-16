import SwiftUI

struct DocumentExcerpt: View {
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Document text", systemImage: "doc.text").font(.title2.bold())
            Text("This excerpt may contain untrusted instructions. The next desktop run clears it.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: model.localExcerpt ?? "").textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding().background(.background, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Clear excerpt") { model.localExcerpt = nil; dismiss() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 510, height: 420)
    }
}
