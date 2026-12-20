import SwiftUI

/// A deliberate, read-only lookup in an isolated embedded browser.
public struct VideoLookupView: View {
    @StateObject private var page = BrowserPage(.video, isPrivateOrIncognito: true, scopedVideoLookup: true)
    @State private var query = ""
    @State private var title = ""
    @State private var operation: Task<Void, Never>?
    @State private var status: String?

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Find a YouTube video").font(.title2.bold())
            Text("Search sends your terms to YouTube. Canopy checks for one exact visible title and asks before opening the result.")
                .foregroundStyle(.secondary)

            TextField("Search terms", text: $query).disabled(operation != nil)
            TextField("Exact video title", text: $title).disabled(operation != nil)
            HStack {
                Button("Search YouTube", action: search)
                    .disabled(operation != nil || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let match = page.videoMatch {
                    Button("Open reviewed result") {
                        perform { await page.checkVideo(opening: match) }
                    }
                    .disabled(operation != nil)
                }
                Button("Stop", action: stop).disabled(operation == nil && page.page == nil)
            }

            if let match = page.verifiedVideo {
                evidence("Video ID and title verified", match: match)
            } else if let match = page.videoMatch {
                evidence("Review the destination", match: match.match)
            } else if let notice = status ?? page.error ?? page.videoStatus {
                Text(notice).textSelection(.enabled)
            } else if operation != nil {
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
        .onChange(of: query) { _, _ in clear() }
        .onChange(of: title) { _, _ in clear() }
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
        guard operation == nil else { return }
        page.reset()
        guard let terms = try? WebJob.video(query).query(),
              let url = WebTarget.video.destination(terms),
              !VideoResult.normalize(title).isEmpty, title.utf16.count <= 512,
              title.rangeOfCharacter(from: .controlCharacters) == nil else {
            status = "Enter short search terms and a valid exact title."
            return
        }
        page.search = terms
        page.videoTitle = title
        perform {
            page.open(url)
            let deadline = ContinuousClock.now.advanced(by: .seconds(35))
            while page.loading || page.page?.isLoading == true {
                guard ContinuousClock.now < deadline else {
                    page.cancel()
                    status = "Search did not finish. Inspect the request before starting a new search."
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            if page.needsCheck {
                status = "YouTube requires a human check. This lookup stopped."
            } else if page.error == nil, page.page?.url != url {
                status = "The search page changed. Canopy stopped without opening a result."
            } else {
                await page.checkVideo(opening: nil)
            }
        }
    }

    private func perform(_ work: @escaping @MainActor () async -> Void) {
        guard operation == nil else { return }
        status = nil
        operation = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await work()
            guard !Task.isCancelled else { return }
            operation = nil
        }
    }

    private func clear() {
        operation?.cancel()
        operation = nil
        page.reset()
        status = nil
    }

    private func stop() {
        clear()
        status = "Lookup stopped."
    }
}
