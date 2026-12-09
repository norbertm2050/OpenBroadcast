import AVFoundation
import CoreVideo
import Foundation
import OSLog

enum FrameTracking {
    case passthrough
    case vision(EyeRegion?)
    case native(NativeEyeRegion?)
}

struct CameraStatistics {
    let inputFPS: Double
    let outputFPS: Double
    let correctionFPS: Double
    let ageP95: Double?
    let gapP95: Double?
    let missedFrames: Int
    let corrected: Bool

    var summary: String {
        let age = ageP95.map { String(format: "%.0f ms", $0) } ?? "—"
        let gap = gapP95.map { String(format: "%.0f ms", $0) } ?? "—"
        return String(format: "采集 %.1f fps · 输出 %.1f fps · 校正 %.1f fps\n处理帧龄 P95 %@ · 出帧间隔 P95 %@ · 丢帧 %d",
                      inputFPS, outputFPS, correctionFPS, age, gap, missedFrames)
    }
}

final class CaptureController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Event {
        case running
        case recovering
        case statistics(CameraStatistics)
        case stopped
        case failed(String)
    }

    private struct PendingFrame {
        let output: AVCaptureOutput
        let pixels: CVPixelBuffer
        let tracking: FrameTracking
        let receivedAt: TimeInterval
        let capturedAt: TimeInterval
    }

    private struct InputCounts {
        var received = 0
        var replaced = 0
        var dropped = 0
        var lastArrival: TimeInterval = 0
    }

    private struct OutputCounts {
        var accepted = 0
        var corrected = 0
        var skipped = 0
        var lastCorrected = false
        var frameAges = [Double]()
        var frameGaps = [Double]()

        private func p95(_ samples: [Double]) -> Double? {
            guard !samples.isEmpty else { return nil }
            return samples.sorted()[(samples.count - 1) * 95 / 100]
        }

        func statistics(_ input: InputCounts, elapsed: Double) -> CameraStatistics {
            CameraStatistics(inputFPS: Double(input.received) / elapsed,
                             outputFPS: Double(accepted) / elapsed, correctionFPS: Double(corrected) / elapsed,
                             ageP95: p95(frameAges), gapP95: p95(frameGaps),
                             missedFrames: skipped + input.replaced + input.dropped, corrected: lastCorrected)
        }
    }

    private let queue = DispatchQueue(label: "local.eyecontact.processing", qos: .userInitiated)
    private let captureQueue = DispatchQueue(label: "local.eyecontact.capture", qos: .userInitiated)
    private let frameLock = NSLock()
    private var pendingFrame: PendingFrame?
    private var frameTaskScheduled = false
    private var inputCounts = InputCounts()

    // The delegate queue owns tracking, so it can locate the next frame while
    // Core ML and Core Image are working on the current one.
    private var captureOutput: AVCaptureVideoDataOutput?
    private var frontend: NativeGazeFrontend?
    private var trackingEnabled = false
    private var capFrames = false
    private var nextCaptureTime = -Double.infinity

    private let resources: URL
    private let event: (Event) -> Void
    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var runtimeObserver: NSObjectProtocol?
    private var monitor: DispatchSourceTimer?
    private var streamingActivity: NSObjectProtocol?
    private var pipeline: FramePipeline?
    private var pipelineAssets: URL?
    private var pipelineEndpoint: CameraEndpoint?
    private var writer: VirtualCameraWriter?
    private var enabled = false
    private var framing = Framing.original
    private var correctionOptions = CorrectionOptions()
    private var outputCounts = OutputCounts()
    private var lastReport = 0.0
    private var lastPublished = 0.0
    private var recover: (() -> Void)?
    private let diagnostics = CommandLine.arguments.contains("--camera-diagnostics")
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
            self.enabled = enabled
            captureQueue.async { [self] in
                trackingEnabled = enabled
                frontend?.resetTracking()
            }
        }
    }

    func setCorrectionOptions(_ options: CorrectionOptions) {
        queue.async { [self] in correctionOptions = options }
    }

    func setFraming(_ framing: Framing) {
        queue.async { [self] in
            self.framing = framing
            pipeline?.framing = framing
        }
    }

    func start(deviceID: String, endpoint: CameraEndpoint, modelAssets: URL?) {
        queue.async { [self] in
            guard session == nil else { return }
            recover = { [weak self] in self?.open(deviceID: deviceID, endpoint: endpoint, modelAssets: modelAssets) }
            open(deviceID: deviceID, endpoint: endpoint, modelAssets: modelAssets)
        }
    }

    private func open(deviceID: String, endpoint: CameraEndpoint, modelAssets: URL?) {
        do {
            guard let device = Self.cameras().first(where: { $0.uniqueID == deviceID }) else {
                throw MediaError("所选摄像头已断开")
            }
            if pipeline == nil || pipelineAssets != modelAssets || pipelineEndpoint != endpoint {
                let assets = modelAssets ?? resources
                let renderer = try FramePipeline(resources: assets, loadModels: modelAssets != nil,
                                                 outputSize: endpoint.outputSize)
                renderer.framing = framing
                let tracker = modelAssets != nil && !renderer.optimizedUsesVision
                    ? try NativeGazeFrontend(resources: assets) : nil
                pipeline = renderer
                pipelineAssets = modelAssets
                pipelineEndpoint = endpoint
                captureQueue.sync { frontend = tracker }
            }
            let (capture, output, cappedByDevice) = try makeSession(device)
            writer = try VirtualCameraWriter(endpoint)
            session = capture
            videoOutput = output
            captureQueue.sync {
                captureOutput = output
                capFrames = !cappedByDevice
                nextCaptureTime = -Double.infinity
                trackingEnabled = enabled && modelAssets != nil
                frontend?.resetTracking()
            }
            runtimeObserver = NotificationCenter.default.addObserver(
                forName: .AVCaptureSessionRuntimeError, object: capture, queue: nil
            ) { [weak self, weak capture] notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
                self?.queue.async { [weak self, weak capture] in
                    guard let self, let capture, self.session === capture else { return }
                    self.recoverCapture(reason: error?.localizedDescription ?? "摄像头停止响应")
                }
            }
            capture.startRunning()
            guard capture.isRunning else { throw MediaError("摄像头未能启动") }
            streamingActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Publishing live camera video"
            )
            let now = ProcessInfo.processInfo.systemUptime
            outputCounts = OutputCounts()
            lastReport = now
            lastPublished = 0
            frameLock.withLock { inputCounts = InputCounts(lastArrival: now) }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.checkProgress() }
            monitor = timer
            timer.resume()
            report(.running)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func makeSession(_ device: AVCaptureDevice) throws -> (AVCaptureSession, AVCaptureVideoDataOutput, Bool) {
        let capture = AVCaptureSession()
        capture.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: captureQueue)
        guard capture.canAddInput(input), capture.canAddOutput(output) else {
            throw MediaError("无法配置摄像头")
        }
        capture.addInput(input)
        capture.addOutput(output)
        if capture.canSetSessionPreset(.hd1280x720) { capture.sessionPreset = .hd1280x720 }
        capture.commitConfiguration()
        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
        }) {
            if (try? device.lockForConfiguration()) != nil {
                let interval = CMTime(value: 1, timescale: 30)
                device.activeVideoMinFrameDuration = interval
                device.activeVideoMaxFrameDuration = interval
                device.unlockForConfiguration()
                return (capture, output, true)
            }
        }
        return (capture, output, false)
    }

    func stop() { queue.async { [self] in close(); recover = nil; report(.stopped) } }

    func shutdown() { queue.sync { close(); recover = nil } }

    private func close() {
        monitor?.cancel()
        monitor = nil
        if let streamingActivity { ProcessInfo.processInfo.endActivity(streamingActivity) }
        streamingActivity = nil
        if let runtimeObserver { NotificationCenter.default.removeObserver(runtimeObserver) }
        runtimeObserver = nil
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        captureQueue.sync {
            captureOutput = nil
            trackingEnabled = false
            frontend?.resetTracking()
        }
        videoOutput = nil
        frameLock.withLock { pendingFrame = nil }
        session?.stopRunning()
        session = nil
        writer?.stop()
        writer = nil
    }

    private func recoverCapture(reason: String) {
        guard let reopen = recover else { fail(reason); return }
        recover = nil
        logger.notice("Recovering camera: \(reason, privacy: .public)")
        close()
        report(.recovering)
        reopen()
    }

    private func fail(_ message: String) {
        logger.error("Camera pipeline failed: \(message, privacy: .public)")
        close()
        recover = nil
        report(.failed(message))
    }

    private func report(_ result: Event) {
        DispatchQueue.main.async { [event] in event(result) }
    }

    private func checkProgress() {
        guard session != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let input = frameLock.withLock {
            let previous = inputCounts
            inputCounts = InputCounts(lastArrival: previous.lastArrival)
            return previous
        }
        if now - input.lastArrival > 3 {
            recoverCapture(reason: "超过 3 秒没有收到摄像头新帧")
            return
        }
        let statistics = outputCounts.statistics(input, elapsed: now - lastReport)
        report(.statistics(statistics))
        if diagnostics { logger.notice("\(statistics.summary, privacy: .public)") }
        outputCounts = OutputCounts()
        lastReport = now
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === captureOutput else { return }
        frameLock.withLock { inputCounts.dropped += 1 }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === captureOutput, let pixels = sampleBuffer.imageBuffer else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if capFrames {
            // Permit a few milliseconds of capture jitter without halving a
            // source which is already close to 30 Hz.
            if now + 0.003 < nextCaptureTime { return }
            nextCaptureTime = max(nextCaptureTime, now - 0.003) + 1.0 / 30
        }
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let age = hostNow - sampleBuffer.presentationTimeStamp.seconds
        let captureAge = age.isFinite && age >= 0 && age < 1 ? age : 0
        let tracking: FrameTracking
        if !trackingEnabled {
            tracking = .passthrough
        } else if let frontend {
            do {
                tracking = .native(try frontend.observe(pixels, backOffWhenEmpty: true).eyeRegion)
            } catch {
                frontend.resetTracking()
                let message = error.localizedDescription
                queue.async { [self] in
                    if videoOutput === output { fail(message) }
                }
                return
            }
        } else {
            tracking = .vision(try? EyeRegion.detect(pixels))
        }
        let schedule = frameLock.withLock {
            inputCounts.received += 1
            inputCounts.lastArrival = now
            if pendingFrame != nil { inputCounts.replaced += 1 }
            pendingFrame = PendingFrame(output: output, pixels: pixels, tracking: tracking,
                                        receivedAt: now, capturedAt: now - captureAge)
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
        guard writer.canAcceptFrame else {
            outputCounts.skipped += 1
            return
        }
        do {
            let shouldCorrect = enabled && ProcessInfo.processInfo.systemUptime - next.receivedAt < 0.080
            let result: (CVPixelBuffer, Bool)?
            switch shouldCorrect ? next.tracking : .passthrough {
            case let .native(region):
                result = try pipeline.processTracked(next.pixels, eyeRegion: region, options: correctionOptions)
            case let .vision(region):
                result = try pipeline.process(next.pixels, region: region, options: correctionOptions)
            case .passthrough:
                result = try pipeline.process(next.pixels, region: nil)
            }
            guard let (processed, corrected) = result, try writer.send(processed) else {
                outputCounts.skipped += 1
                return
            }
            let published = ProcessInfo.processInfo.systemUptime
            if lastPublished == 0 {
                logger.notice("Publishing frames to \(writer.endpoint.rawValue, privacy: .public)")
            } else {
                outputCounts.frameGaps.append((published - lastPublished) * 1000)
            }
            lastPublished = published
            outputCounts.accepted += 1
            if corrected { outputCounts.corrected += 1 }
            outputCounts.lastCorrected = corrected
            outputCounts.frameAges.append((published - next.capturedAt) * 1000)
        } catch {
            fail(error.localizedDescription)
        }
    }
}
