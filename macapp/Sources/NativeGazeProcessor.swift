import Accelerate
import CoreGraphics
import CoreML
import CoreVideo
import Foundation

final class NativeGazeProcessor {
    private static let patchWidth = 256
    private static let patchHeight = 64
    private static let maskWidth = 512
    private static let maskHeight = 128
    private static let maskOffsetX = 128
    private static let maskOffsetY = 32

    private let frontend: NativeGazeFrontend
    private let patch: CVPixelBuffer
    private var scratchFrame: CVPixelBuffer?
    private var frameWidth = 0
    private var frameHeight = 0
    private var mask = [UInt8](repeating: 0, count: maskWidth * maskHeight)
    private var dilated = [UInt8](repeating: 0, count: maskWidth * maskHeight)
    private var horizontal = [Float](repeating: 0, count: maskWidth * maskHeight)
    private var blended = [UInt8](repeating: 0, count: patchWidth * patchHeight * 4)
    private var sharpened = [UInt8](repeating: 0, count: patchWidth * patchHeight * 3)
    private var decodedBytes = [UInt8](repeating: 0, count: patchWidth * patchHeight * 3)
    private let gaussian: [Float] = {
        let weights = (-7...7).map { exp(-0.5 * pow(Float($0) / 3.4, 2)) }
        let sum = weights.reduce(0, +)
        return weights.map { $0 / sum }
    }()

    init(frontend: NativeGazeFrontend) throws {
        self.frontend = frontend
        let pool = try makePixelPool(width: Self.patchWidth, height: Self.patchHeight)
        guard let input = makePixelBuffer(pool) else { throw MediaError("Cannot allocate the NVIDIA eye crop.") }
        patch = input
    }

    func process(_ input: CVPixelBuffer, model: EyeContactModel) throws
        -> (pixels: CVPixelBuffer, corrected: Bool, observation: NativeFaceObservation) {
        let observation = try frontend.observe(input)
        guard let region = observation.eyeRegion else { return (input, false, observation) }
        try crop(input, region: region)
        guard let predicted = try model.predict(patch, target: { pitch, yaw in
            // The feature blends back to the observed gaze as it leaves the redirection range.
            let pitchMix = transition(Double(pitch), from: 20, to: 30)
            let yawMix = transition(Double(yaw), from: 20, to: 30)
            return (pitchMix * pitch, yawMix * yaw)
        }), makeMask(region.lids + predicted.lids) else { return (input, false, observation) }
        sharpen(predicted.image)
        try blendPatch()
        return (try writeBack(input, region: region), true, observation)
    }

    private static func sample(_ pixels: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int,
                               x: Double, y: Double) -> SIMD3<UInt8>? {
        guard x >= 0, y >= 0, x <= Double(width - 1), y <= Double(height - 1) else { return nil }
        let left = Int(x)
        let top = Int(y)
        let right = min(width - 1, left + 1)
        let bottom = min(height - 1, top + 1)
        let dx = Float(x - Double(left))
        let dy = Float(y - Double(top))
        func at(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let offset = y * stride + 4 * x
            return SIMD3(Float(pixels[offset]), Float(pixels[offset + 1]), Float(pixels[offset + 2]))
        }
        let upper = at(left, top) * (1 - dx) + at(right, top) * dx
        let lower = at(left, bottom) * (1 - dx) + at(right, bottom) * dx
        let c = upper * (1 - dy) + lower * dy
        return SIMD3(UInt8(clamping: Int(c.x + 0.5)), UInt8(clamping: Int(c.y + 0.5)),
                     UInt8(clamping: Int(c.z + 0.5)))
    }

    private func crop(_ input: CVPixelBuffer, region: NativeEyeRegion) throws {
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        try Self.withPixels(input, readOnly: true) { source, sourceStride in
            try Self.withPixels(patch, readOnly: false) { destination, stride in
                for y in 0..<Self.patchHeight {
                    for x in 0..<Self.patchWidth {
                        let sourcePoint = NativeEyeRegion.project(region.fromPatch, Double(x), Double(y))
                        let bgr = Self.sample(source, stride: sourceStride, width: width, height: height,
                                              x: sourcePoint.x, y: sourcePoint.y) ?? .zero
                        let output = destination + y * stride + x * 4
                        output[0] = bgr.x
                        output[1] = bgr.y
                        output[2] = bgr.z
                        output[3] = 255
                    }
                }
            }
        }
    }

    private func makeMask(_ outlines: [[CGPoint]]) -> Bool {
        guard outlines.flatMap({ $0 }).allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }
        mask.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        for outline in outlines {
            let bounds = EyeRegion.bounds(outline)
            guard !bounds.isNull && bounds.maxX >= 0 && bounds.maxY >= 0
                    && bounds.minX < 256 && bounds.minY < 64 else { continue }
            let yStart = Int(max(0, floor(bounds.minY)))
            let yEnd = Int(min(64, ceil(bounds.maxY)))
            for y in yStart..<yEnd {
                let line = Double(y) + 0.5
                var crossings = [Double]()
                for (i, a) in outline.enumerated() {
                    let b = outline[(i + 1) % outline.count]
                    if (a.y > line) != (b.y > line) {
                        crossings.append(a.x + (line - a.y) * (b.x - a.x) / (b.y - a.y))
                    }
                }
                crossings.sort()
                for index in stride(from: 0, to: crossings.count - 1, by: 2) {
                    let start = Int(max(0, min(256, ceil(crossings[index] - 0.5))))
                    let end = Int(max(0, min(256, ceil(crossings[index + 1] - 0.5))))
                    let row = (y + Self.maskOffsetY) * Self.maskWidth + Self.maskOffsetX
                    for x in start..<end { mask[row + x] = 255 }
                }
            }
        }

        // vImage subtracts each kernel entry before taking the maximum.
        // Use 255 to exclude a binary mask position.
        let kernel: [UInt8] = [255, 255, 0, 255, 255,
                               0, 0, 0, 0, 0,
                               0, 0, 0, 0, 0,
                               0, 0, 0, 0, 0,
                               255, 255, 0, 255, 255]
        for _ in 0..<3 {
            let status = mask.withUnsafeMutableBytes { source in
                dilated.withUnsafeMutableBytes { target in
                    var from = vImage_Buffer(data: source.baseAddress, height: 128, width: 512, rowBytes: 512)
                    var to = vImage_Buffer(data: target.baseAddress, height: 128, width: 512, rowBytes: 512)
                    return vImageDilate_Planar8(&from, &to, 0, 0, kernel, 5, 5, vImage_Flags(kvImageNoFlags))
                }
            }
            guard status == kvImageNoError else { return false }
            swap(&mask, &dilated)
        }
        for y in (Self.maskOffsetY - 7)..<(Self.maskOffsetY + Self.patchHeight + 7) {
            for x in Self.maskOffsetX..<(Self.maskOffsetX + Self.patchWidth) {
                let pos = y * Self.maskWidth + x
                var value: Float = 0
                for (index, weight) in gaussian.enumerated() { value += weight * Float(mask[pos + index - 7]) }
                horizontal[pos] = value
            }
        }
        return true
    }

    private func sharpen(_ image: MLMultiArray) {
        let source = image.dataPointer.assumingMemoryBound(to: Float.self)
        let stride = image.strides.map(\.intValue)
        let width = Self.patchWidth
        let height = Self.patchHeight
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<3 {
                    let value = source[(2 - channel) * stride[1] + y * stride[2] + x * stride[3]]
                    decodedBytes[(y * width + x) * 3 + channel] = Self.byte(value * 255)
                }
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<3 {
                    let pos = (y * width + x) * 3 + channel
                    let middle = Int(decodedBytes[pos])
                    let left = Int(decodedBytes[pos - (x > 0 ? 3 : 0)])
                    let right = Int(decodedBytes[pos + (x + 1 < width ? 3 : 0)])
                    let above = Int(decodedBytes[pos - (y > 0 ? width * 3 : 0)])
                    let below = Int(decodedBytes[pos + (y + 1 < height ? width * 3 : 0)])
                    sharpened[pos] = Self.byte(Float(middle) + 0.294 * Float(4 * middle - left - right - above - below))
                }
            }
        }
    }

    private static func byte(_ value: Float) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8(max(0, min(255, value.rounded())))
    }

    private func blendPatch() throws {
        try Self.withPixels(patch, readOnly: true) { pixels, stride in
            for y in 0..<Self.patchHeight {
                for x in 0..<Self.patchWidth {
                    let pos = (y + Self.maskOffsetY) * Self.maskWidth + x + Self.maskOffsetX
                    var opacity: Float = 0
                    for (i, weight) in gaussian.enumerated() {
                        opacity += weight * horizontal[pos + (i - 7) * Self.maskWidth]
                    }
                    opacity = Float(Self.byte(opacity)) / 255
                    let pixel = y * Self.patchWidth + x
                    for channel in 0..<3 {
                        let original = Float(pixels[y * stride + x * 4 + channel])
                        blended[pixel * 4 + channel] = Self.byte(original + opacity * (Float(sharpened[pixel * 3 + channel]) - original))
                    }
                    blended[pixel * 4 + 3] = 255
                }
            }
        }
    }

    private func writeBack(_ input: CVPixelBuffer, region: NativeEyeRegion) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        if scratchFrame == nil || frameWidth != width || frameHeight != height {
            let pool = try makePixelPool(width: width, height: height)
            scratchFrame = makePixelBuffer(pool)
            frameWidth = width
            frameHeight = height
        }
        guard let result = scratchFrame else {
            throw MediaError("Cannot allocate the NVIDIA output frame.")
        }
        let corners = [(0.0, 0.0), (255.0, 0.0), (0.0, 63.0), (255.0, 63.0)]
            .map { NativeEyeRegion.project(region.fromPatch, $0.0, $0.1) }
        let extent = EyeRegion.bounds(corners).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        try Self.withPixels(result, readOnly: false) { destination, stride in
            try Self.withPixels(input, readOnly: true) { source, sourceStride in
                for y in 0..<height {
                    UnsafeMutableRawPointer(destination + y * stride).copyMemory(from: source + y * sourceStride, byteCount: width * 4)
                }
            }
            if !extent.isNull && !extent.isEmpty {
                blended.withUnsafeBufferPointer { colors in
                    for y in Int(extent.minY)..<Int(extent.maxY) {
                        for x in Int(extent.minX)..<Int(extent.maxX) {
                            let p = NativeEyeRegion.project(region.toPatch, Double(x), Double(y))
                            guard let bgr = Self.sample(colors.baseAddress!, stride: 256 * 4, width: 256, height: 64,
                                                        x: p.x, y: p.y) else { continue }
                            let output = destination + y * stride + x * 4
                            output[0] = bgr.x
                            output[1] = bgr.y
                            output[2] = bgr.z
                        }
                    }
                }
            }
        }
        return result
    }

    private static func withPixels<Result>(_ buffer: CVPixelBuffer, readOnly: Bool,
                                           _ operation: (UnsafeMutablePointer<UInt8>, Int) throws -> Result) throws -> Result {
        let flags: CVPixelBufferLockFlags = readOnly ? .readOnly : []
        guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else {
            throw MediaError("Cannot lock the NVIDIA image buffer.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            throw MediaError("The NVIDIA image buffer is missing a BGRA plane.")
        }
        return try operation(bytes, CVPixelBufferGetBytesPerRow(buffer))
    }
}
