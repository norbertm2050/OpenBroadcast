import AVFoundation
import CoreImage
import CoreMediaIO
import CoreVideo
import Foundation

enum SelfTest {
    static func checkVirtualCamera(endpoint requested: CameraEndpoint? = nil, probe: FrameLatencyProbe? = nil,
                                   isCurrent: () -> Bool = { true }) throws -> String {
        guard isCurrent() else { throw MediaError("摄像头已切换，读回已取消。") }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw MediaError("Open Eye Contact and allow camera access before checking the output.")
        }
        let selected = requested ?? UserDefaults.standard.string(forKey: "OutputEndpoint")
            .flatMap(CameraEndpoint.init(rawValue:)) ?? .obs
        if selected == .obs, CommandLine.arguments.contains("--direct-camera-readback") {
            return try checkCMIOReadback(endpoint: selected, probe: probe, isCurrent: isCurrent)
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera], mediaType: .video,
                                                          position: .unspecified)
        guard let camera = CMIODevice.find(selected),
              let device = discovery.devices.first(where: { $0.uniqueID.caseInsensitiveCompare(camera.uid) == .orderedSame }) else {
            throw MediaError("\(selected.rawValue) could not be verified by device identifier for readback.")
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw MediaError("Cannot open \(device.localizedName).")
        }
        let reader = CameraOutputCounter()
        reader.probe = probe
        reader.session = session
        probe?.begin(selected)
        defer { probe?.end() }
        let queue = DispatchQueue(label: "local.eyecontact.readback")
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(reader, queue: queue)
        session.addInput(input)
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw MediaError("Virtual camera session did not start.") }
        defer { session.stopRunning() }
        let clock = ProcessInfo.processInfo
        try waitForReadback(until: clock.systemUptime + 1, isCurrent: isCurrent)
        let start = clock.systemUptime
        queue.sync { reader.reset() }
        try waitForReadback(until: start + 5, isCurrent: isCurrent)
        let result = queue.sync { (reader.frames, reader.width, reader.height, reader.sinkMs, reader.totalMs) }
        let duration = clock.systemUptime - start
        return try readbackSummary(endpoint: selected, result: result, seconds: duration, matchedProbe: probe != nil)
    }

    private static func waitForReadback(until deadline: TimeInterval, isCurrent: () -> Bool) throws {
        while true {
            guard isCurrent() else { throw MediaError("摄像头已切换，读回已取消。") }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return }
            Thread.sleep(forTimeInterval: min(remaining, 0.05))
        }
    }

    // Optional diagnostic for the known host-clock OBS CMIO source. Bypasses
    // AVFoundation timestamp conversion without keeping or inspecting pixels.
    private static func checkCMIOReadback(endpoint: CameraEndpoint, probe: FrameLatencyProbe?,
                                          isCurrent: () -> Bool) throws -> String {
        guard let device = CMIODevice.find(endpoint),
              let source = device.streams.first(where: { $0.direction == 1 }) else {
            throw MediaError("OBS Virtual Camera source is unavailable.")
        }
        var readQueue: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(source.id, { _, _, _ in }, nil, &readQueue)
        guard status == noErr, let queue = readQueue?.takeRetainedValue() else {
            throw MediaError("Cannot read the OBS Virtual Camera queue (\(status)).")
        }
        probe?.begin(endpoint)
        defer { probe?.end() }
        let startStatus = CMIODeviceStartStream(device.id, source.id)
        guard startStatus == noErr else { throw MediaError("Could not start OBS source (\(startStatus)).") }
        defer {
            CMIODeviceStopStream(device.id, source.id)
            for _ in 0..<Int(CMSimpleQueueGetCapacity(queue)) {
                guard let raw = CMSimpleQueueDequeue(queue) else { break }
                Unmanaged<CMSampleBuffer>.fromOpaque(raw).release()
            }
        }
        let clock = ProcessInfo.processInfo
        let reader = CameraOutputCounter()
        reader.probe = probe
        let start = clock.systemUptime + 1
        let end = start + 5
        while clock.systemUptime < end {
            guard isCurrent() else { throw MediaError("摄像头已切换，读回已取消。") }
            autoreleasepool {
                // Never let a continually filled endpoint starve our deadline.
                for _ in 0..<16 {
                    guard let raw = CMSimpleQueueDequeue(queue) else { break }
                    let sample = Unmanaged<CMSampleBuffer>.fromOpaque(raw).takeRetainedValue()
                    let now = clock.systemUptime
                    if now >= start, now < end { reader.observe(sample, hostClock: true, now: now) }
                }
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        let result = (reader.frames, reader.width, reader.height, reader.sinkMs, reader.totalMs)
        return try readbackSummary(endpoint: endpoint, result: result, seconds: end - start, matchedProbe: probe != nil)
            + " 路径：直接 CMIO 读回（计入读队列的轮询等待）。"
    }

    private static func readbackSummary(endpoint: CameraEndpoint,
                                        result: (Int, Int, Int, [Double], [Double]),
                                        seconds: Double, matchedProbe: Bool) throws -> String {
        guard result.0 > 0, seconds > 0 else { throw MediaError("Virtual camera returned no frames.") }
        let rate = String(format: "%@ received %d frames at %dx%d in %.2f s (%.1f fps).",
                      endpoint.rawValue, result.0, result.1, result.2, seconds, Double(result.0) / seconds)
        guard matchedProbe else { return rate }
        let matched = result.3.count
        guard matched >= 10, matched * 5 >= result.0 * 4 else {
            return rate + " 投递时戳匹配 \(matched)/\(result.0)，不足以估算本地延迟。"
        }
        func summary(_ values: [Double]) -> String {
            guard values.count >= 10, values.count * 5 >= result.0 * 4,
                  let mid = latencyQuantile(values, percentile: 50),
                  let tail = latencyQuantile(values, percentile: 95) else { return "—" }
            return String(format: "%.1f / %.1f ms", mid, tail)
        }
        return rate + " 时戳匹配 \(matched)/\(result.0)；P50/P95 投递→读回 \(summary(result.3))，采集时戳→读回 \(summary(result.4))（非会议显示延迟）。"
    }

    static func compareSinkDepths(endpoint: CameraEndpoint, capture: CaptureController,
                                  isCurrent: () -> Bool = { true }, report: (String) -> Void) throws -> String {
        guard endpoint == .obs else { throw MediaError("OBS output required for queue comparison.") }
        guard isCurrent() else { throw MediaError("摄像头已切换，读回已取消。") }
        let token = try capture.testWriterToken(endpoint: endpoint)
        defer { try? capture.setTestQueueDepth(single: CommandLine.arguments.contains("--one-slot-output"),
                                                endpoint: endpoint, token: token) }
        var summaries = [String]()
        for (pass, single) in [false, true, true, false].enumerated() {
            guard isCurrent() else { throw MediaError("摄像头已切换，读回已取消。") }
            try capture.setTestQueueDepth(single: single, endpoint: endpoint, token: token)
            let result = try checkVirtualCamera(endpoint: endpoint, probe: capture.latencyProbe, isCurrent: isCurrent)
            let line = "队列对照 \(pass+1)/4 · 上限 \(single ? 1 : 2) 张：" + result
            summaries.append(line); report(line)
        }
        return summaries.joined(separator: "\n")
    }

    static func optimizedSequence(arguments: [String], resources: URL) throws {
        guard arguments.count == 4 else {
            throw MediaError("Usage: EyeContact --optimized-sequence INPUT_PNG_FOLDER OUTPUT_FOLDER")
        }
        let input = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let output = URL(fileURLWithPath: arguments[3], isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { throw MediaError("The input folder has no PNG frames.") }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext()
        let pipeline = try FramePipeline(resources: resources)
        try pipeline.prepareOfflineTracker()
        for file in files {
            guard let image = CIImage(contentsOf: file) else { throw MediaError("Cannot load \(file.lastPathComponent).") }
            let pool = try makePixelPool(width: Int(image.extent.width), height: Int(image.extent.height))
            guard let pixels = makePixelBuffer(pool) else { throw MediaError("Cannot allocate a test frame.") }
            context.render(image, to: pixels, bounds: image.extent, colorSpace: color)
            let start = ProcessInfo.processInfo.systemUptime
            let vision = pipeline.optimizedUsesVision ? try EyeRegion.detect(pixels) : nil
            guard let (result, corrected) = try pipeline.processOptimized(pixels, options: CorrectionOptions(),
                                                                           visionRegion: vision) else {
                throw MediaError("Cannot produce an optimized output frame.")
            }
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let record: [String: Any] = ["frame": file.lastPathComponent, "corrected": corrected,
                                         "ms": elapsed, "changedPixels": difference(pixels, result)]
            let json = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            print(String(decoding: json, as: UTF8.self))
            try context.writePNGRepresentation(of: CIImage(cvPixelBuffer: result),
                                               to: output.appendingPathComponent(file.lastPathComponent),
                                               format: .RGBA8, colorSpace: color)
        }
    }

    static func nativeSequence(arguments: [String], resources: URL) throws {
        guard arguments.count == 4 else {
            throw MediaError("Usage: EyeContact --native-sequence INPUT_PNG_FOLDER OUTPUT_FOLDER")
        }
        let sourceURL = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let resultURL = URL(fileURLWithPath: arguments[3], isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: sourceURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { throw MediaError("The input folder has no PNG frames.") }
        try FileManager.default.createDirectory(at: resultURL, withIntermediateDirectories: false)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext()
        let processor = try NativeGazeProcessor(frontend: NativeGazeFrontend(resources: resources))
        let model = try EyeContactModel(resources: resources)
        for file in files {
            guard let image = CIImage(contentsOf: file) else { throw MediaError("Cannot load \(file.lastPathComponent).") }
            let pool = try makePixelPool(width: Int(image.extent.width), height: Int(image.extent.height))
            guard let input = makePixelBuffer(pool) else { throw MediaError("Cannot allocate a test frame.") }
            context.render(image, to: input, bounds: image.extent, colorSpace: colorSpace)
            let start = ProcessInfo.processInfo.systemUptime
            let result = try processor.process(input, model: model)
            let ms = 1000 * (ProcessInfo.processInfo.systemUptime - start)
            let observation = result.observation
            let box: (CGRect) -> [Double] = { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
            var summary: [String: Any] = [
                "frame": file.lastPathComponent, "corrected": result.corrected, "ms": ms,
                "changedPixels": difference(input, result.pixels), "boxes": observation.boxes.map(box),
            ]
            if let crop = observation.landmarkCrop { summary["landmarkCrop"] = box(crop) }
            if let matrix = observation.eyeRegion?.toPatch {
                summary["perspective"] = (0..<3).flatMap { row in (0..<3).map { column in matrix[column][row] } }
                summary["landmarks"] = observation.landmarks.map { [Double($0.x), Double($0.y)] }
            }
            let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
            try context.writePNGRepresentation(of: CIImage(cvPixelBuffer: result.pixels),
                                               to: resultURL.appendingPathComponent(file.lastPathComponent),
                                               format: .RGBA8, colorSpace: colorSpace)
        }
    }

    static func motion(arguments: [String], resources: URL) throws {
        guard arguments.count == 3,
              let portrait = CIImage(contentsOf: URL(fileURLWithPath: arguments[2])) else {
            throw MediaError("Usage: EyeContact --motion-test portrait.png")
        }
        let bounds = CGRect(x: 0, y: 0, width: FramePipeline.width, height: FramePipeline.height)
        let background = CIImage(color: .black).cropped(to: bounds)
        let pool = try makePixelPool(width: FramePipeline.width, height: FramePipeline.height)
        guard let pixels = makePixelBuffer(pool) else { throw MediaError("Unable to allocate the motion test frame.") }
        let context = CIContext(options: [.cacheIntermediates: false])
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let pipeline = try FramePipeline(resources: resources)
        var previousRegion: EyeRegion?
        var maxPreviousError = 0.0
        var detectedCount = 0
        var correctedCount = 0
        var trackingTime = 0.0
        var inferenceTime = 0.0
        let frameCount = 32
        for index in 0..<frameCount {
            let motion = sin(Double(index) * 0.8)
            let transform = CGAffineTransform(translationX: -portrait.extent.midX, y: -portrait.extent.midY)
                .concatenating(CGAffineTransform(rotationAngle: 0.2 * motion))
                .concatenating(CGAffineTransform(translationX: bounds.midX + 120 * motion, y: bounds.midY))
            context.render(portrait.transformed(by: transform).composited(over: background),
                           to: pixels, bounds: bounds, colorSpace: colorSpace)
            let begin = ProcessInfo.processInfo.systemUptime
            let eyeRegion = try EyeRegion.detect(pixels)
            let detected = ProcessInfo.processInfo.systemUptime
            if let region = eyeRegion {
                detectedCount += 1
                if let previousRegion {
                    let displacement = hypot(previousRegion.center.x - region.center.x,
                                             previousRegion.center.y - region.center.y)
                    maxPreviousError = max(maxPreviousError, displacement)
                }
            }
            previousRegion = eyeRegion
            guard let (result, corrected) = try pipeline.process(pixels, region: eyeRegion) else {
                throw MediaError("Unable to process the motion test frame.")
            }
            if index > 1 {
                trackingTime += detected - begin
                inferenceTime += ProcessInfo.processInfo.systemUptime - detected
            }
            if corrected {
                correctedCount += 1
                guard let (raw, _) = try pipeline.process(pixels, region: nil),
                      difference(result, raw) > 0 else { throw MediaError("Corrected output matches passthrough.") }
            }
        }
        guard maxPreviousError > 30, detectedCount >= 28, correctedCount >= 24 else {
            throw MediaError("Motion test did not cover enough tracked frames or rapid movement.")
        }
        let scale = 1000 / Double(frameCount - 2)
        print("Synthetic 720p motion: \(correctedCount)/\(frameCount) frames corrected, \(detectedCount) tracked.")
        print(String(format: "Using even the previous frame's geometry could displace the eye region by %.1f px.",
                     maxPreviousError))
        print(String(format: "Warmed-up stage times: vision %.2f ms, model and output %.2f ms.",
                     trackingTime * scale, inferenceTime * scale))
    }

    static func run(arguments: [String], resources: URL) throws {
        guard arguments.count >= 4 else {
            throw MediaError("Usage: EyeContact --self-test portrait.png result.png [--test-obs]")
        }
        let sourceURL = URL(fileURLWithPath: arguments[2])
        let resultURL = URL(fileURLWithPath: arguments[3])
        guard let image = CIImage(contentsOf: sourceURL), image.extent.width > 0, image.extent.height > 0 else {
            throw MediaError("Cannot load the test image.")
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext()
        let pool = try makePixelPool(width: Int(image.extent.width), height: Int(image.extent.height))
        guard let source = makePixelBuffer(pool) else { throw MediaError("Cannot allocate test frame.") }
        context.render(image, to: source, bounds: image.extent, colorSpace: colorSpace)
        guard let region = try EyeRegion.detect(source) else { throw MediaError("Vision found no usable eye region.") }
        let pipeline = try FramePipeline(resources: resources)
        guard let (original, _) = try pipeline.process(source, region: nil),
              let (output, corrected) = try pipeline.process(source, region: region),
              corrected else { throw MediaError("The test frame was not corrected.") }
        let differences = difference(original, output)
        guard differences > 0 else { throw MediaError("The corrected frame is unchanged.") }
        try context.writePNGRepresentation(of: CIImage(cvPixelBuffer: output), to: resultURL,
                                           format: .RGBA8, colorSpace: colorSpace)
        if let index = arguments.firstIndex(of: "--write-original"), index + 1 < arguments.count {
            let originalURL = URL(fileURLWithPath: arguments[index + 1])
            try context.writePNGRepresentation(of: CIImage(cvPixelBuffer: original), to: originalURL,
                                               format: .RGBA8, colorSpace: colorSpace)
        }
        print("Vision eye region and both Core ML stages processed the frame; \(differences) pixels changed.")
        let begin = ProcessInfo.processInfo.systemUptime
        for _ in 0..<12 {
            guard let (_, corrected) = try pipeline.process(source, region: region),
                  corrected else { throw MediaError("A warm frame was not corrected.") }
        }
        let ms = (ProcessInfo.processInfo.systemUptime - begin) * 1000 / 12
        print(String(format: "Warm 720p pipeline with fixed eye region: %.2f ms/frame", ms))
        if arguments.contains("--test-obs") {
            if arguments.contains("--request-virtual-reader-access") {
                try requestReaderAccess()
            }
            try verifyOBS(output)
            print("OBS Virtual Camera readback matches a corrected 1280×720 frame.")
        }
    }

    private static func requestReaderAccess() throws {
        let ready = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .video) { _ in ready.signal() }
        let deadline = ProcessInfo.processInfo.systemUptime + 70
        while ready.wait(timeout: .now()) == .timedOut {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw MediaError("Timed out waiting for permission to read the virtual camera.")
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw MediaError("macOS did not authorize virtual-camera readback for Eye Contact.")
        }
    }

    private static func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Int {
        guard CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b),
              CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA else { return -1 }
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
        }
        guard let lhs = CVPixelBufferGetBaseAddress(a), let rhs = CVPixelBufferGetBaseAddress(b) else { return -1 }
        let rowA = CVPixelBufferGetBytesPerRow(a)
        let rowB = CVPixelBufferGetBytesPerRow(b)
        var changed = 0
        for row in 0..<CVPixelBufferGetHeight(a) {
            let xa = lhs.advanced(by: row * rowA).assumingMemoryBound(to: UInt32.self)
            let xb = rhs.advanced(by: row * rowB).assumingMemoryBound(to: UInt32.self)
            for pixel in 0..<CVPixelBufferGetWidth(a) where xa[pixel] != xb[pixel] { changed += 1 }
        }
        return changed
    }

    private static func verifyOBS(_ expected: CVPixelBuffer) throws {
        guard let device = CMIODevice.find(.obs), let source = device.streams.first(where: { $0.direction == 1 }) else {
            throw MediaError("OBS Virtual Camera source is unavailable.")
        }
        let writer = try VirtualCameraWriter(.obs)
        defer { writer.stop() }
        var readQueue: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(source.id, { _, _, _ in }, nil, &readQueue)
        guard status == noErr, let queue = readQueue?.takeRetainedValue() else {
            throw MediaError("Cannot read the OBS Virtual Camera queue (\(status)).")
        }
        let start = CMIODeviceStartStream(device.id, source.id)
        guard start == noErr else { throw MediaError("Cannot start the OBS readback stream (\(start)).") }
        defer { CMIODeviceStopStream(device.id, source.id) }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var observed = 0
        var sent = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try writer.send(expected) { sent += 1 }
            while let raw = CMSimpleQueueDequeue(queue) {
                let sample = Unmanaged<CMSampleBuffer>.fromOpaque(raw).takeRetainedValue()
                if let frame = sample.imageBuffer {
                    observed += 1
                    if difference(frame, expected) == 0 { return }
                }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.034))
        }
        throw MediaError("OBS readback did not match. Enqueued \(sent) frame(s); received \(observed).")
    }
}

private final class CameraOutputCounter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    var frames = 0
    weak var session: AVCaptureSession?
    var probe: FrameLatencyProbe?
    var sinkMs = [Double]()
    var totalMs = [Double]()
    func reset() { frames = 0; sinkMs.removeAll(keepingCapacity: true); totalMs.removeAll(keepingCapacity: true) }
    private(set) var width = 0
    private(set) var height = 0

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        observe(sampleBuffer, hostClock: false, now: ProcessInfo.processInfo.systemUptime)
    }

    func observe(_ sampleBuffer: CMSampleBuffer, hostClock: Bool, now: TimeInterval) {
        guard let image = sampleBuffer.imageBuffer else { return }
        let sourcePTS = sampleBuffer.presentationTimeStamp
        let pts = hostClock ? sourcePTS : captureHostPTS(sourcePTS, clock: session?.synchronizationClock)
        if let probe, let pts, pts.isNumeric, sinkMs.count < 600,
           let stamp = probe.take(pts: pts.seconds), now >= stamp.offered {
            sinkMs.append((now - stamp.offered) * 1000)
            if let captured = stamp.captured, now >= captured { totalMs.append((now - captured) * 1000) }
        }
        frames += 1
        width = CVPixelBufferGetWidth(image)
        height = CVPixelBufferGetHeight(image)
    }
}
