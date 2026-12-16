import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class Studio: ObservableObject {
    @Published var title = "Nightfall"
    @Published var picture: NSImage?
    @Published var preview: NSImage?
    @Published var message = ""
    var poster: Poster { Poster(title, picture: picture) }

    func refresh() {
        message = ""
        do {
            let rep = try poster.render()
            let image = NSImage(size: rep.size)
            image.addRepresentation(rep)
            preview = image
        } catch { message = error.localizedDescription }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            picture = try Poster.read(url)
            refresh()
        } catch { message = error.localizedDescription }
    }

    func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Canopy Poster.png"
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try poster.exportPNG(url)
            message = "PNG saved and verified."
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { message = error.localizedDescription }
    }

    func project() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let script = try poster.exportProject(in: url)
            message = "Project files saved. Run the script in Photoshop."
            NSWorkspace.shared.activateFileViewerSelecting([script])
        } catch { message = error.localizedDescription }
    }
}

public struct PosterView: View {
    @StateObject private var studio = Studio()
    public init() {}

    public var body: some View {
        HStack(alignment: .center, spacing: 18) {
            Group {
                if let preview = studio.preview {
                    Image(nsImage: preview).resizable().scaledToFit()
                        .accessibilityLabel("Poster preview, \(studio.poster.title)")
                } else { ProgressView() }
            }
            .frame(maxWidth: 246, maxHeight: 369)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 12) {
                Text("Poster studio").font(.title2.bold())
                Text("1,200 × 1,800 px").font(.caption.monospaced()).foregroundStyle(.secondary)
                TextField("Poster title", text: $studio.title)
                    .onChange(of: studio.title) { _, text in
                        studio.title = String(text.prefix(24))
                        studio.refresh()
                    }
                Button("Choose image…", action: studio.choose)
                if studio.picture != nil {
                    Button("Restore illustration") {
                        studio.picture = nil
                        studio.refresh()
                    }
                }
                Divider()
                Button("Save PNG…", action: studio.save).buttonStyle(.borderedProminent)
                Button("Export Photoshop project…", action: studio.project)
                Text("In Photoshop, choose File → Scripts → Browse and select Create Poster.jsx. It opens a new document with editable type.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(studio.message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: 220, alignment: .leading)
        }.padding(10).onAppear(perform: studio.refresh)
    }
}
