import AVFoundation
import CoreVideo
import Foundation
import OSLog

enum CaptureResolution: String, CaseIterable {
    case p480 = "480p", p720 = "720p", p1080 = "1080p"

    var title: String {
        switch self {
        case .p480: return "480p · 640 × 480"
        case .p720: return "720p · 1280 × 720（推荐）"
        case .p1080: return "1080p · 1920 × 1080"
        }
    }

    var dimensions: (Int32, Int32) {
        switch self {
        case .p480: return (640, 480)
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        }
    }

    // Prefer exact dimensions; among those prefer 30 fps, the active native
    // pixel encoding, then the already active format. First equal match wins.
    func rank(width: Int32, height: Int32, supports30: Bool,
              sameEncoding: Bool, alreadyActive: Bool) -> Int? {
        guard (width, height) == dimensions else { return nil }
        return (supports30 ? 4 : 0) + (sameEncoding ? 2 : 0) + (alreadyActive ? 1 : 0)
    }

    // Session presets are negotiated after both input and output are attached.
    // A camera without this tier may still be usable at a different size.
    var presets: [AVCaptureSession.Preset] {
        switch self {
        case .p480: return [.vga640x480, .hd1280x720, .medium]
        case .p720: return [.hd1280x720, .vga640x480, .medium]
        case .p1080: return [.hd1920x1080, .hd1280x720, .vga640x480, .medium]
        }
    }
}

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
    let stageSummary: String
    let missedFrames: Int
    let captureDrops: Int
    let replacedFrames: Int
    let outputDrops: Int
    let expiredCorrections: Int
    let corrected: Bool
    let outputStalled: Bool
    let sizeSummary: String

    var summary: String {
        let age = ageP95.map { String(format: "%.0f ms", $0) } ?? "—"
        let gap = gapP95.map { String(format: "%.0f ms", $0) } ?? "—"
        return sizeSummary + "\n" + String(format: "采集 %.1f fps · 输出 %.1f fps · 校正 %.1f fps\n处理帧龄 P95 %@ · 出帧间隔 P95 %@ · 丢帧 %d",
                      inputFPS, outputFPS, correctionFPS, age, gap, missedFrames)
            + "（采集 \(captureDrops) · 已替换 \(replacedFrames) · 输出 \(outputDrops)） · 校正超时 \(expiredCorrections)\n" + stageSummary
    }
}

final class CaptureController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Event {
        case running
        case recovering
        case correctionUnavailable(String)
        case statistics(CameraStatistics)
        case stopped
        case failed(String)
    }

    private struct PendingFrame {
        let output: AVCaptureOutput
        let pixels: CVPixelBuffer
        let tracking: FrameTracking
        let trackingCompletedAt: TimeInterval
        let receivedAt: TimeInterval
        let capturedAt: TimeInterval?
    }

    private struct InputCounts {
        var width = 0
        var height = 0
        var observed = 0
        var paced = 0
        var peakPending = 0
        var received = 0
        var replaced = 0
        var dropped = 0
        var lastArrival: TimeInterval = 0
    }

    private struct OutputCounts {
        var accepted = 0
        var corrected = 0
        var skipped = 0
        var staleDrops = 0
        var expiredCorrections = 0
        var lastCorrected = false
        var frameAges = BoundedStageSamples()
        var frameGaps = BoundedStageSamples()
        var captureDelivery = BoundedStageSamples()
        var preflightDepths = [0, 0, 0]
        var tracking = BoundedStageSamples()
        var waiting = BoundedStageSamples()
        var processing = BoundedStageSamples()

        private func p95(_ window: BoundedStageSamples) -> Double? {
            let samples = window.values
            guard !samples.isEmpty else { return nil }
            return samples.sorted()[(samples.count * 95 + 99) / 100 - 1]
        }

        func statistics(_ input: InputCounts, elapsed: Double, resolution: CaptureResolution,
                        outputSize: CGSize, outputStalled: Bool) -> CameraStatistics {
            let actual = input.width > 0 ? "\(input.width) × \(input.height)" : "未收到帧"
            let size = "请求 \(resolution.rawValue) · 实际输入 \(actual) · 输出 \(Int(outputSize.width)) × \(Int(outputSize.height))"
            let stages = [("采集交付", captureDelivery), ("定位", tracking), ("排队", waiting),
                          ("校正合成及投递", processing)].map { key, values in
                key + " " + (p95(values).map { String(format: "%.1f", $0) } ?? "—")
            }.joined(separator: " · ")
            return CameraStatistics(inputFPS: Double(input.observed) / elapsed,
                             outputFPS: Double(accepted) / elapsed, correctionFPS: Double(corrected) / elapsed,
                             ageP95: p95(frameAges), gapP95: p95(frameGaps),
                             stageSummary: "已投递帧分段 P95（ms）：" + stages + "；队列检查 0/1/2+ 张：" + preflightDepths.map(String.init).joined(separator: "/")
                                + "；等待槽峰值 \(input.peakPending)/1 · 限帧 \(input.paced) · 发布前过期 \(staleDrops)",
                             missedFrames: skipped + staleDrops + input.replaced + input.dropped,
                             captureDrops: input.dropped, replacedFrames: input.replaced,
                             outputDrops: skipped + staleDrops, expiredCorrections: expiredCorrections,
                             corrected: lastCorrected, outputStalled: outputStalled, sizeSummary: size)
        }
    }

    let latencyProbe = FrameLatencyProbe()
    private let queue = DispatchQueue(label: "local.eyecontact.processing", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let captureQueue = DispatchQueue(label: "local.eyecontact.capture", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let frameLock = NSLock()
    private var pendingFrame: PendingFrame?
    private var frameTaskScheduled = false
    private var inputCounts = InputCounts()

    // The delegate queue owns tracking, so it can locate the next frame while
    // Core ML and Core Image are working on the current one.
    private var captureOutput: AVCaptureVideoDataOutput?
    private weak var timingSession: AVCaptureSession? // captureQueue-owned
    private var frontend: NativeGazeFrontend?
    private var trackingEnabled = false
    private var capFrames = false
    private var mediaPacer = MediaFramePacer()

    private let resources: URL
    private let event: (Event) -> Void
    private var requestedResolution: CaptureResolution = .p720
    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var runtimeObserver: NSObjectProtocol?
    private var monitor: DispatchSourceTimer?
    private var streamingActivity: NSObjectProtocol?
    private var pipeline: FramePipeline?
    private var pipelineAssets: URL?
    private var pipelineEndpoint: CameraEndpoint?
    private var writer: VirtualCameraWriter?
    private var writerGate = NSLock()
    private var writerIdentity: (CameraEndpoint, UUID)?
    private let loader = DispatchQueue(label: "local.eyecontact.model-load", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var loading = false // one ongoing load, never an unbounded work queue
    private var selectedAssets: URL?
    private var skippedStaleSincePublish = false
    private var enabled = false
    private var framing = Framing.original
    private var correctionOptions = CorrectionOptions()
    private var outputCounts = OutputCounts()
    private var lastReport = 0.0
    private var lastPublished = 0.0
    private var startedAt = 0.0
    private var recover: (() -> Void)?
    private let diagnosticSeconds: TimeInterval? = {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--camera-diagnostics-seconds"), i + 1 < args.count,
           let seconds = Int(args[i + 1]), seconds > 0 { return Double(min(600, seconds)) }
        if args.contains("--short-camera-diagnostics") || (args.contains("--camera-diagnostics") && args.contains("--compare-sink-depths")) { return 45 }
        return args.contains("--camera-diagnostics") ? .infinity : nil
    }()
    private var diagnosticStart: TimeInterval?
    private let logger = Logger(subsystem: "local.nveye2mac.EyeContact", category: "Camera")

    init(resources: URL, event: @escaping (Event) -> Void) {
        self.resources = resources
        self.event = event
    }

    static func cameras(among devices: [CMIODevice] = CMIODevice.devices()) -> [AVCaptureDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        )
        let excluded = Set(devices.filter { $0.streams.contains { $0.direction == 0 } }
            .map { $0.uid.lowercased() })
        return discovery.devices.filter { !excluded.contains($0.uniqueID.lowercased()) }
    }

    func setCorrectionEnabled(_ enabled: Bool) {
        queue.async { [self] in
            self.enabled = enabled
            pipeline?.resetTracking()
            updateTrackingMode()
            loadCorrectionIfNeeded()
        }
    }

    private func updateTrackingMode() {
        let on = enabled && session != nil && pipelineAssets != nil && pipelineAssets == selectedAssets
        captureQueue.async { [self] in trackingEnabled = on; frontend?.resetTracking() }
    }

    private func disableFailedCorrection(_ message: String) {
        guard enabled else { return }
        enabled = false
        pipeline?.resetTracking()
        updateTrackingMode()
        logger.error("Correction unavailable; raw output retained: \(message, privacy: .public)")
        report(.correctionUnavailable(message))
    }

    // Do not make raw camera output wait for model compile/load. Accept a
    // completed load only for the selected assets/endpoint and active session.
    private func loadCorrectionIfNeeded() {
        guard session != nil, enabled, let assets = selectedAssets, let endpoint = pipelineEndpoint,
              pipelineAssets != assets, !loading else { return }
        loading = true
        loader.async { [self] in
            let result = Result { () -> (FramePipeline, NativeGazeFrontend?) in
                let renderer = try FramePipeline(resources: assets, loadModels: true, outputSize: endpoint.outputSize)
                let tracker = renderer.optimizedUsesVision ? nil : try NativeGazeFrontend(resources: assets)
                return (renderer, tracker)
            }
            queue.async { [self] in
                loading = false
                guard session != nil, enabled, selectedAssets == assets, pipelineEndpoint == endpoint else {
                    loadCorrectionIfNeeded(); return
                }
                switch result {
                case let .success((renderer, tracker)):
                    renderer.framing = framing
                    pipeline = renderer; pipelineAssets = assets
                    captureQueue.async { [self] in frontend = tracker; trackingEnabled = true }
                case let .failure(error): disableFailedCorrection(error.localizedDescription)
                }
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

    func start(deviceID: String, endpoint: CameraEndpoint, modelAssets: URL?, resolution: CaptureResolution = .p720) {
        queue.async { [self] in
            guard session == nil else { return }
            requestedResolution = resolution
            recover = { [weak self] in self?.open(deviceID: deviceID, endpoint: endpoint, modelAssets: modelAssets) }
            open(deviceID: deviceID, endpoint: endpoint, modelAssets: modelAssets)
        }
    }

    private func open(deviceID: String, endpoint: CameraEndpoint, modelAssets: URL?) {
        do {
            guard let device = Self.cameras().first(where: { $0.uniqueID == deviceID }) else {
                throw MediaError("所选摄像头已断开")
            }
            selectedAssets = modelAssets
            if pipeline == nil || pipelineEndpoint != endpoint || (pipelineAssets != nil && pipelineAssets != modelAssets) {
                let renderer = try FramePipeline(resources: resources, loadModels: false, outputSize: endpoint.outputSize)
                renderer.framing = framing
                pipeline = renderer; pipelineAssets = nil; pipelineEndpoint = endpoint
                captureQueue.async { [self] in frontend = nil }
            }
            let (capture, output, cappedByDevice) = try makeSession(device)
            writer = try VirtualCameraWriter(endpoint)
            writerGate.withLock { writerIdentity = (endpoint, UUID()) }
            session = capture
            videoOutput = output
            captureQueue.sync {
                captureOutput = output
                timingSession = capture
                capFrames = !cappedByDevice
                mediaPacer.reset()
                trackingEnabled = enabled && pipelineAssets != nil && pipelineAssets == modelAssets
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
            if diagnosticStart == nil { diagnosticStart = ProcessInfo.processInfo.systemUptime }
            if let limit = diagnosticSeconds, ProcessInfo.processInfo.systemUptime - (diagnosticStart ?? 0) < limit {
                var effects = [String]()
                if device.isCenterStageActive { effects.append("Center Stage") }
                if device.isStudioLightActive { effects.append("Studio Light") }
                if device.isPortraitEffectActive { effects.append("Portrait") }
                if #available(macOS 15, *), device.isBackgroundReplacementActive { effects.append("Background replacement") }
                let summary = effects.isEmpty ? "none" : effects.joined(separator: ", ")
                logger.notice("Active macOS camera effects: \(summary, privacy: .public)")
            }
            streamingActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Publishing live camera video"
            )
            let now = ProcessInfo.processInfo.systemUptime
            outputCounts = OutputCounts()
            lastReport = now
            startedAt = now
            lastPublished = 0
            skippedStaleSincePublish = false
            frameLock.withLock { inputCounts = InputCounts(lastArrival: now) }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.checkProgress() }
            monitor = timer
            timer.resume()
            report(.running)
            loadCorrectionIfNeeded()
        } catch {
            fail(error.localizedDescription)
        }
    }

    // Called from the readback worker, never the processing queue.
    // Fast snapshot; reads never wait on model prediction.
    func testWriterToken(endpoint: CameraEndpoint) throws -> UUID {
        try writerGate.withLock {
            guard let (active, token) = writerIdentity, active == endpoint else { throw MediaError("Output session changed.") }
            return token
        }
    }
    func setTestQueueDepth(single: Bool, endpoint: CameraEndpoint, token: UUID? = nil) throws {
        try queue.sync {
            guard let writer, writer.endpoint == endpoint, endpoint == .obs,
                  token == nil || writerGate.withLock({ writerIdentity?.1 == token }) else {
                throw MediaError("OBS output changed during queue comparison.")
            }
            writer.preferSinglePending = single
        }
    }

    private func makeSession(_ device: AVCaptureDevice) throws -> (AVCaptureSession, AVCaptureVideoDataOutput, Bool) {
        let capture = AVCaptureSession()
        capture.beginConfiguration()
        defer { capture.commitConfiguration() }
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
        if let preset = requestedResolution.presets.first(where: { capture.canSetSessionPreset($0) }) {
            capture.sessionPreset = preset
        }
        // On macOS the session preset alone need not select the physical format.
        // Configure once at startup; do not try to overrule another camera client.
        guard !device.isInUseByAnotherApplication,
              (try? device.lockForConfiguration()) != nil else { return (capture, output, false) }
        defer { device.unlockForConfiguration() }
        guard !device.isInUseByAnotherApplication else { return (capture, output, false) }
        let active = device.activeFormat
        let subtype = CMFormatDescriptionGetMediaSubType(active.formatDescription)
        func has30(_ format: AVCaptureDevice.Format) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        var best: AVCaptureDevice.Format?
        var bestRank = -1
        for format in device.formats {
            let desc = format.formatDescription
            let size = CMVideoFormatDescriptionGetDimensions(desc)
            if let rank = requestedResolution.rank(width: size.width, height: size.height,
                    supports30: has30(format), sameEncoding: CMFormatDescriptionGetMediaSubType(desc) == subtype,
                    alreadyActive: format === active), rank > bestRank {
                best = format
                bestRank = rank
            }
        }
        // No exact format: let the session negotiate its first supported preset
        // rather than pinning an unrelated physical mode. Software pacing remains available.
        guard let best else { return (capture, output, false) }
        if best !== active { device.activeFormat = best }
        // Both manual-duration setters raise an Objective-C exception when Auto FPS is on.
        if #available(macOS 15, *), device.isAutoVideoFrameRateEnabled { return (capture, output, false) }
        guard has30(best) else { return (capture, output, false) }
        let interval = CMTime(value: 1, timescale: 30)
        device.activeVideoMinFrameDuration = interval
        device.activeVideoMaxFrameDuration = interval
        return (capture, output, true)
    }

    func stop() { queue.async { [self] in close(); recover = nil; report(.stopped) } }

    // applicationWillTerminate must not hang AppKit on a stuck model or driver.
    // Normal stop is still serialized; a terminating process relinquishes
    // system-owned camera handles even if best-effort cleanup cannot complete.
    @discardableResult
    func shutdown() -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in close(); recover = nil; done.signal() }
        return done.wait(timeout: .now() + .milliseconds(350)) == .success
    }

    private func close() {
        writerGate.withLock { writerIdentity = nil }
        monitor?.cancel()
        monitor = nil
        if let streamingActivity { ProcessInfo.processInfo.endActivity(streamingActivity) }
        streamingActivity = nil
        if let runtimeObserver { NotificationCenter.default.removeObserver(runtimeObserver) }
        runtimeObserver = nil
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        captureQueue.sync {
            captureOutput = nil
            timingSession = nil
            trackingEnabled = false
            frontend?.resetTracking()
        }
        videoOutput = nil
        frameLock.withLock { pendingFrame = nil }
        pipeline?.resetTracking()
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
            inputCounts = InputCounts(width: previous.width, height: previous.height, lastArrival: previous.lastArrival)
            return previous
        }
        if now - input.lastArrival > 3 {
            recoverCapture(reason: "超过 3 秒没有收到摄像头新帧")
            return
        }
        guard let writer else { return }
        // An inactive virtual-camera reader can stop draining its queue.
        // Surface the stalled output without reopening a healthy input session.
        let outputStalled = input.received > 0 && outputCounts.skipped > 0
            && now - max(lastPublished, startedAt) >= 3
        let statistics = outputCounts.statistics(input, elapsed: now - lastReport, resolution: requestedResolution,
                                                  outputSize: writer.endpoint.outputSize, outputStalled: outputStalled)
        report(.statistics(statistics))
        if let limit = diagnosticSeconds, now - (diagnosticStart ?? now) < limit {
            logger.notice("\(statistics.summary, privacy: .public)")
        }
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
        frameLock.withLock {
            inputCounts.observed += 1; inputCounts.lastArrival = now
            inputCounts.width = CVPixelBufferGetWidth(pixels); inputCounts.height = CVPixelBufferGetHeight(pixels)
        }
        let sourcePTS = sampleBuffer.presentationTimeStamp
        if capFrames && !mediaPacer.shouldAccept(mediaTime: sourcePTS.isNumeric ? sourcePTS.seconds : nil, arrival: now) {
            frameLock.withLock { inputCounts.paced += 1 }
            return
        }
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let pts = captureHostPTS(sampleBuffer.presentationTimeStamp, clock: timingSession?.synchronizationClock)
        let age = pts.map { hostNow - $0.seconds } ?? .nan
        // Some external cameras use a non-comparable timebase. Do not turn
        // unavailable timestamps or delayed frames into an artificial zero.
        let capturedAt = age.isFinite && age >= 0 && age < 60 ? now - age : nil
        frameLock.withLock { inputCounts.received += 1 }
        let tracking: FrameTracking
        if !trackingEnabled {
            tracking = .passthrough
        } else if let frontend {
            do {
                tracking = .native(try frontend.observe(pixels, backOffWhenEmpty: true).eyeRegion)
            } catch {
                frontend.resetTracking()
                let message = error.localizedDescription
                trackingEnabled = false
                queue.async { [self] in
                    if videoOutput === output { disableFailedCorrection(message) }
                }
                tracking = .passthrough
            }
        } else {
            tracking = .vision(try? EyeRegion.detect(pixels))
        }
        let trackingCompletedAt = ProcessInfo.processInfo.systemUptime
        let schedule = frameLock.withLock {
            if pendingFrame != nil { inputCounts.replaced += 1 }
            inputCounts.peakPending = 1
            pendingFrame = PendingFrame(output: output, pixels: pixels, tracking: tracking,
                                        trackingCompletedAt: trackingCompletedAt, receivedAt: now, capturedAt: capturedAt)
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
        outputCounts.preflightDepths[min(2, Int(writer.queuedFrames))] += 1
        guard writer.canAcceptFrame else {
            outputCounts.skipped += 1
            return
        }
        do {
            let processingStarted = ProcessInfo.processInfo.systemUptime
            let shouldCorrect = enabled && processingStarted - next.receivedAt < 0.080
            if enabled && !shouldCorrect {
                switch next.tracking {
                case .native(.some), .vision(.some): outputCounts.expiredCorrections += 1
                default: break
                }
            }
            let result: (CVPixelBuffer, Bool)?
            do {
                switch shouldCorrect ? next.tracking : .passthrough {
                case let .native(region):
                    result = try pipeline.processTracked(next.pixels, eyeRegion: region, options: correctionOptions,
                                                         frameTime: next.receivedAt)
                case let .vision(region):
                    result = try pipeline.process(next.pixels, region: region, options: correctionOptions,
                                                  frameTime: next.receivedAt)
                case .passthrough:
                    result = try pipeline.process(next.pixels, region: nil, frameTime: next.receivedAt)
                }
            } catch {
                // A model-specific error need not take the camera down. Reuse
                // this frame with no region; driver/send errors still fail normally.
                guard enabled && shouldCorrect else { throw error }
                disableFailedCorrection(error.localizedDescription)
                result = try pipeline.process(next.pixels, region: nil, frameTime: next.receivedAt)
            }
            guard let (processed, corrected) = result else {
                outputCounts.skipped += 1
                return
            }
            let offeredAt = ProcessInfo.processInfo.systemUptime
            if !skippedStaleSincePublish && offeredAt - next.receivedAt >= 0.080 {
                let fresher = frameLock.withLock {
                    guard let pendingFrame else { return false }
                    return pendingFrame.output === next.output && pendingFrame.receivedAt > next.receivedAt
                }
                if PublishFreshness.shouldDiscard(received: next.receivedAt, completed: offeredAt,
                                                  newerReady: fresher, lastPublished: lastPublished) {
                    skippedStaleSincePublish = true; outputCounts.staleDrops += 1
                    return
                }
            }
            let outputPTS = CMClockGetTime(CMClockGetHostTimeClock())
            guard try writer.send(processed, presentationTime: outputPTS) else {
                outputCounts.skipped += 1
                return
            }
            let published = ProcessInfo.processInfo.systemUptime
            latencyProbe.offer(.init(pts: outputPTS.seconds, offered: offeredAt, captured: next.capturedAt),
                               endpoint: writer.endpoint)
            outputCounts.tracking.append(1000 * (next.trackingCompletedAt - next.receivedAt))
            outputCounts.waiting.append(1000 * (processingStarted - next.trackingCompletedAt))
            outputCounts.processing.append(1000 * (published - processingStarted))
            if lastPublished == 0 {
                logger.notice("Publishing frames to \(writer.endpoint.rawValue, privacy: .public)")
            } else {
                outputCounts.frameGaps.append((published - lastPublished) * 1000)
            }
            lastPublished = published
            skippedStaleSincePublish = false
            outputCounts.accepted += 1
            if corrected { outputCounts.corrected += 1 }
            outputCounts.lastCorrected = corrected
            if let capturedAt = next.capturedAt {
                outputCounts.frameAges.append((published - capturedAt) * 1000)
                outputCounts.captureDelivery.append(1000 * (next.receivedAt - capturedAt))
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}
