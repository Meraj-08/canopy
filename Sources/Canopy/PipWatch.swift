import CanopyBrainClient
import Foundation
import SwiftUI

enum PipWatchKind: String, CaseIterable, Sendable {
    case export = "Export", download = "Download", build = "Build"

    enum Signal: Hashable, Sendable { case running, completed, failed }

    // Whole native labels only. Never interpret a log, document, command or percentage as success.
    func signal(_ label: String) -> Signal? {
        guard label.utf8.count <= 96 else { return nil }
        var text = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["...", "…", "."] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
            break
        }
        let noun = rawValue.lowercased()
        let verb = self == .build ? "building" : noun + "ing"
        if text == verb || text == noun + " in progress" || text == noun + " started" { return .running }
        if text.hasPrefix(verb + " "), text.hasSuffix("%") {
            let number = text.dropFirst(verb.count + 1).dropLast()
            if let n = Int(number), (0...100).contains(n), String(n) == number { return .running }
        }
        if ["complete", "completed", "finished", "succeeded"].contains(where: { text == noun + " " + $0 }) {
            return .completed
        }
        return text == noun + " failed" ? .failed : nil
    }

    func result(_ signal: Signal, hints: Bool) -> String {
        let status = signal == .failed ? "failed" : "finished"
        let message = "The window reports that the \(rawValue.lowercased()) \(status)."
        guard hints else { return message }
        let hint = switch (self, signal) {
        case (.build, .failed): "Check the first error in the build log."
        case (.build, _): "Check the test results separately."
        case (.download, .failed): "Check your connection and available space."
        case (.download, _): "Check the file and its source before opening it."
        case (.export, .failed): "Check the destination and available space."
        case (.export, _): "Preview the exported file before sharing it."
        }
        return message + " " + hint
    }
}

@MainActor
final class PipWatchController: ObservableObject {
    enum Phase: Equatable {
        case closed, choosing(String), watching(PipWatchKind), notice(String)
    }

    @Published private(set) var phase: Phase = .closed
    private var target: DesktopTarget?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private let now: () -> ContinuousClock.Instant
    private let wait: @MainActor () async throws -> Void
    typealias Read = @MainActor (DesktopTarget, PipWatchKind) async -> PipWatchReading?
    private let read: Read
    private let observeFocus: PipWatchFocus.Install

    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         wait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(3)) },
         observeFocus: @escaping PipWatchFocus.Install = PipWatchFocus.install,
         read: @escaping Read = { target, kind in
             guard let window = target.window else { return nil }
             return await PipWatchReader(pid: target.pid, window: .init(window), kind: kind).sample()
         }) {
        self.now = now
        self.wait = wait
        self.observeFocus = observeFocus
        self.read = read
    }

    deinit { task?.cancel() }

    func dismiss() {
        task?.cancel()
        task = nil
        generation = UUID()
        target = nil
        phase = .closed
    }

    private func finish(_ message: String) {
        dismiss()
        phase = .notice(message)
    }

    func prepare(_ candidate: DesktopTarget?) {
        dismiss()
        guard let candidate, candidate.window != nil else {
            finish("Focus an accessible app window outside Canopy. Watch is off in Private mode and during tasks.")
            return
        }
        target = candidate
        phase = .choosing(candidate.bundle)
    }

    @discardableResult
    func start(_ kind: PipWatchKind, hints: Bool,
               current: @escaping @MainActor () -> DesktopTarget?) -> Task<Void, Never>? {
        guard case .choosing = phase, let target else { return nil }
        guard current() == target else { dismiss(); return nil }
        let token = generation
        guard let removeObserver = observeFocus(target.pid, { [weak self] in
            if self?.generation == token { self?.dismiss() }
        }) else {
            finish("Watch unavailable. This app must report focused window changes.")
            return nil
        }
        phase = .watching(kind)
        let end = now() + .seconds(600)
        task = Task { [weak self, wait] in
            defer { removeObserver() }
            var anchor: PipWatchHandle?
            var previous = end - .seconds(600)
            while !Task.isCancelled {
                guard let tick = self?.now() else { return }
                guard let next = await self?.poll(kind, target: target, token: token, anchor: anchor,
                                                  end: end, previous: previous, hints: hints, current: current) else { return }
                previous = tick
                anchor = next
                do { try await wait() } catch { return }
            }
        }
        return task
    }

    private func poll(_ kind: PipWatchKind, target: DesktopTarget, token: UUID, anchor: PipWatchHandle?,
                      end: ContinuousClock.Instant, previous: ContinuousClock.Instant, hints: Bool,
                      current: @MainActor () -> DesktopTarget?) async -> PipWatchHandle? {
        guard generation == token, !Task.isCancelled else { return nil }
        guard now() < end else { finish("Watch expired after 10 minutes."); return nil }
        guard current() == target else { dismiss(); return nil }
        let started = now()
        guard started - previous < .seconds(8) else {
            finish("Watch stopped after a gap in observations.")
            return nil
        }
        let reading = await read(target, kind)
        guard generation == token, !Task.isCancelled else { return nil }
        guard current() == target else { dismiss(); return nil }
        guard now() < end else { finish("Watch expired after 10 minutes."); return nil }
        guard now() - started < .seconds(2), let reading,
              anchor == nil || reading.handle == anchor else {
            finish("Watch stopped. Keep one accessible \(kind.rawValue.lowercased()) status in view.")
            return nil
        }
        if reading.signal == .running { return reading.handle }
        guard anchor != nil else {
            finish("Start watching while the \(kind.rawValue.lowercased()) is in progress.")
            return nil
        }
        finish(kind.result(reading.signal, hints: hints))
        return nil
    }
}

struct PipWatchPanel: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var watch: PipWatchController
    private typealias ViewState = SwiftUI.State<PipWatchKind>
    @ViewState private var kind = PipWatchKind.export
    @AppStorage("canopy.pip.watchHints") private var hints = false

    var body: some View {
        switch watch.phase {
        case .closed: EmptyView()
        case .choosing(let bundle):
            VStack(alignment: .leading, spacing: 6) {
                Text("Watch the focused window · \(bundle)").fontWeight(.medium)
                Text("Pip reads accessible status labels locally for up to 10 minutes. Keep this panel open and the same window in front.")
                Picker("Watch", selection: $kind) {
                    ForEach(PipWatchKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                Toggle("Include next-step hints for watches on this Mac", isOn: $hints)
                HStack {
                    Button("Start watching") { [weak session] in
                        watch.start(kind, hints: hints) { [weak session] in session?.pipWatchTarget() }
                    }
                    Button("Cancel") { watch.dismiss() }
                }
            }.font(.callout)
        case .watching(let kind):
            HStack {
                Label("Watching \(kind.rawValue.lowercased()) · 10 min limit", systemImage: "eye")
                Spacer()
                Button("Stop watching") { watch.dismiss() }
            }
        case .notice(let message):
            HStack {
                Text(verbatim: message).font(.callout)
                Spacer()
                Button("Dismiss") { watch.dismiss() }
            }
        }
    }
}
