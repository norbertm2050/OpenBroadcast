import CoreGraphics
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

enum CameraEndpoint: String, CaseIterable {
    case eyeContact = "Eye Contact Camera"
    case obs = "OBS Virtual Camera"
    case ghaust = "GhaustCam"

    var deviceID: String? {
        switch self {
        case .eyeContact: return "E67C5CD3-A24C-4754-AF6C-6F72DD357620"
        case .obs: return "7626645E-4425-469E-9D8B-97E0FA59AC75"
        case .ghaust: return nil
        }
    }

    var outputSize: CGSize {
        self == .ghaust ? CGSize(width: 1920, height: 1080) : CGSize(width: 1280, height: 720)
    }
}

struct MediaError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func makePixelPool(width: Int, height: Int) throws -> CVPixelBufferPool {
    let properties: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var pool: CVPixelBufferPool?
    let result = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, properties as CFDictionary, &pool)
    guard result == kCVReturnSuccess, let pool else { throw MediaError("Pixel buffer pool error \(result)") }
    return pool
}

func makePixelBuffer(_ pool: CVPixelBufferPool, limit: Int = 8) -> CVPixelBuffer? {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferPoolAllocationThresholdKey as String: limit] as CFDictionary
    let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault, pool, attributes, &buffer
    )
    return status == kCVReturnSuccess ? buffer : nil
}

private func imageFormat(_ image: CVPixelBuffer) throws -> CMVideoFormatDescription {
    var format: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format
    )
    guard status == noErr, let format else { throw MediaError("Video format error \(status)") }
    return format
}

func makeSample(_ image: CVPixelBuffer, presentationTime: CMTime = CMClockGetTime(
    CMClockGetHostTimeClock()
), formatDescription: CMVideoFormatDescription? = nil) throws -> CMSampleBuffer {
    let format = try formatDescription ?? imageFormat(image)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                   presentationTimeStamp: presentationTime, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    let result = CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
        sampleTiming: &timing, sampleBufferOut: &sample
    )
    guard result == noErr, let sample else { throw MediaError("Sample buffer error \(result)") }
    return sample
}

struct CMIODevice {
    let id: CMIOObjectID
    let uid: String
    let name: String

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: UInt32(selector), mScope: UInt32(kCMIOObjectPropertyScopeGlobal),
                                  mElement: UInt32(kCMIOObjectPropertyElementMain))
    }

    private static func objectIDs(_ id: CMIOObjectID, _ selector: Int) -> [UInt32] {
        var key = address(selector)
        var length: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(id, &key, 0, nil, &length) == noErr, length > 0,
              length.isMultiple(of: UInt32(MemoryLayout<UInt32>.size)) else { return [] }
        var ids = [UInt32](repeating: 0, count: Int(length) / MemoryLayout<UInt32>.size)
        var used: UInt32 = 0
        let status = ids.withUnsafeMutableBytes {
            CMIOObjectGetPropertyData(id, &key, 0, nil, length, &used, $0.baseAddress!)
        }
        guard status == noErr, used <= length, used.isMultiple(of: UInt32(MemoryLayout<UInt32>.size)) else { return [] }
        return Array(ids.prefix(Int(used) / MemoryLayout<UInt32>.size))
    }

    private static func string(_ id: CMIOObjectID, _ selector: Int) -> String? {
        var key = address(selector)
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            id, &key, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &used, &value
        )
        return status == noErr ? value?.takeRetainedValue() as String? : nil
    }

    static func devices() -> [CMIODevice] {
        objectIDs(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).compactMap { id in
            guard let uid = string(id, kCMIODevicePropertyDeviceUID) else { return nil }
            return CMIODevice(id: id, uid: uid, name: string(id, kCMIOObjectPropertyName) ?? uid)
        }
    }

    var streams: [(id: CMIOStreamID, direction: UInt32)] {
        Self.objectIDs(id, kCMIODevicePropertyStreams).compactMap { stream in
            var key = Self.address(kCMIOStreamPropertyDirection)
            var direction: UInt32 = 0
            var used: UInt32 = 0
            guard CMIOObjectGetPropertyData(stream, &key, 0, nil, 4, &used, &direction) == noErr,
                  used == 4 else {
                return nil
            }
            return (stream, direction)
        }
    }

    static func find(_ endpoint: CameraEndpoint, among inventory: [CMIODevice] = CMIODevice.devices()) -> CMIODevice? {
        if endpoint == .ghaust {
            return inventory.first { device in
                // GhaustCam uses a new device UUID after renaming. Its device
                // name property stays available on the new device.
                var nameProperty = address(0x67636E6D) // 'gcnm'
                return CMIOObjectHasProperty(device.id, &nameProperty)
                    && device.streams.contains { $0.direction == 0 }
            }
        }
        guard let id = endpoint.deviceID else { return nil }
        return inventory.first { $0.uid.caseInsensitiveCompare(id) == .orderedSame }
    }
}

final class VirtualCameraWriter {
    let endpoint: CameraEndpoint
    private let device: CMIODevice
    private let stream: CMIOStreamID
    private var queue: CMSimpleQueue?
    private var imageFormatDescription: CMVideoFormatDescription?
    private let maxQueuedFrames: Int32
    var preferSinglePending = CommandLine.arguments.contains("--one-slot-output")
    var queuedFrames: Int32 { queue.map(CMSimpleQueueGetCount) ?? 0 }
    private var started = false

    init(_ endpoint: CameraEndpoint) throws {
        self.endpoint = endpoint
        guard let found = CMIODevice.find(endpoint) else {
            throw MediaError("\(endpoint.rawValue) is unavailable. Enable its Camera Extension in System Settings.")
        }
        device = found
        guard let output = found.streams.first(where: { $0.direction == 0 }) else {
            throw MediaError("\(endpoint.rawValue) has no writable video stream.")
        }
        stream = output.id
        var unmanagedQueue: Unmanaged<CMSimpleQueue>?
        let queueStatus = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &unmanagedQueue)
        guard queueStatus == noErr, let unmanagedQueue else {
            throw MediaError("Cannot open \(endpoint.rawValue) video queue (\(queueStatus)).")
        }
        let sinkQueue = unmanagedQueue.takeRetainedValue()
        // Do not render a frame when a one-slot sink already holds one.
        // The latency bound never exceeds the actual negotiated CMIO queue.
        maxQueuedFrames = min(endpoint == .ghaust ? 1 : 2, CMSimpleQueueGetCapacity(sinkQueue))
        guard maxQueuedFrames > 0 else { throw MediaError("Virtual camera has no writable queue capacity.") }
        queue = sinkQueue
        let startStatus = CMIODeviceStartStream(device.id, stream)
        guard startStatus == noErr else {
            throw MediaError("Cannot start \(endpoint.rawValue) (\(startStatus)). If OBS is publishing, stop its output first.")
        }
        started = true
    }

    var canAcceptFrame: Bool {
        queue != nil && queuedFrames < (preferSinglePending ? 1 : maxQueuedFrames)
    }

    @discardableResult
    func send(_ image: CVPixelBuffer, presentationTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) throws -> Bool {
        guard let queue, canAcceptFrame else { return false }
        // Reuse the format only while pixel layout and relevant attachments match.
        if imageFormatDescription.map({
            CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image)
        }) != true {
            imageFormatDescription = try imageFormat(image)
        }
        let sample = try makeSample(image, presentationTime: presentationTime, formatDescription: imageFormatDescription)
        let retained = Unmanaged.passRetained(sample)
        let status = CMSimpleQueueEnqueue(queue, element: retained.toOpaque())
        if status != noErr { retained.release() }
        return status == noErr
    }

    func stop() {
        guard started else { return }
        started = false
        CMIODeviceStopStream(device.id, stream)
        queue = nil
        imageFormatDescription = nil
    }

    deinit { stop() }
}
