import AVFoundation
import CoreVideo
import Foundation
import OSLog

struct TrackedFrame {
    let pixels: CVPixelBuffer
    let region: EyeRegion?

    init(_ pixels: CVPixelBuffer, detectEyes: Bool) {
        self.pixels = pixels
        region = detectEyes ? (try? EyeRegion.detect(pixels)) : nil
    }
}

final class CaptureController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Event {
        case running
        case statistics(Double, Bool)
        case stopped
        case failed(String)
    }

    private struct PendingFrame {
        let output: AVCaptureOutput
        let frame: TrackedFrame
        let receivedAt: TimeInterval
    }

    private let queue = DispatchQueue(label: "local.eyecontact.processing", qos: .userInitiated)
    private let visionQueue = DispatchQueue(label: "local.eyecontact.capture", qos: .userInitiated)
    private let frameLock = NSLock()
    private var pendingFrame: PendingFrame?
    private var frameTaskScheduled = false
    private var detectEyes = false
    // Only accessed on the capture delegate queue.
    private var lastFrame = 0.0
    private let resources: URL
    private let event: (Event) -> Void
    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var runtimeObserver: NSObjectProtocol?
    private var pipeline: FramePipeline?
    private var writer: VirtualCameraWriter?
    private var enabled = false
    private var correctionFlow: CorrectionFlow = .optimized
    private var correctionOptions = CorrectionOptions()
    private var frames = 0
    private var lastReport = 0.0
    private var loggedFrame = false
    private let logger = Logger(subsystem: "local.nveye2mac.EyeContact", category: "Camera")

    init(resources: URL, event: @escaping (Event) -> Void) {
        self.resources = resources
        self.event = event
    }

    static func cameras() -> [AVCaptureDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        )
        let excluded = Set(CMIODevice.devices().filter { $0.streams.contains { $0.direction == 0 } }
            .map { $0.uid.lowercased() })
        return discovery.devices.filter { !excluded.contains($0.uniqueID.lowercased()) }
    }

    func setCorrectionEnabled(_ enabled: Bool) {
        queue.async { [self] in
            if !enabled { pipeline?.resetTracking() }
            self.enabled = enabled
            updateCaptureDetection()
        }
    }

    func setCorrectionOptions(_ options: CorrectionOptions) {
        queue.async { [self] in correctionOptions = options }
    }

    func setCorrectionFlow(_ flow: CorrectionFlow) {
        queue.async { [self] in
            if session != nil {
                do { try pipeline?.prepare(flow) } catch {
                    fail(error.localizedDescription)
                    return
                }
            }
            correctionFlow = flow
            loggedFrame = false
            pipeline?.resetTracking()
            frameLock.withLock {
                pendingFrame = nil
            }
            updateCaptureDetection()
        }
    }

    private func updateCaptureDetection() {
        let required = enabled && correctionFlow == .optimized && videoOutput != nil
            && (pipeline?.optimizedUsesVision ?? false)
        frameLock.withLock { detectEyes = required }
    }

    func start(deviceID: String, endpoint: CameraEndpoint) {
        queue.async { [self] in
            guard session == nil else { return }
            do {
                guard let device = Self.cameras().first(where: { $0.uniqueID == deviceID }) else {
                    throw MediaError("The selected camera is disconnected.")
                }
                if pipeline == nil { pipeline = try FramePipeline(resources: resources) }
                try pipeline?.prepare(correctionFlow)
                let (capture, output) = try makeSession(device)
                writer = try VirtualCameraWriter(endpoint)
                session = capture
                videoOutput = output
                updateCaptureDetection()
                frames = 0
                loggedFrame = false
                lastReport = ProcessInfo.processInfo.systemUptime
                runtimeObserver = NotificationCenter.default.addObserver(
                    forName: .AVCaptureSessionRuntimeError, object: capture, queue: nil
                ) { [weak self, weak capture] notification in
                    let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?
                        .localizedDescription ?? "The camera session stopped."
                    self?.queue.async { [weak self, weak capture] in
                        guard let self, let capture, self.session === capture else { return }
                        self.fail(message)
                    }
                }
                capture.startRunning()
                guard capture.isRunning else { throw MediaError("The camera did not start.") }
                report(.running)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func makeSession(_ device: AVCaptureDevice) throws -> (AVCaptureSession, AVCaptureVideoDataOutput) {
        let capture = AVCaptureSession()
        capture.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: visionQueue)
        guard capture.canAddInput(input), capture.canAddOutput(output) else {
            throw MediaError("The camera cannot be configured for video capture.")
        }
        capture.addInput(input)
        capture.addOutput(output)
        if capture.canSetSessionPreset(.hd1280x720) { capture.sessionPreset = .hd1280x720 }
        capture.commitConfiguration()
        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
        }), (try? device.lockForConfiguration()) != nil {
            let interval = CMTime(value: 1, timescale: 30)
            device.activeVideoMinFrameDuration = interval
            device.activeVideoMaxFrameDuration = interval
            device.unlockForConfiguration()
        }
        return (capture, output)
    }

    func stop() { queue.async { [self] in close(); report(.stopped) } }

    func shutdown() { queue.sync { close() } }

    private func close() {
        if let runtimeObserver { NotificationCenter.default.removeObserver(runtimeObserver) }
        runtimeObserver = nil
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        videoOutput = nil
        frameLock.withLock {
            detectEyes = false
            pendingFrame = nil
        }
        session?.stopRunning()
        session = nil
        pipeline?.resetTracking()
        writer?.stop()
        writer = nil
    }

    private func fail(_ message: String) {
        logger.error("Camera pipeline failed: \(message, privacy: .public)")
        close()
        report(.failed(message))
    }

    private func report(_ result: Event) {
        DispatchQueue.main.async { [event] in event(result) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixels = sampleBuffer.imageBuffer else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let timestamp = sampleBuffer.presentationTimeStamp.seconds
        let time = timestamp.isFinite ? timestamp : now
        guard time < lastFrame || time - lastFrame >= 0.027 else { return }
        lastFrame = time
        let trackingEnabled = frameLock.withLock { detectEyes }
        let frame = TrackedFrame(pixels, detectEyes: trackingEnabled)
        // A slow inference replaces a waiting frame with a newer one. The pixel
        // buffer and landmarks always travel together.
        let schedule = frameLock.withLock {
            pendingFrame = PendingFrame(output: output, frame: frame, receivedAt: now)
            guard !frameTaskScheduled else { return false }
            frameTaskScheduled = true
            return true
        }
        if schedule { queue.async { [self] in processNextFrame() } }
    }

    private func processNextFrame() {
        let next = frameLock.withLock {
            let next = pendingFrame
            pendingFrame = nil
            if next == nil { frameTaskScheduled = false }
            return next
        }
        guard let next else { return }
        defer { queue.async { [self] in processNextFrame() } }
        guard videoOutput === next.output, let pipeline, let writer else { return }
        let now = ProcessInfo.processInfo.systemUptime
        do {
            let shouldCorrect = enabled && now - next.receivedAt < 0.080
            let result: (CVPixelBuffer, Bool)?
            if correctionFlow == .nvidia && shouldCorrect {
                result = try pipeline.processNative(next.frame.pixels)
            } else if shouldCorrect {
                result = try pipeline.processOptimized(next.frame.pixels, options: correctionOptions,
                                                       visionRegion: next.frame.region)
            } else {
                result = try pipeline.process(next.frame.pixels, region: nil)
            }
            guard let (processed, corrected) = result else { return }
            if try writer.send(processed) {
                frames += 1
                if !loggedFrame {
                    logger.notice("Publishing \(self.correctionFlow.rawValue, privacy: .public) frames to \(writer.endpoint.rawValue, privacy: .public)")
                    loggedFrame = true
                }
            }
            if now - lastReport >= 1 {
                report(.statistics(Double(frames) / (now - lastReport), corrected))
                lastReport = now
                frames = 0
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}
