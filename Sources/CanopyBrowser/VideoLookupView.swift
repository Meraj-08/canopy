import SwiftUI
import WebKit

@MainActor
private final class VideoLookupForm: ObservableObject {
    @Published var query = ""
    @Published var title = ""
    @Published var operation: Task<Void, Never>?
    @Published var status: String?
}

/// A deliberate, read-only lookup in an isolated embedded browser.
public struct VideoLookupView: View {
    @StateObject private var page = makePage()
    @StateObject private var form = VideoLookupForm()

    // Swift 6.1 crashes lowering BrowserPage's default arguments inside the StateObject autoclosure.
    private static func makePage() -> BrowserPage {
        BrowserPage(.video, isPrivateOrIncognito: true, scopedVideoLookup: true)
    }

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Find a YouTube video").font(.title2.bold())
            Text("Search sends your terms to YouTube. Canopy checks for one exact visible title and asks before opening the result.")
                .foregroundStyle(.secondary)

            TextField("Search terms", text: $form.query).disabled(form.operation != nil)
            TextField("Exact video title", text: $form.title).disabled(form.operation != nil)
            HStack {
                Button("Search YouTube", action: search)
                    .disabled(form.operation != nil || form.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || form.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let match = page.videoMatch {
                    Button("Open reviewed result") {
                        perform { await page.checkVideo(opening: match) }
                    }
                    .disabled(form.operation != nil)
                }
                Button("Stop", action: stop).disabled(form.operation == nil && page.page == nil)
            }

            if let match = page.verifiedVideo {
                evidence("Video ID and title verified", match: match)
            } else if let match = page.videoMatch {
                evidence("Review the destination", match: match.match)
            } else if let notice = form.status ?? page.error ?? page.videoStatus {
                Text(notice).textSelection(.enabled)
            } else if form.operation != nil {
                Text("Checking the page…").foregroundStyle(.secondary)
            }

            if let view = page.page {
                WebSurface(view: view)
                    .frame(minHeight: 220, idealHeight: 290)
                    .disabled(true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(minWidth: 480, idealWidth: 560)
        .onChange(of: form.query) { _, _ in clear() }
        .onChange(of: form.title) { _, _ in clear() }
        .onDisappear(perform: clear)
    }

    private func evidence(_ heading: String, match: VideoResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).font(.headline)
            Text(page.videoTitle)
            Text("Source: " + match.source.absoluteString)
            Text("Destination: " + match.destination.absoluteString)
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private func search() {
        guard form.operation == nil else { return }
        page.reset()
        guard let terms = try? WebJob.video(form.query).query(),
              let url = WebTarget.video.destination(terms),
              !VideoResult.normalize(form.title).isEmpty, form.title.utf16.count <= 512,
              form.title.rangeOfCharacter(from: .controlCharacters) == nil else {
            form.status = "Enter short search terms and a valid exact title."
            return
        }
        page.search = terms
        page.videoTitle = form.title
        perform {
            page.open(url)
            let deadline = ContinuousClock.now.advanced(by: .seconds(35))
            while page.loading || page.page?.isLoading == true {
                guard ContinuousClock.now < deadline else {
                    page.cancel()
                    form.status = "Search did not finish. Inspect the request before starting a new search."
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            if page.needsCheck {
                form.status = "YouTube requires a human check. This lookup stopped."
            } else if page.error == nil, page.page?.url != url {
                form.status = "The search page changed. Canopy stopped without opening a result."
            } else {
                await page.checkVideo(opening: nil)
            }
        }
    }

    private func perform(_ work: @escaping @MainActor () async -> Void) {
        guard form.operation == nil else { return }
        form.status = nil
        form.operation = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await work()
            guard !Task.isCancelled else { return }
            form.operation = nil
        }
    }

    private func clear() {
        form.operation?.cancel()
        form.operation = nil
        page.reset()
        form.status = nil
    }

    private func stop() {
        clear()
        form.status = "Lookup stopped."
    }
}
