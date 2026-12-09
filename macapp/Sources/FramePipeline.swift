import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import Metal
import Vision

enum Framing: String, CaseIterable {
    case original, close, closer, double

    var zoom: CGFloat {
        switch self {
        case .original: return 1
        case .close: return 1.25
        case .closer: return 1.5
        case .double: return 2
        }
    }

    var title: String {
        switch self {
        case .original: return "原始画面"
        case .close: return "1.25×"
        case .closer: return "1.5×"
        case .double: return "2×"
        }
    }
}

struct EyeRegion {
    let center: CGPoint
    let width: CGFloat
    let angle: CGFloat
    let lids: [[CGPoint]]
    let headTransition: Float

    var toPatch: CGAffineTransform {
        let scale = 256 / width
        let a = scale * cos(angle)
        let b = -scale * sin(angle)
        let c = -b
        let d = a
        return CGAffineTransform(a: a, b: b, c: c, d: d,
                                 tx: 128 - a * center.x - c * center.y,
                                 ty: 32 - b * center.x - d * center.y)
    }

    static func detect(_ buffer: CVPixelBuffer) throws -> EyeRegion? {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        let rectangles = VNDetectFaceRectanglesRequest()
        rectangles.revision = VNDetectFaceRectanglesRequestRevision3
        try handler.perform([rectangles])
        guard let pose = rectangles.results?.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) else { return nil }
        let headYaw = transition(pose.yaw?.doubleValue ?? 0, from: 25, to: 30)
        let headPitch = transition(pose.pitch?.doubleValue ?? 0, from: 15, to: 25)
        let headTransition = max(headYaw, headPitch)
        guard headTransition < 0.98 else { return nil }
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = [pose]
        try handler.perform([request])
        guard let face = request.results?.first,
        let left = face.landmarks?.leftEye?.normalizedPoints,
        let right = face.landmarks?.rightEye?.normalizedPoints,
        !left.isEmpty, !right.isEmpty else { return nil }
        let imageW = CGFloat(CVPixelBufferGetWidth(buffer))
        let imageH = CGFloat(CVPixelBufferGetHeight(buffer))
        let box = face.boundingBox
        func inFrame(_ points: [CGPoint]) -> [CGPoint] {
            points.map { CGPoint(x: (box.minX + $0.x * box.width) * imageW,
                                 y: (box.minY + $0.y * box.height) * imageH) }
        }
        func center(_ points: [CGPoint]) -> CGPoint {
            CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count),
                    y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
        }
        let eyes = [inFrame(left), inFrame(right)].sorted { center($0).x < center($1).x }
        let first = center(eyes[0])
        let second = center(eyes[1])
        let distance = hypot(second.x - first.x, second.y - first.y)
        let angle = atan2(second.y - first.y, second.x - first.x)
        guard distance >= 20, abs(angle) < 0.60 else { return nil }

        // Estimate the projected crop from Vision's eye landmarks. The native
        // reference crops span about 1.7 times the distance between the eyes.
        let center = CGPoint(x: (first.x + second.x) / 2 + 0.04 * distance * sin(angle),
                             y: (first.y + second.y) / 2 - 0.04 * distance * cos(angle))
        let region = EyeRegion(center: center, width: 1.70 * distance, angle: angle,
                               lids: eyes, headTransition: headTransition)
        let eyeExtent = CGRect(x: 0, y: 0, width: 256, height: 64).applying(region.toPatch.inverted())
        guard CGRect(x: 0, y: 0, width: imageW, height: imageH).contains(eyeExtent) else { return nil }
        // Measure lid opening in the roll-corrected crop to avoid treating tilt as an open eye.
        return region.lidsInPatch.allSatisfy { eye in
            let bounds = EyeRegion.bounds(eye)
            return bounds.width >= 14 && bounds.height >= 0.13 * bounds.width
        } ? region : nil
    }

    var lidsInPatch: [[CGPoint]] {
        let transform = toPatch
        return lids.map { eye in
            eye.map { point in
                let patch = point.applying(transform)
                return CGPoint(x: patch.x, y: 64 - patch.y)
            }
        }
    }

    static func bounds(_ points: [CGPoint]) -> CGRect {
        points.reduce(.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }
}

final class FramePipeline {
    static let width = 1280
    static let height = 720
    private let outputBounds: CGRect
    private let patchBounds = CGRect(x: 0, y: 0, width: 256, height: 64)
    private let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let model: EyeContactModel?
    private let resources: URL
    let optimizedUsesVision: Bool
    var framing: Framing = .original
    private var nativeProcessor: NativeGazeProcessor?
    private var gazeFrontend: NativeGazeFrontend?
    private let outputPool: CVPixelBufferPool
    private let inputPatch: CVPixelBuffer
    private let overlayPatch: CVPixelBuffer
    private var mask = [UInt8](repeating: 0, count: 256 * 64)
    private var dilatedMask = [UInt8](repeating: 0, count: 256 * 64)
    private var featheredMask = [UInt8](repeating: 0, count: 256 * 64)
    private var correctedPixels = [UInt8](repeating: 0, count: 256 * 64 * 3)
    private let gaussian: [Float] = {
        let weights = (-7...7).map { exp(-0.5 * pow(Float($0) / 3.4, 2)) }
        let sum = weights.reduce(0, +)
        return weights.map { $0 / sum }
    }()

    init(resources: URL, loadModels: Bool = true,
         outputSize: CGSize = CGSize(width: FramePipeline.width, height: FramePipeline.height)) throws {
        self.resources = resources
        outputBounds = CGRect(origin: .zero, size: outputSize)
        optimizedUsesVision = !NativeGazeFrontend.isAvailable(in: resources)
        context = MTLCreateSystemDefaultDevice().map {
            CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
        } ?? CIContext(options: [.cacheIntermediates: false])
        model = loadModels ? try EyeContactModel(resources: resources) : nil
        outputPool = try makePixelPool(width: Int(outputSize.width), height: Int(outputSize.height))
        let patchPool = try makePixelPool(width: 256, height: 64)
        guard let a = makePixelBuffer(patchPool), let b = makePixelBuffer(patchPool) else {
            throw MediaError("Cannot allocate eye patch buffers.")
        }
        inputPatch = a
        overlayPatch = b
    }

    func prepareOfflineTracker() throws {
        if gazeFrontend == nil && !optimizedUsesVision {
            gazeFrontend = try NativeGazeFrontend(resources: resources)
        }
    }

    func process(_ buffer: CVPixelBuffer, region: EyeRegion?,
                 options: CorrectionOptions = CorrectionOptions()) throws -> (CVPixelBuffer, Bool)? {
        guard let output = makePixelBuffer(outputPool) else { return nil }
        let frame = CIImage(cvPixelBuffer: buffer)
        var image = frame
        var corrected = false
        if let model, let region, region.headTransition < 0.98 {
            context.render(frame.transformed(by: region.toPatch), to: inputPatch,
                           bounds: patchBounds, colorSpace: colorSpace)
            let originalLids = region.lidsInPatch
            if (!options.protectOcclusion || hasVisibleEyeTexture(originalLids)),
               let (tensor, lids) = try model.predict(inputPatch, headTransition: region.headTransition, options: options),
               makeMask(original: originalLids, corrected: lids) {
                try fillOverlay(tensor)
                let patch = CIImage(cvPixelBuffer: overlayPatch, options: [.colorSpace: colorSpace])
                image = patch.transformed(by: region.toPatch.inverted()).composited(over: frame)
                corrected = true
            }
        }
        renderOutput(image, to: output, sourceExtent: frame.extent)
        return (output, corrected)
    }

    func processOptimized(_ buffer: CVPixelBuffer, options: CorrectionOptions,
                          visionRegion: EyeRegion? = nil) throws -> (CVPixelBuffer, Bool)? {
        try prepareOfflineTracker()
        guard let frontend = gazeFrontend else {
            return try process(buffer, region: visionRegion, options: options)
        }
        let observation = try frontend.observe(buffer, backOffWhenEmpty: true)
        return try processTracked(buffer, eyeRegion: observation.eyeRegion, options: options)
    }

    func processTracked(_ buffer: CVPixelBuffer, eyeRegion: NativeEyeRegion?,
                        options: CorrectionOptions) throws -> (CVPixelBuffer, Bool)? {
        guard let output = makePixelBuffer(outputPool) else { return nil }
        let frame = CIImage(cvPixelBuffer: buffer)
        if let model, let region = eyeRegion {
            let head = max(transition(region.relativePitch, from: 15, to: 25),
                           transition(region.relativeYaw, from: 25, to: 30))
            if head < 0.98, hasOpenEyes(region.lids), let transforms = perspectiveTransforms(region, frame: frame) {
                context.render(transforms.crop, to: inputPatch, bounds: patchBounds, colorSpace: colorSpace)
                if (!options.protectOcclusion || hasVisibleEyeTexture(region.lids)),
                   let (tensor, lids) = try model.predict(inputPatch, headTransition: head, options: options),
                   makeMask(original: region.lids, corrected: lids) {
                    try fillOverlay(tensor)
                    let patch = CIImage(cvPixelBuffer: overlayPatch, options: [.colorSpace: colorSpace])
                    let overlay = perspective(patch, extent: patchBounds, corners: transforms.frameCorners)
                    renderOutput(overlay.composited(over: frame), to: output, sourceExtent: frame.extent)
                    return (output, true)
                }
            }
        }
        renderOutput(frame, to: output, sourceExtent: frame.extent)
        return (output, false)
    }

    private func hasOpenEyes(_ lids: [[CGPoint]]) -> Bool {
        lids.allSatisfy {
            let box = EyeRegion.bounds($0)
            return box.width >= 14 && box.height >= 0.13 * box.width
        }
    }

    private func perspective(_ image: CIImage, extent: CGRect, corners: [CGPoint]) -> CIImage {
        image.applyingFilter("CIPerspectiveTransformWithExtent", parameters: [
            "inputExtent": CIVector(cgRect: extent),
            "inputTopLeft": CIVector(cgPoint: corners[0]),
            "inputTopRight": CIVector(cgPoint: corners[1]),
            "inputBottomRight": CIVector(cgPoint: corners[2]),
            "inputBottomLeft": CIVector(cgPoint: corners[3]),
        ])
    }

    private func perspectiveTransforms(_ region: NativeEyeRegion, frame: CIImage)
        -> (crop: CIImage, frameCorners: [CGPoint])? {
        func corners(of extent: CGRect) -> [CGPoint] {
            [CGPoint(x: extent.minX, y: extent.maxY), CGPoint(x: extent.maxX, y: extent.maxY),
             CGPoint(x: extent.maxX, y: extent.minY), CGPoint(x: extent.minX, y: extent.minY)]
        }
        // Native transforms use top-left integer pixel centers. Core Image uses
        // bottom-left coordinates with the centers at half-integer positions.
        let frameCorners = corners(of: patchBounds).map {
            let p = NativeEyeRegion.project(region.fromPatch, $0.x - 0.5, 63.5 - $0.y)
            return CGPoint(x: p.x + 0.5, y: frame.extent.height - 0.5 - p.y)
        }
        guard frameCorners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              frame.extent.contains(EyeRegion.bounds(frameCorners)) else { return nil }
        let source = EyeRegion.bounds(frameCorners).insetBy(dx: -1, dy: -1)
            .integral.intersection(frame.extent)
        let cropCorners = corners(of: source).map {
            let p = NativeEyeRegion.project(region.toPatch, $0.x - 0.5, frame.extent.height - 0.5 - $0.y)
            return CGPoint(x: p.x + 0.5, y: 63.5 - p.y)
        }
        guard cropCorners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let crop = perspective(frame.cropped(to: source), extent: source, corners: cropCorners)
            .cropped(to: patchBounds)
        return (crop, frameCorners)
    }

    func processNative(_ buffer: CVPixelBuffer) throws -> (CVPixelBuffer, Bool)? {
        guard let model else { throw MediaError("Eye Contact requires the local gaze models.") }
        guard let output = makePixelBuffer(outputPool) else { return nil }
        if nativeProcessor == nil {
            try prepareOfflineTracker()
            if let gazeFrontend { nativeProcessor = try NativeGazeProcessor(frontend: gazeFrontend) }
        }
        guard let nativeProcessor else { return nil }
        let result = try nativeProcessor.process(buffer, model: model)
        let image = CIImage(cvPixelBuffer: result.pixels)
        renderOutput(image, to: output, sourceExtent: image.extent)
        return (output, result.corrected)
    }

    func resetTracking() {
        gazeFrontend?.resetTracking()
    }

    private func renderOutput(_ image: CIImage, to output: CVPixelBuffer, sourceExtent: CGRect) {
        if sourceExtent == outputBounds && framing == .original {
            context.render(image, to: output, bounds: outputBounds, colorSpace: colorSpace)
            return
        }
        let zoom = framing.zoom
        let crop = sourceExtent.insetBy(dx: sourceExtent.width * (1 - 1 / zoom) / 2,
                                        dy: sourceExtent.height * (1 - 1 / zoom) / 2)
        let scale = min(outputBounds.width / crop.width, outputBounds.height / crop.height)
        let translate = CGAffineTransform(translationX: outputBounds.midX - crop.midX * scale,
                                          y: outputBounds.midY - crop.midY * scale)
        let fitted = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale).concatenating(translate))
        context.render(fitted.composited(over: CIImage(color: .black).cropped(to: outputBounds)),
                       to: output, bounds: outputBounds, colorSpace: colorSpace)
    }

    private func hasVisibleEyeTexture(_ eyelids: [[CGPoint]]) -> Bool {
        guard CVPixelBufferLockBaseAddress(inputPatch, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(inputPatch, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(inputPatch)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let stride = CVPixelBufferGetBytesPerRow(inputPatch)
        return eyelids.allSatisfy { points in
            let bounds = EyeRegion.bounds(points)
            let center = bounds.insetBy(dx: bounds.width * 0.22, dy: bounds.height * 0.22)
                .integral.intersection(patchBounds)
            guard center.width >= 5, center.height >= 3 else { return false }
            var histogram = [Int](repeating: 0, count: 256)
            for y in Int(center.minY)..<Int(center.maxY) {
                for x in Int(center.minX)..<Int(center.maxX) {
                    let offset = y * stride + x * 4
                    let luminance = (54 * Int(bytes[offset + 2]) + 183 * Int(bytes[offset + 1]) + 19 * Int(bytes[offset])) >> 8
                    histogram[luminance] += 1
                }
            }
            // Check the central part of each eye. A near-uniform patch may be
            // behind an opaque object or too blurred to redirect reliably.
            let pixels = Int(center.width * center.height)
            var seen = 0
            var lower = 0
            for (level, count) in histogram.enumerated() {
                let wasBelowLower = seen < pixels / 10
                seen += count
                if wasBelowLower && seen >= pixels / 10 { lower = level }
                if seen >= (pixels * 9) / 10 { return level - lower >= 7 }
            }
            return false
        }
    }

    private func makeMask(original: [[CGPoint]], corrected: [[CGPoint]]) -> Bool {
        for (originalLid, correctedLid) in zip(original, corrected) {
            guard correctedLid.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }
            let a = EyeRegion.bounds(originalLid)
            let b = EyeRegion.bounds(correctedLid)
            guard patchBounds.contains(b), a.insetBy(dx: -24, dy: -12).contains(b),
                  b.width >= a.width * 0.5, b.height >= 3, b.height <= a.height * 1.8 else { return false }
        }
        let rasterized = mask.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: 256, height: 64,
                                         bitsPerComponent: 8, bytesPerRow: 256,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            canvas.setFillColor(gray: 0, alpha: 1)
            canvas.fill(patchBounds)
            canvas.translateBy(x: 0, y: 64)
            canvas.scaleBy(x: 1, y: -1)
            canvas.setFillColor(gray: 1, alpha: 1)
            for lid in original + corrected {
                canvas.beginPath()
                canvas.addLines(between: lid)
                canvas.closePath()
                canvas.fillPath()
            }
            return true
        }
        guard rasterized else { return false }
        return mask.withUnsafeMutableBytes { maskBytes in
            dilatedMask.withUnsafeMutableBytes { dilatedBytes in
                featheredMask.withUnsafeMutableBytes { featheredBytes in
                    var source = vImage_Buffer(data: maskBytes.baseAddress, height: 64, width: 256, rowBytes: 256)
                    var dilated = vImage_Buffer(data: dilatedBytes.baseAddress, height: 64, width: 256, rowBytes: 256)
                    var feathered = vImage_Buffer(data: featheredBytes.baseAddress, height: 64, width: 256, rowBytes: 256)
                    let flags = vImage_Flags(kvImageEdgeExtend)
                    guard vImageMax_Planar8(&source, &dilated, nil, 0, 0, 11, 11, flags) == kvImageNoError else {
                        return false
                    }
                    return vImageSepConvolve_Planar8(&dilated, &feathered, nil, 0, 0,
                                                    gaussian, 15, gaussian, 15, 0, 0, flags) == kvImageNoError
                }
            }
        }
    }

    private func fillOverlay(_ tensor: MLMultiArray) throws {
        CVPixelBufferLockBaseAddress(overlayPatch, [])
        defer { CVPixelBufferUnlockBaseAddress(overlayPatch, []) }
        guard let base = CVPixelBufferGetBaseAddress(overlayPatch) else {
            throw MediaError("Cannot write eye patch.")
        }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(overlayPatch)
        let values = tensor.dataPointer.assumingMemoryBound(to: Float.self)
        let rowStride = tensor.strides[2].intValue
        let pixelStride = tensor.strides[3].intValue
        let channelStride = tensor.strides[1].intValue
        func byte(_ value: Float) -> UInt8 {
            value.isFinite ? UInt8((max(0, min(1, value)) * 255).rounded()) : 0
        }
        for y in 0..<64 {
            for x in 0..<256 {
                let index = y * rowStride + x * pixelStride
                let pixel = (y * 256 + x) * 3
                correctedPixels[pixel] = byte(values[channelStride * 2 + index])
                correctedPixels[pixel + 1] = byte(values[channelStride + index])
                correctedPixels[pixel + 2] = byte(values[index])
            }
        }
        for y in 0..<64 {
            for x in 0..<256 {
                let pixel = y * stride + x * 4
                // Taper near the crop boundary before inverse sampling.
                let edge = min(x, 255 - x, y, 63 - y)
                guard edge > 0 else {
                    for channel in 0..<4 { pixels[pixel + channel] = 0 }
                    continue
                }
                let i = y * 256 + x
                let alpha = Float(featheredMask[i]) / 255 * min(1, Float(edge) / 5)
                if alpha > 0 {
                    for channel in 0..<3 {
                        let j = i * 3 + channel
                        let center = Float(correctedPixels[j])
                        let sum = Float(correctedPixels[j - 3]) + Float(correctedPixels[j + 3])
                            + Float(correctedPixels[j - 768]) + Float(correctedPixels[j + 768])
                        let sharpened = center + 0.294 * (4 * center - sum)
                        pixels[pixel + channel] = byte(max(0, min(255, sharpened)) / 255 * alpha)
                    }
                } else {
                    for channel in 0..<3 { pixels[pixel + channel] = 0 }
                }
                pixels[pixel + 3] = byte(alpha)
            }
        }
    }
}
