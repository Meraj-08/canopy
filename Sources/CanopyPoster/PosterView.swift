import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class Studio: ObservableObject {
    @Published var title = "Nightfall"
    @Published var subtitle = ""
    @Published var picture: NSImage?
    @Published var subject: NSImage?
    @Published var preview: NSImage?
    @Published var message = ""
    @Published var busy = false
    @Published var tab = "Subject"
    @Published var face = "HelveticaNeue-Bold"
    @Published var tracking: CGFloat = 0
    @Published var scale: CGFloat = 1
    @Published var horizontal: CGFloat = 0
    @Published var vertical: CGFloat = 0
    @Published var lighting = true
    let faces = NSFontManager.shared.availableFonts.sorted()
    private var job: Task<CGImage, Error>?
    private var pending: Task<Void, Never>?

    var poster: Poster {
        var result = Poster(title, picture: picture)
        result.subject = subject
        result.subtitle = subtitle
        result.face = face
        result.tracking = tracking
        result.scale = scale
        result.horizontal = horizontal
        result.vertical = vertical
        result.lighting = lighting
        return result
    }

    func refresh() {
        message = ""
        do {
            let rep = try poster.render()
            let image = NSImage(size: rep.size)
            image.addRepresentation(rep)
            preview = image
        } catch { message = error.localizedDescription }
    }

    func cancel() {
        job?.cancel()
        pending?.cancel()
    }

    func addSubject(capture: Bool) {
        guard !busy else { return }
        var source: URL?
        if capture {
            // Only Canopy.app asks for permissions, from its Setup window.
            guard CGPreflightScreenCaptureAccess() else {
                message = SubjectError.untrusted.localizedDescription
                return
            }
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            source = url
        }
        busy = true
        message = "Isolating the foreground locally…"
        let window = capture ? NSApp.keyWindow : nil
        window?.orderOut(nil)
        let work = Task.detached(priority: .userInitiated) { [source] in
            let image = try source.map(Subject.load) ?? Subject.capture()
            try Task.checkCancellation()
            return try Subject.cutout(image)
        }
        job = work
        pending = Task {
            defer {
                busy = false
                pending = nil
                job = nil
                window?.makeKeyAndOrderFront(nil)
            }
            do {
                let isolated = try await work.value
                try Task.checkCancellation()
                subject = NSImage(cgImage: isolated, size: NSSize(width: isolated.width, height: isolated.height))
                scale = 1
                horizontal = 0
                vertical = 0
                refresh()
            } catch {
                message = Task.isCancelled ? "Cancelled." : error.localizedDescription
            }
        }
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

    private func field(_ title: String, _ binding: Binding<String>) -> some View {
        TextField(title, text: Binding(get: { binding.wrappedValue }, set: {
            binding.wrappedValue = String($0.prefix(24))
            studio.refresh()
        }))
    }

    private func slider(_ title: String, _ binding: Binding<CGFloat>, _ range: ClosedRange<CGFloat>) -> some View {
        HStack {
            Text(title).font(.caption).frame(width: 58, alignment: .leading)
            Slider(value: binding, in: range).accessibilityLabel(title)
                .onChange(of: binding.wrappedValue) { _, _ in studio.refresh() }
        }
    }

    @ViewBuilder private var tools: some View {
        if studio.tab == "Subject" {
            HStack {
                Button("Cut out photo…") { studio.addSubject(capture: false) }
                Button(studio.subject == nil ? "Capture…" : "Retake…") { studio.addSubject(capture: true) }
            }
            Text("Drag around a permitted subject. Esc cancels capture. Vision removes the background on this Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if studio.subject != nil {
                slider("Size", $studio.scale, 0.25...2.5)
                slider("Across", $studio.horizontal, -550...550)
                slider("Height", $studio.vertical, -800...650)
                Button("Remove subject") { studio.subject = nil; studio.refresh() }
            }
        } else if studio.tab == "Scene" {
            Button("Choose background…", action: studio.choose)
            if studio.picture != nil {
                Button("Restore city") { studio.picture = nil; studio.refresh() }
            }
            Toggle("Blue and orange lighting", isOn: $studio.lighting)
                .onChange(of: studio.lighting) { _, _ in studio.refresh() }
            Text("The background fills the canvas. Wide images are cropped at the sides.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            field("Title", $studio.title)
            field("Second line (optional)", $studio.subtitle)
            Picker("Font", selection: $studio.face) {
                ForEach(studio.faces, id: \.self) { Text($0).tag($0) }
            }.labelsHidden().frame(maxWidth: 232)
                .onChange(of: studio.face) { _, _ in studio.refresh() }
            slider("Spacing", $studio.tracking, -70...160)
            Text("Choose any installed font, including Bungee if available.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Group {
                if let preview = studio.preview {
                    Image(nsImage: preview).resizable().scaledToFit()
                        .accessibilityLabel("Poster preview, \(studio.poster.title)")
                } else { ProgressView() }
            }
            .frame(width: 250, height: 375)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 9) {
                Text("Poster studio").font(.title2.bold())
                Picker("Tools", selection: $studio.tab) {
                    ForEach(["Subject", "Scene", "Title"], id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                tools
                Spacer(minLength: 0)
                Text(studio.message).font(.caption).lineLimit(3)
                Divider()
                HStack {
                    Button("Save PNG…", action: studio.save).buttonStyle(.borderedProminent)
                    Button("Photoshop…", action: studio.project)
                }
                Text("1,200 × 1,800 px. In Photoshop choose File → Scripts → Browse and open Create Poster.jsx.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(width: 246, height: 450, alignment: .topLeading)
                .disabled(studio.busy)
        }
        .onAppear(perform: studio.refresh)
        .onDisappear(perform: studio.cancel)
    }
}
