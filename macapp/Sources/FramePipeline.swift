import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import Metal
import Vision

struct Framing: Equatable {
    static let original = Framing(areaPercent: 100)
    let areaPercent: Double

    init(areaPercent: Double) {
        self.areaPercent = areaPercent.isFinite ? max(20, min(100, areaPercent)) : 100
    }

    init(savedPercent: NSNumber?, legacy: String?) {
        if let savedPercent {
            self.init(areaPercent: savedPercent.doubleValue)
        } else {
            let oldZoom: Double
            switch legacy {
            case "close": oldZoom = 1.25
            case "closer": oldZoom = 1.5
            case "double": oldZoom = 2
            default: oldZoom = 1
            }
            self.init(areaPercent: 100 / (oldZoom * oldZoom))
        }
    }

    // The percentage measures visible area, not side length.
    var zoom: CGFloat { CGFloat(sqrt(100 / areaPercent)) }
}

struct EyeRegion {
    let center: CGPoint
    let width: CGFloat
    let angle: CGFloat
    let lids: [[CGPoint]]
    let pitch: Double
    let yaw: Double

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
        let yaw = pose.yaw?.doubleValue ?? 0
        let pitch = pose.pitch?.doubleValue ?? 0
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
                               lids: eyes, pitch: pitch, yaw: yaw)
        let eyeExtent = CGRect(x: 0, y: 0, width: 256, height: 64).applying(region.toPatch.inverted())
        guard CGRect(x: 0, y: 0, width: imageW, height: imageH).contains(eyeExtent) else { return nil }
        return region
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

// State is opacity only; geometry and pixels always belong to the current frame.
private struct EyeVisibilityGate {
    var opacity: Float = 0
    var reacquiring = false
    var goodSamples = 0
    var initialized = false

    mutating func reject() {
        opacity = 0
        goodSamples = 0
        reacquiring = true
        initialized = true
    }

    mutating func update(_ local: Float, visibility: Float, interval: TimeInterval) -> Float {
        let target = min(local, visibility)
        guard target.isFinite, target > 0.02 else { reject(); return 0 }
        if reacquiring {
            // After a loss do not flash from a single good frame or chatter at the cutoff.
            guard local >= 0.10 else { reject(); return 0 }
            goodSamples += 1
            guard goodSamples >= 2 else { return 0 }
            reacquiring = false
        }
        opacity = initialized ? min(target, opacity + Float(interval) * 7.5) : target
        initialized = true
        return opacity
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
    private var visibilityGates = [EyeVisibilityGate(), EyeVisibilityGate()]
    private var previousFrameTime: TimeInterval?
    private var previousPositiveInterval: TimeInterval?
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
                 options: CorrectionOptions = CorrectionOptions(),
                 frameTime: TimeInterval? = nil) throws -> (CVPixelBuffer, Bool)? {
        let interval = frameInterval(frameTime)
        guard let output = makePixelBuffer(outputPool) else { return nil }
        let frame = CIImage(cvPixelBuffer: buffer)
        if let region {
            let head = Self.headAmount(pitch: region.pitch, yaw: region.yaw, roll: region.angle)
            if let patch = try correctedPatch(frame.transformed(by: region.toPatch), lids: region.lidsInPatch,
                                              head: head, options: options, interval: interval) {
                let overlay = patch.transformed(by: region.toPatch.inverted())
                renderOutput(overlay.composited(over: frame), to: output, sourceExtent: frame.extent)
                return (output, true)
            }
            return originalFrame(frame, to: output, didEvaluateEyes: true)
        }
        return originalFrame(frame, to: output)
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
                        options: CorrectionOptions, frameTime: TimeInterval? = nil) throws -> (CVPixelBuffer, Bool)? {
        let interval = frameInterval(frameTime)
        guard let output = makePixelBuffer(outputPool) else { return nil }
        let frame = CIImage(cvPixelBuffer: buffer)
        if let region = eyeRegion {
            let head = Self.headAmount(pitch: region.relativePitch, yaw: region.relativeYaw, roll: region.relativeRoll)
            if head > 0.02, let transforms = perspectiveTransforms(region, frame: frame) {
                if let patch = try correctedPatch(transforms.crop, lids: region.lids, head: head,
                                                  options: options, interval: interval, safeLid: transforms.safeLid) {
                    let overlay = perspective(patch, extent: patchBounds, corners: transforms.frameCorners)
                    renderOutput(overlay.composited(over: frame), to: output, sourceExtent: frame.extent)
                    return (output, true)
                }
                return originalFrame(frame, to: output, didEvaluateEyes: true)
            }
        }
        return originalFrame(frame, to: output)
    }

    private func rejectEyes() {
        visibilityGates[0].reject()
        visibilityGates[1].reject()
    }

    private func originalFrame(_ frame: CIImage, to output: CVPixelBuffer,
                               didEvaluateEyes: Bool = false) -> (CVPixelBuffer, Bool) {
        if !didEvaluateEyes { rejectEyes() }
        renderOutput(frame, to: output, sourceExtent: frame.extent)
        return (output, false)
    }

    private static func headAmount(pitch: Double, yaw: Double, roll: Double) -> Float {
        guard pitch.isFinite, yaw.isFinite, roll.isFinite else { return 0 }
        let scale = 180 / Double.pi
        return 1 - max(softRamp(abs(pitch) * scale, from: 15, to: 25),
                       softRamp(abs(yaw) * scale, from: 20, to: 30),
                       softRamp(abs(roll) * scale, from: 14, to: 30))
    }

    private func frameInterval(_ time: TimeInterval?) -> TimeInterval {
        defer { previousFrameTime = time }
        guard let time, let previousFrameTime else { return 1 / 30 }
        let elapsed = time - previousFrameTime
        guard elapsed.isFinite, elapsed > 0 else {
            rejectEyes()
            previousPositiveInterval = nil
            return 1 / 30
        }
        // A gap is relative to the recent delivered cadence, not a fixed
        // cutoff that rejects every good sample at 5/6 Hz. A real pause still
        // drops the old visibility; never retain old geometry or eye pixels.
        let gapLimit = max(0.15, min(0.40, 1.75 * (previousPositiveInterval ?? 1 / 30)))
        previousPositiveInterval = min(0.40, elapsed)
        if elapsed > gapLimit { rejectEyes() }
        return min(0.050, elapsed)
    }

    private func correctedPatch(_ crop: CIImage, lids: [[CGPoint]], head: Float,
                                options: CorrectionOptions, interval: TimeInterval,
                                safeLid: (([CGPoint]) -> Bool)? = nil) throws -> CIImage? {
        guard let model, head > 0.02, lids.count == 2 else { rejectEyes(); return nil }
        var amounts = lids.map { eye -> Float in
            guard eye.count >= 3, eye.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return 0 }
            let box = EyeRegion.bounds(eye)
            guard box.width > 0, patchBounds.contains(box) else { return 0 }
            return min(softRamp(box.width, from: 14, to: 18),
                       softRamp(box.height / box.width, from: 0.13, to: 0.18))
        }
        guard amounts.contains(where: { $0 > 0.02 }) else { rejectEyes(); return nil }
        context.render(crop, to: inputPatch, bounds: patchBounds, colorSpace: colorSpace)
        if options.protectOcclusion {
            let textures = eyeTextureAmounts(lids, candidates: amounts)
            amounts[0] = min(amounts[0], textures[0])
            amounts[1] = min(amounts[1], textures[1])
        }
        guard amounts.contains(where: { $0 > 0.02 }),
              let result = try model.predict(inputPatch, headAmount: head, options: options),
              result.lids.count == 2 else { rejectEyes(); return nil }
        for i in 0..<2 {
            if amounts[i] > 0.02 {
                if let safeLid, !safeLid(result.lids[i]) { rejectEyes(); return nil }
                amounts[i] = min(amounts[i],
                                 decodedEyeAmount(original: lids[i], corrected: result.lids[i]))
            }
            amounts[i] = visibilityGates[i].update(amounts[i], visibility: result.visibility, interval: interval)
        }
        let peak = max(amounts[0], amounts[1])
        guard peak > 0.02 else { return nil }
        guard makeMask(original: lids, corrected: result.lids,
                       gains: [amounts[0] / peak, amounts[1] / peak]) else { rejectEyes(); return nil }
        try fillOverlay(result.image, opacity: peak)
        return CIImage(cvPixelBuffer: overlayPatch, options: [.colorSpace: colorSpace])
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
        -> (crop: CIImage, frameCorners: [CGPoint], safeLid: (([CGPoint]) -> Bool)?)? {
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
        guard frameCorners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let footprint = EyeRegion.bounds(frameCorners)
        let expanded = footprint.insetBy(dx: -1, dy: -1).integral
        let source: CGRect
        let sourceImage: CIImage
        let safeLid: (([CGPoint]) -> Bool)?
        if frame.extent.contains(footprint) {
            // Exact legacy sampling for the common fully visible crop.
            source = expanded.intersection(frame.extent)
            sourceImage = frame
            safeLid = nil
        } else {
            // A few missing context pixels are not a missing eye. Extend
            // context only; no synthesized eye/feather pixels may touch the
            // extension. Check both source and decoded lids before compositing.
            let marginX = min(4, footprint.width * 0.025)
            let marginY = min(4, footprint.height * 0.04)
            guard frame.extent.insetBy(dx: -marginX, dy: -marginY).contains(footprint) else { return nil }
            let real = frame.extent.insetBy(dx: 1, dy: 1)
            let frameHeight = frame.extent.height
            let check: ([CGPoint]) -> Bool = { points in
                guard points.count >= 3, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }
                // Maximum-filter radius 5 + Gaussian radius 7 + interpolation.
                let support = EyeRegion.bounds(points).insetBy(dx: -14, dy: -14)
                return corners(of: support).allSatisfy {
                    let p = NativeEyeRegion.project(region.fromPatch, $0.x, $0.y)
                    return p.x.isFinite && p.y.isFinite &&
                           real.contains(CGPoint(x: p.x + 0.5, y: frameHeight - 0.5 - p.y))
                }
            }
            guard region.lids.count == 2, region.lids.allSatisfy(check) else { return nil }
            source = expanded
            sourceImage = frame.clampedToExtent()
            safeLid = check
        }
        let cropCorners = corners(of: source).map {
            let p = NativeEyeRegion.project(region.toPatch, $0.x - 0.5, frame.extent.height - 0.5 - $0.y)
            return CGPoint(x: p.x + 0.5, y: 63.5 - p.y)
        }
        guard cropCorners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let crop = perspective(sourceImage.cropped(to: source), extent: source, corners: cropCorners)
            .cropped(to: patchBounds)
        return (crop, frameCorners, safeLid)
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
        visibilityGates = [EyeVisibilityGate(), EyeVisibilityGate()]
        previousFrameTime = nil
        previousPositiveInterval = nil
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

    private func eyeTextureAmounts(_ eyelids: [[CGPoint]], candidates: [Float]) -> [Float] {
        guard CVPixelBufferLockBaseAddress(inputPatch, .readOnly) == kCVReturnSuccess else { return [0, 0] }
        defer { CVPixelBufferUnlockBaseAddress(inputPatch, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(inputPatch)?.assumingMemoryBound(to: UInt8.self) else { return [0, 0] }
        let stride = CVPixelBufferGetBytesPerRow(inputPatch)
        return eyelids.indices.map { i -> Float in
            guard candidates[i] > 0.02 else { return 0 }
            let bounds = EyeRegion.bounds(eyelids[i])
            let center = bounds.insetBy(dx: bounds.width * 0.22, dy: bounds.height * 0.22)
                .integral.intersection(patchBounds)
            guard center.width >= 5, center.height >= 3 else { return 0 }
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
                if seen >= (pixels * 9) / 10 {
                    return softRamp(Double(level - lower), from: 6, to: 12)
                }
            }
            return 0
        }
    }

    private func decodedEyeAmount(original: [CGPoint], corrected: [CGPoint]) -> Float {
        guard corrected.count >= 3, corrected.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return 0 }
        let a = EyeRegion.bounds(original)
        let b = EyeRegion.bounds(corrected)
        guard a.width > 0, a.height > 0, patchBounds.contains(b),
              a.insetBy(dx: -24, dy: -12).contains(b) else { return 0 }
        return min(softRamp(b.width / a.width, from: 0.5, to: 0.65),
                   softRamp(b.height, from: 3, to: 4.5),
                   1 - softRamp(b.height / a.height, from: 1.55, to: 1.8))
    }

    private func makeMask(original: [[CGPoint]], corrected: [[CGPoint]], gains: [Float]) -> Bool {
        let rasterized = mask.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: 256, height: 64,
                                         bitsPerComponent: 8, bytesPerRow: 256,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            canvas.setFillColor(gray: 0, alpha: 1)
            canvas.fill(patchBounds)
            canvas.translateBy(x: 0, y: 64)
            canvas.scaleBy(x: 1, y: -1)
            for i in 0..<2 where gains[i] > 0 {
                canvas.setFillColor(gray: CGFloat(gains[i]), alpha: 1)
                for lid in [original[i], corrected[i]] {
                    canvas.beginPath()
                    canvas.addLines(between: lid)
                    canvas.closePath()
                    canvas.fillPath()
                }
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

    private func fillOverlay(_ tensor: MLMultiArray, opacity: Float) throws {
        guard CVPixelBufferLockBaseAddress(overlayPatch, []) == kCVReturnSuccess else {
            throw MediaError("Cannot lock eye patch.")
        }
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
        // Only convert pixels within the feathered mask plus the single-pixel
        // halo read by sharpening. Scan the actual mask, not inferred geometry.
        var minX = 255, minY = 63, maxX = 0, maxY = 0
        for y in 1..<63 {
            for x in 1..<255 where featheredMask[y * 256 + x] != 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        memset(base, 0, stride * 64)
        guard minX <= maxX, minY <= maxY else { return }
        for y in (minY - 1)...(maxY + 1) {
            for x in (minX - 1)...(maxX + 1) {
                let index = y * rowStride + x * pixelStride
                let pixel = (y * 256 + x) * 3
                correctedPixels[pixel] = byte(values[channelStride * 2 + index])
                correctedPixels[pixel + 1] = byte(values[channelStride + index])
                correctedPixels[pixel + 2] = byte(values[index])
            }
        }
        for y in minY...maxY {
            for x in minX...maxX {
                let i = y * 256 + x
                guard featheredMask[i] != 0 else { continue }
                let pixel = y * stride + x * 4
                // Taper near the crop boundary before inverse sampling.
                let edge = min(x, 255 - x, y, 63 - y)
                let alpha = opacity * Float(featheredMask[i]) / 255 * min(1, Float(edge) / 5)
                for channel in 0..<3 {
                    let j = i * 3 + channel
                    let center = Float(correctedPixels[j])
                    let sum = Float(correctedPixels[j - 3]) + Float(correctedPixels[j + 3])
                        + Float(correctedPixels[j - 768]) + Float(correctedPixels[j + 768])
                    let sharpened = center + 0.294 * (4 * center - sum)
                    pixels[pixel + channel] = byte(max(0, min(255, sharpened)) / 255 * alpha)
                }
                pixels[pixel + 3] = byte(alpha)
            }
        }
    }
}
