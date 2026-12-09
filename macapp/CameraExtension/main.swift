import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

private let duration = CMTime(value: 1, timescale: 30)

final class CameraTrack: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private let sink: Bool
    private unowned let camera: CameraDevice

    init(camera: CameraDevice, name: String, id: UUID, sink: Bool, format: CMIOExtensionStreamFormat) {
        self.camera = camera
        self.sink = sink
        self.format = format
        super.init()
        stream = CMIOExtensionStream(localizedName: name, streamID: id,
                                     direction: sink ? .sink : .source, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }
    var availableProperties: Set<CMIOExtensionProperty> {
        var properties: Set<CMIOExtensionProperty> = [.streamActiveFormatIndex, .streamFrameDuration]
        if sink { properties.formUnion([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup]) }
        return properties
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let values = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { values.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { values.frameDuration = duration }
        if properties.contains(.streamSinkBufferQueueSize) { values.sinkBufferQueueSize = 4 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { values.sinkBuffersRequiredForStartup = 1 }
        return values
    }

    func setStreamProperties(_ properties: CMIOExtensionStreamProperties) throws {
        if let index = properties.activeFormatIndex, index != 0 {
            throw MediaError("Eye Contact Camera supports one video format.")
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        !sink || camera.authorizeWriter(client)
    }

    func startStream() throws { camera.start(sink: sink) }
    func stopStream() throws { camera.stop(sink: sink) }
}

final class CameraDevice: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: CameraTrack!
    private var sink: CameraTrack!
    private let queue = DispatchQueue(label: "local.eyecontact.camera-extension")
    private var timer: DispatchSourceTimer?
    private var viewers = 0
    private var writer: CMIOExtensionClient?
    private var writing = false
    private var pending = false
    private var writerRevision = 0
    private let black: CVPixelBuffer

    override init() {
        guard let pool = try? makePixelPool(width: 1280, height: 720), let buffer = makePixelBuffer(pool) else {
            fatalError("Cannot allocate virtual camera frame.")
        }
        black = buffer
        CVPixelBufferLockBaseAddress(black, [])
        if let base = CVPixelBufferGetBaseAddress(black) {
            memset(base, 0, CVPixelBufferGetDataSize(black))
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<720 {
                for x in 0..<1280 { pixels[y * CVPixelBufferGetBytesPerRow(black) + x * 4 + 3] = 255 }
            }
        }
        CVPixelBufferUnlockBaseAddress(black, [])
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                      imageBuffer: black, formatDescriptionOut: &description)
        guard let description else { fatalError("Cannot define virtual camera format.") }
        let format = CMIOExtensionStreamFormat(formatDescription: description,
                                               maxFrameDuration: duration, minFrameDuration: duration,
                                               validFrameDurations: nil)
        super.init()
        device = CMIOExtensionDevice(localizedName: CameraEndpoint.eyeContact.rawValue,
                                     deviceID: UUID(uuidString: CameraEndpoint.eyeContact.deviceID!)!,
                                     legacyDeviceID: nil, source: self)
        source = CameraTrack(camera: self, name: "Eye Contact Output",
                             id: UUID(uuidString: "D88E83DC-B134-4423-B8FC-9D7CC680D35F")!, sink: false, format: format)
        sink = CameraTrack(camera: self, name: "Eye Contact Frame Input",
                           id: UUID(uuidString: "2C43D237-8BE4-4331-95DC-4B066E43403C")!, sink: true, format: format)
        do {
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch {
            fatalError("Cannot publish camera streams: \(error)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceModel] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceModel) { result.model = "Eye Contact Camera" }
        return result
    }

    func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}

    func authorizeWriter(_ client: CMIOExtensionClient) -> Bool {
        queue.sync {
            guard !writing else { return false }
            writer = client
            return true
        }
    }

    func start(sink isSink: Bool) {
        queue.sync {
            if isSink { writing = true } else { viewers += 1 }
            if timer == nil {
                let ticker = DispatchSource.makeTimerSource(queue: queue)
                ticker.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(2))
                ticker.setEventHandler { [weak self] in self?.tick() }
                timer = ticker
                ticker.resume()
            }
        }
    }

    func stop(sink isSink: Bool) {
        queue.sync {
            if isSink {
                writing = false
                writer = nil
                pending = false
                writerRevision += 1
            } else {
                viewers = max(0, viewers - 1)
            }
            if !writing && viewers == 0 {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private func nanos(_ time: CMTime) -> UInt64 {
        UInt64(max(0, CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default).value))
    }

    private func tick() {
        if writing, let writer {
            guard !pending else { return }
            pending = true
            let revision = writerRevision
            sink.stream.consumeSampleBuffer(from: writer) { [weak self] sample, sequence, discontinuity, _, _ in
                self?.queue.async { [weak self] in
                    guard let self, self.writerRevision == revision else { return }
                    self.pending = false
                    guard let sample else { return }
                    let now = CMClockGetTime(CMClockGetHostTimeClock())
                    if self.viewers > 0 {
                        self.source.stream.send(sample, discontinuity: discontinuity,
                                                hostTimeInNanoseconds: self.nanos(sample.presentationTimeStamp))
                    }
                    let scheduled = CMIOExtensionScheduledOutput(
                        sequenceNumber: sequence, hostTimeInNanoseconds: self.nanos(now)
                    )
                    self.sink.stream.notifyScheduledOutputChanged(scheduled)
                }
            }
        } else if viewers > 0, let sample = try? makeSample(black) {
            source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: nanos(sample.presentationTimeStamp))
        }
    }
}

final class CameraProvider: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private let camera = CameraDevice()

    override init() {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: nil)
        do { try provider.addDevice(camera.device) }
        catch { fatalError("Cannot register Eye Contact Camera: \(error)") }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { result.manufacturer = "Eye Contact" }
        return result
    }
    func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
}

let source = CameraProvider()
CMIOExtensionProvider.startService(provider: source.provider)
CFRunLoopRun()
