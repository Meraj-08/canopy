import AVFoundation
import Vision

/// Configure, start, stop and process frames on one serial queue. The session
/// is also attached to a main-thread preview layer before starting capture.
final class HandCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case observation(HandReading?, ContinuousClock.Instant)
        case failed(String)
    }

    let session = AVCaptureSession()
    private let frames = DispatchQueue(label: "dev.canopy.hand-camera", qos: .userInitiated)
    private let report: @MainActor @Sendable (Event) -> Void
    private let pose = VNDetectHumanHandPoseRequest()
    private let output = AVCaptureVideoDataOutput()
    private var lastFrame: ContinuousClock.Instant?

    init(report: @escaping @MainActor @Sendable (Event) -> Void) {
        self.report = report
        super.init()
        pose.maximumHandCount = 2
    }

    func start() {
        frames.async { [self] in
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                fail("No camera available. Connect a camera and try again.")
                return
            }
            if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
            session.addInput(input)
            guard session.canAddOutput(output) else {
                fail("Camera video output is unavailable.")
                return
            }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frames)
            session.addOutput(output)
            session.startRunning()
            if !session.isRunning { fail("Camera could not start. Check access and try again.") }
        }
    }

    func stop() {
        frames.async { [self] in
            output.setSampleBufferDelegate(nil, queue: nil)
            if session.isRunning { session.stopRunning() }
        }
    }

    private func fail(_ message: String) {
        Task { @MainActor [report] in report(.failed(message)) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let time = ContinuousClock.now
        if let lastFrame, lastFrame.duration(to: time) < .milliseconds(60) { return }
        lastFrame = time
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        do {
            try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([pose])
            let hand = try classify(buffer)
            Task { @MainActor [report] in report(.observation(hand, time)) }
        } catch {
            fail("Hand tracking failed. Restart the camera to try again.")
        }
    }

    private func classify(_ buffer: CVPixelBuffer) throws -> HandReading? {
        guard let hands = pose.results, hands.count == 1 else { return nil }
        let landmarks = try hands[0].recognizedPoints(.all)
        typealias Joint = VNHumanHandPoseObservation.JointName
        func point(_ name: Joint) -> CGPoint? {
            guard let p = landmarks[name], p.confidence >= 0.5 else { return nil }
            return VNImagePointForNormalizedPoint(p.location, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        }
        guard let wrist = point(.wrist) else { return nil }
        let joints: [(Joint, Joint, Joint)] = [
            (.indexMCP, .indexPIP, .indexTip), (.middleMCP, .middlePIP, .middleTip),
            (.ringMCP, .ringPIP, .ringTip), (.littleMCP, .littlePIP, .littleTip)
        ]
        let fingers = joints.compactMap { base, middle, tip -> Finger? in
            guard let a = point(base), let b = point(middle), let c = point(tip) else { return nil }
            return Finger(base: a, middle: b, tip: c)
        }
        var thumb: Finger?
        if let base = point(.thumbMP), let middle = point(.thumbIP), let tip = point(.thumbTip) {
            thumb = Finger(base: base, middle: middle, tip: tip)
        }
        return HandReading(fingers, thumb: thumb, wrist: wrist)
    }
}
