import AVFoundation
import CoreImage
import CoreMediaIO
import CoreVideo
import Foundation

enum SelfTest {
    static func checkVirtualCamera(endpoint requested: CameraEndpoint? = nil) throws -> String {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw MediaError("Open Eye Contact and allow camera access before checking the output.")
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera], mediaType: .video,
                                                          position: .unspecified)
        let selected = requested ?? UserDefaults.standard.string(forKey: "OutputEndpoint")
            .flatMap(CameraEndpoint.init(rawValue:)) ?? .obs
        guard let camera = CMIODevice.find(selected),
              let device = discovery.devices.first(where: { $0.uniqueID == camera.uid || $0.localizedName == camera.name }) else {
            throw MediaError("No enabled Eye Contact or OBS virtual camera was found.")
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw MediaError("Cannot open \(device.localizedName).")
        }
        let reader = CameraOutputCounter()
        let queue = DispatchQueue(label: "local.eyecontact.readback")
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(reader, queue: queue)
        session.addInput(input)
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw MediaError("Virtual camera session did not start.") }
        let clock = ProcessInfo.processInfo
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1))
        let start = clock.systemUptime
        queue.sync { reader.frames = 0 }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 5))
        let result = queue.sync { (reader.frames, reader.width, reader.height) }
        let duration = clock.systemUptime - start
        session.stopRunning()
        guard result.0 > 0 else { throw MediaError("Virtual camera returned no frames.") }
        return String(format: "%@ received %d frames at %dx%d in %.2f s (%.1f fps).",
                      selected.rawValue, result.0, result.1, result.2, duration, Double(result.0) / duration)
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
    private(set) var width = 0
    private(set) var height = 0

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let image = sampleBuffer.imageBuffer else { return }
        frames += 1
        width = CVPixelBufferGetWidth(image)
        height = CVPixelBufferGetHeight(image)
    }
}
