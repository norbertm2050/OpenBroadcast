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

func makeSample(_ image: CVPixelBuffer, presentationTime: CMTime = CMClockGetTime(
    CMClockGetHostTimeClock()
)) throws -> CMSampleBuffer {
    var format: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format
    )
    guard status == noErr, let format else { throw MediaError("Video format error \(status)") }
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
        guard CMIOObjectGetPropertyDataSize(id, &key, 0, nil, &length) == noErr, length > 0 else { return [] }
        var ids = [UInt32](repeating: 0, count: Int(length) / MemoryLayout<UInt32>.size)
        var used: UInt32 = 0
        let status = ids.withUnsafeMutableBytes {
            CMIOObjectGetPropertyData(id, &key, 0, nil, length, &used, $0.baseAddress!)
        }
        return status == noErr ? Array(ids.prefix(Int(used) / MemoryLayout<UInt32>.size)) : []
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
            guard CMIOObjectGetPropertyData(stream, &key, 0, nil, 4, &used, &direction) == noErr else {
                return nil
            }
            return (stream, direction)
        }
    }

    static func find(_ endpoint: CameraEndpoint) -> CMIODevice? {
        if endpoint == .ghaust {
            return devices().first { device in
                // GhaustCam uses a new device UUID after renaming. Its device
                // name property stays available on the new device.
                var nameProperty = address(0x67636E6D) // 'gcnm'
                return CMIOObjectHasProperty(device.id, &nameProperty)
                    && device.streams.contains { $0.direction == 0 }
            }
        }
        guard let id = endpoint.deviceID else { return nil }
        return devices().first { $0.uid.caseInsensitiveCompare(id) == .orderedSame }
    }
}

final class VirtualCameraWriter {
    let endpoint: CameraEndpoint
    private let device: CMIODevice
    private let stream: CMIOStreamID
    private var queue: CMSimpleQueue?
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
        queue = unmanagedQueue.takeRetainedValue()
        let startStatus = CMIODeviceStartStream(device.id, stream)
        guard startStatus == noErr else {
            throw MediaError("Cannot start \(endpoint.rawValue) (\(startStatus)). If OBS is publishing, stop its output first.")
        }
        started = true
    }

    var canAcceptFrame: Bool {
        queue.map { CMSimpleQueueGetCount($0) < (endpoint == .ghaust ? 1 : 2) } ?? false
    }

    @discardableResult
    func send(_ image: CVPixelBuffer) throws -> Bool {
        guard let queue, canAcceptFrame else { return false }
        let sample = try makeSample(image)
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
    }

    deinit { stop() }
}
