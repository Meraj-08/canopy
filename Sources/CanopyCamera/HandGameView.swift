import SwiftUI
import AVFoundation

private struct Preview: NSViewRepresentable {
    let camera: HandCamera

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: camera.session)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        camera.start()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
final class GameModel: ObservableObject {
    private static let readyMessage = "Face your palm toward the camera. Spread raised fingers and hold still."

    @Published var camera: HandCamera?
    @Published var score = Score()
    @Published var message = "Show one hand to play. Video stays on this Mac."
    @Published var countdown: Int?
    @Published var hand: Throw?
    @Published var fingerCount: Int?
    @Published var reveal: Throw?
    private var counts = StableWindow<Int>()

    var observation: String {
        let gesture = hand?.rawValue.capitalized
        guard let fingerCount else { return gesture ?? "Show one hand" }
        let number = fingerCount == 1 ? "1 finger" : "\(fingerCount) fingers"
        return [number, gesture].compactMap { $0 }.joined(separator: " · ")
    }

    @Published var ready = false
    @Published var requesting = false
    private var samples = PoseWindow()
    private var runID = UUID()
    private var round: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var lastFrame = ContinuousClock.now

    func enable() {
        guard !requesting, camera == nil else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil else {
            message = "Open the bundled Canopy.app to enable the camera."
            return
        }
        requesting = true
        message = "Waiting for camera access…"
        let id = runID
        Task { [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, runID == id else { return }
            requesting = false
            guard granted else {
                message = "Allow Canopy in System Settings → Privacy & Security → Camera."
                return
            }
            message = "Starting camera…"
            lastFrame = .now
            camera = HandCamera { [weak self] event in
                guard let self, self.runID == id else { return }
                switch event {
                case .failed(let reason):
                    self.stop(reason)
                case .observation(let reading, let time):
                    self.lastFrame = time
                    self.samples.observe(reading?.move, at: time)
                    self.counts.observe(reading?.count, at: time)
                    let count = self.counts.stable(at: .now)
                    if self.fingerCount != count { self.fingerCount = count }
                    let stable = self.samples.stable(at: .now)
                    if self.hand != stable { self.hand = stable }
                    if !self.ready {
                        self.ready = true
                        self.message = Self.readyMessage
                    }
                }
            }
            watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, self.runID == id else { return }
                    if self.lastFrame.duration(to: .now) > .milliseconds(300) {
                        if self.fingerCount != nil { self.fingerCount = nil }
                        if self.hand != nil { self.hand = nil }
                    }
                    if self.lastFrame.duration(to: .now) > .seconds(6) {
                        self.stop("No camera frames. Check the camera and try again.")
                        return
                    }
                }
            }
        }
    }

    func play() {
        guard ready, countdown == nil else { return }
        // Commit the random move before the player's final gesture can be observed.
        let opponent = Throw.allCases.randomElement()!
        let id = runID
        round?.cancel()
        reveal = nil
        countdown = 3
        message = "Canopy has chosen. Hold your move."
        round = Task { [weak self] in
            for tick in (1...3).reversed() {
                guard !Task.isCancelled else { return }
                self?.countdown = tick
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard let self, runID == id else { return }
            countdown = nil
            reveal = opponent
            guard let move = samples.stable(at: .now) else {
                message = "No clear gesture. Try again with one hand in view."
                return
            }
            let result = score.play(move, against: opponent)
            message = "\(result) · You played \(move.rawValue) · Canopy played \(opponent.rawValue)"
        }
    }

    func resetScore() {
        guard countdown == nil else { return }
        score = Score()
        guard reveal != nil else { return }
        reveal = nil
        message = Self.readyMessage
    }

    func stop(_ reason: String = "Camera off. Video stays on this Mac.") {
        runID = UUID()
        round?.cancel()
        watchdog?.cancel()
        camera?.stop()
        camera = nil
        ready = false
        requesting = false
        countdown = nil
        samples = PoseWindow()
        hand = nil
        counts = StableWindow<Int>()
        fingerCount = nil
        reveal = nil
        message = reason
    }
}

public struct HandGameView: View {
    @StateObject private var model = GameModel()

    public init() {}

    public var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Rock, paper, scissors").font(.headline)
                Spacer()
                Text("You \(model.score.player)  ·  Canopy \(model.score.computer)  ·  Draws \(model.score.draws)")
                    .monospacedDigit().font(.callout)
            }
            ZStack {
                Color.black
                if let camera = model.camera {
                    Preview(camera: camera).id(ObjectIdentifier(camera))
                } else {
                    Image(systemName: "hand.raised.fill").font(.system(size: 48)).foregroundStyle(.white.opacity(0.45))
                }
                if let tick = model.countdown {
                    Text("\(tick)").font(.largeTitle.bold()).foregroundStyle(.white)
                        .frame(width: 56, height: 56).background(.black.opacity(0.65), in: Circle())
                        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if let reveal = model.reveal {
                    VStack(spacing: 0) {
                        Text("GO!").font(.headline.bold()).foregroundStyle(.white)
                        Text(reveal.emoji).font(.system(size: 76))
                            .accessibilityLabel("Canopy played " + reveal.rawValue)
                    }
                    .padding(6).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
                    .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if model.ready {
                    Text(model.observation)
                        .padding(.horizontal, 12).padding(.vertical, 6).foregroundStyle(.white)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }.frame(minHeight: 140, maxHeight: 264).clipShape(RoundedRectangle(cornerRadius: 14))
            Text(model.message).font(.callout).multilineTextAlignment(.center).frame(minHeight: 34)
            HStack {
                if model.camera != nil || model.requesting {
                    Button("Stop camera") { model.stop() }
                    Button(model.reveal == nil ? "Play round" : "Play again") { model.play() }.buttonStyle(.borderedProminent)
                        .disabled(!model.ready || model.countdown != nil)
                } else {
                    Button("Enable camera") { model.enable() }.buttonStyle(.borderedProminent)
                }
                Button("Reset score") { model.resetScore() }.disabled(model.countdown != nil)
            }
        }
        .onDisappear { model.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            if model.camera != nil { model.stop() }
        }
    }
}
