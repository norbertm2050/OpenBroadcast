import CoreGraphics
import CoreML
import CoreVideo
import Foundation

private struct ImageRegion {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

private struct DetectorCrop {
    let region: ImageRegion
    let scaleX: Float
    let scaleY: Float
    let offsetX: Float
    let offsetY: Float

    init(width: Int, height: Int) {
        let fit = min(368 / Float(width), 208 / Float(height))
        let fittedWidth = min(368, Float(width) * fit + 0.5)
        let fittedHeight = min(208, Float(height) * fit + 0.5)
        offsetX = (368 - fittedWidth) / 2
        offsetY = (208 - fittedHeight) / 2
        scaleX = fittedWidth / Float(width)
        scaleY = fittedHeight / Float(height)
        region = ImageRegion(x: Int(offsetX), y: Int(offsetY),
                             width: Int(fittedWidth), height: Int(fittedHeight))
    }
}

struct NativeFaceObservation {
    let boxes: [CGRect]
    let landmarkCrop: CGRect?
    let landmarks: [CGPoint]
    let confidence: [Float]
    let eyeRegion: NativeEyeRegion?
}

final class NativeGazeFrontend {
    private struct Candidate {
        let bounds: SIMD4<Float>
        let confidence: Float

        func overlaps(_ other: Candidate) -> Bool {
            let a = bounds
            let b = other.bounds
            let width = max(0, min(a.x + a.z, b.x + b.z) - max(a.x, b.x))
            let height = max(0, min(a.y + a.w, b.y + b.w) - max(a.y, b.y))
            let intersection = width * height
            return intersection / (a.z * a.w + b.z * b.w - intersection) >= 0.55
        }
    }

    private let detector: MLModel
    private let landmarkModel: MLModel
    private let geometry: NativeGazeGeometry
    private let detectorInput: MLMultiArray
    private let landmarkInput: MLMultiArray
    private var previousLandmarks = [CGPoint]()
    private var previousSize = CGSize.zero
    private var missedDetections = 0
    private var framesUntilDetection = 0

    init(resources: URL) throws {
        let resources = Self.frontendDirectory(in: resources)
        geometry = try NativeGazeGeometry(resources: resources)
        detector = try Self.loadModel("face-detector", resources: resources, units: .all)
        landmarkModel = try Self.loadModel("landmarks-126", resources: resources, units: .cpuOnly)
        detectorInput = try MLMultiArray(shape: [1, 3, 208, 368], dataType: .float32)
        landmarkInput = try MLMultiArray(shape: [1, 1, 80, 80], dataType: .float32)
    }

    static func isAvailable(in resources: URL) -> Bool {
        let resources = frontendDirectory(in: resources)
        let files = FileManager.default
        return files.fileExists(atPath: resources.appendingPathComponent("nvidia-geometry.json").path)
            && ["face-detector", "landmarks-126"].allSatisfy { name in
                ["mlpackage", "mlmodelc"].contains { ext in
                    files.fileExists(atPath: resources.appendingPathComponent("\(name).\(ext)").path)
                }
            }
    }

    private static func frontendDirectory(in resources: URL) -> URL {
        let nested = resources.appendingPathComponent("frontend", isDirectory: true)
        if FileManager.default.fileExists(atPath: nested.path) { return nested }
        return resources
    }

    private static func loadModel(_ name: String, resources: URL, units: MLComputeUnits) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let compiled = resources.appendingPathComponent(name + ".mlmodelc", isDirectory: true)
        if FileManager.default.fileExists(atPath: compiled.path) {
            return try MLModel(contentsOf: compiled, configuration: configuration)
        }
        let package = resources.appendingPathComponent(name + ".mlpackage", isDirectory: true)
        return try MLModel(contentsOf: MLModel.compileModel(at: package), configuration: configuration)
    }

    func resetTracking() {
        previousLandmarks.removeAll()
        missedDetections = 0
        framesUntilDetection = 0
    }

    func observe(_ pixels: CVPixelBuffer, backOffWhenEmpty: Bool = false) throws -> NativeFaceObservation {
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let size = CGSize(width: width, height: height)
        if previousSize != size {
            resetTracking()
            previousSize = size
        }
        if !previousLandmarks.isEmpty {
            let prior = EyeRegion.bounds(previousLandmarks)
            if let roi = Self.landmarkCrop(centerX: prior.midX, centerY: prior.minY + 0.4 * prior.height,
                                           side: 1.56 * max(prior.width, prior.height), width: width, height: height) {
                return try locate(in: pixels, roi: roi, boxes: [])
            }
            resetTracking()
        }

        // After repeated empty scans, try again every third frame. A tracked
        // face continues to use landmarks on every frame.
        if backOffWhenEmpty && framesUntilDetection > 0 {
            framesUntilDetection -= 1
            return NativeFaceObservation(boxes: [], landmarkCrop: nil, landmarks: [], confidence: [], eyeRegion: nil)
        }
        let full = ImageRegion(x: 0, y: 0, width: width, height: height)
        let layout = DetectorCrop(width: width, height: height)
        try fillDetectorInput(pixels, source: full, target: layout.region)
        let prediction = try detector.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input": detectorInput]))
        guard let scores = prediction.featureValue(for: "output_cov")?.multiArrayValue,
              let boxes = prediction.featureValue(for: "output_bbox")?.multiArrayValue,
              scores.count == 299, boxes.count == 1196 else {
            throw MediaError("The NVIDIA face detector did not return its score and box maps.")
        }
        let rectangles = Self.decodeBoxes(scores: scores, boxes: boxes, layout: layout, width: width, height: height)
        if backOffWhenEmpty {
            if rectangles.isEmpty {
                missedDetections = min(3, missedDetections + 1)
                if missedDetections == 3 { framesUntilDetection = 2 }
            } else {
                missedDetections = 0
                framesUntilDetection = 0
            }
        }
        guard let face = rectangles.max(by: { $0.width * $0.height < $1.width * $1.height }),
              let roi = Self.landmarkCrop(centerX: face.midX, centerY: face.midY,
                                           side: 1.2 * max(face.width, face.height), width: width, height: height) else {
            return NativeFaceObservation(boxes: rectangles, landmarkCrop: nil, landmarks: [], confidence: [], eyeRegion: nil)
        }
        return try locate(in: pixels, roi: roi, boxes: rectangles)
    }

    private func locate(in pixels: CVPixelBuffer, roi: ImageRegion, boxes: [CGRect]) throws -> NativeFaceObservation {
        try fillLandmarkInput(pixels, source: roi)
        let locations = try landmarkModel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input": landmarkInput]))
        guard let coordinates = locations.featureValue(for: "kpts")?.multiArrayValue, coordinates.count == 252,
              let confidence = locations.featureValue(for: "confidence")?.multiArrayValue, confidence.count == 126 else {
            throw MediaError("The NVIDIA landmark model did not return its coordinates and confidence.")
        }
        let sx = Double(roi.width) / 80
        let sy = Double(roi.height) / 80
        let points = (0..<126).map { index in
            CGPoint(x: coordinates[index].doubleValue * sx + Double(roi.x),
                    y: coordinates[index + 126].doubleValue * sy + Double(roi.y))
        }
        let reliability = (0..<126).map { confidence[$0].floatValue }
        let confidenceAverage = reliability.reduce(0, +) / Float(reliability.count)
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let region = points.allSatisfy { $0.x.isFinite && $0.y.isFinite }
            && confidenceAverage >= 0.15
            ? geometry.region(width: width, height: height, landmarks: points) : nil
        previousLandmarks = region == nil ? [] : points
        return NativeFaceObservation(boxes: boxes,
                                     landmarkCrop: CGRect(x: roi.x, y: roi.y, width: roi.width, height: roi.height),
                                     landmarks: points, confidence: reliability, eyeRegion: region)
    }

    private static func decodeBoxes(scores: MLMultiArray, boxes: MLMultiArray,
                                    layout: DetectorCrop, width: Int, height: Int) -> [CGRect] {
        var candidates = [Candidate]()
        for index in 0..<299 {
            let score = scores[index].floatValue
            guard score >= 0.1 else { continue }
            let x = Float(index % 23 * 16) + 0.5
            let y = Float(index / 23 * 16) + 0.5
            let left = x.addingProduct(-35, boxes[index].floatValue)
            let top = y.addingProduct(-35, boxes[index + 299].floatValue)
            let right = x.addingProduct(35, boxes[index + 598].floatValue)
            let bottom = y.addingProduct(35, boxes[index + 897].floatValue)
            guard right > left, bottom > top else { continue }
            candidates.append(Candidate(bounds: SIMD4(left, top, right - left, bottom - top), confidence: score))
        }
        // The original density cutoff includes the seed, so each connected IoU group is a cluster.
        var visited = Array(repeating: false, count: candidates.count)
        var rectangles = [CGRect]()
        for seed in candidates.indices where !visited[seed] {
            var pending = [seed]
            visited[seed] = true
            var weight: Float = 0
            var coordinates = SIMD4<Float>.zero
            var position = 0
            while position < pending.count {
                let current = candidates[pending[position]]
                position += 1
                weight += current.confidence
                coordinates += current.bounds * current.confidence
                for other in candidates.indices where !visited[other] && current.overlaps(candidates[other]) {
                    visited[other] = true
                    pending.append(other)
                }
            }
            let box = coordinates / weight
            let x = max(0, (box.x - layout.offsetX) / layout.scaleX)
            let y = max(0, (box.y - layout.offsetY) / layout.scaleY)
            let w = min(box.z / layout.scaleX, Float(width) - x)
            let h = min(box.w / layout.scaleY, Float(height) - y)
            if h > 0 && w / h >= 0.25 && w / h <= 4 {
                rectangles.append(CGRect(x: Double(x), y: Double(y), width: Double(w), height: Double(h)))
            }
        }
        return rectangles
    }

    private static func landmarkCrop(centerX: CGFloat, centerY: CGFloat, side: CGFloat,
                                     width: Int, height: Int) -> ImageRegion? {
        let size = side.rounded()
        guard size.isFinite, size >= 2, size < CGFloat(max(width, height) * 4) else { return nil }
        let x = Int((centerX - size / 2).rounded())
        let y = Int((centerY - size / 2).rounded())
        let sidePixels = Int(size)
        guard x < width, y < height, x + sidePixels > 0, y + sidePixels > 0 else { return nil }
        return ImageRegion(x: x, y: y, width: sidePixels, height: sidePixels)
    }

    private func fillDetectorInput(_ pixels: CVPixelBuffer, source: ImageRegion, target: ImageRegion) throws {
        let data = detectorInput.dataPointer.assumingMemoryBound(to: Float.self)
        let planeSize = 368 * 208
        data.update(repeating: 0, count: planeSize * 3)
        try Self.resample(pixels, source: source, width: target.width, height: target.height) { x, y, bgr in
            let index = (target.y + y) * 368 + target.x + x
            // The detector binding is BGR, while the eye encoder binding is RGB.
            data[index] = Float(bgr.x) / 255
            data[planeSize + index] = Float(bgr.y) / 255
            data[planeSize * 2 + index] = Float(bgr.z) / 255
        }
    }

    private func fillLandmarkInput(_ pixels: CVPixelBuffer, source: ImageRegion) throws {
        let data = landmarkInput.dataPointer.assumingMemoryBound(to: Float.self)
        try Self.resample(pixels, source: source, width: 80, height: 80) { x, y, bgr in
            data[y * 80 + x] = 0.114 * Float(bgr.x) + 0.587 * Float(bgr.y) + 0.299 * Float(bgr.z)
        }
    }

    // NPP supersampling integrates the footprint of each destination pixel.
    private static func resample(_ buffer: CVPixelBuffer, source: ImageRegion, width: Int, height: Int,
                                 write: (Int, Int, SIMD3<Int>) -> Void) throws {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw MediaError("Cannot read the camera frame.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            throw MediaError("The camera frame is missing a BGRA plane.")
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let sourceWidth = CVPixelBufferGetWidth(buffer)
        let sourceHeight = CVPixelBufferGetHeight(buffer)
        func spans(_ input: Int, _ output: Int) -> [[(Int, Int)]] {
            (0..<output).map { destination in
                let lo = destination * input
                let hi = lo + input
                return (lo / output...(hi - 1) / output).map { position in
                    (position, min(hi, (position + 1) * output) - max(lo, position * output))
                }
            }
        }
        let horizontal = spans(source.width, width)
        let vertical = spans(source.height, height)
        let divisor = source.width * source.height
        for (y, rows) in vertical.enumerated() {
            for (x, columns) in horizontal.enumerated() {
                var blue = 0, green = 0, red = 0
                for (row, wy) in rows {
                    let inputRow = source.y + row
                    guard inputRow >= 0 && inputRow < sourceHeight else { continue }
                    let address = bytes + inputRow * stride
                    for (column, wx) in columns {
                        let inputColumn = column + source.x
                        guard inputColumn >= 0 && inputColumn < sourceWidth else { continue }
                        let offset = inputColumn * 4
                        let weight = wx * wy
                        blue += Int(address[offset]) * weight
                        green += Int(address[offset + 1]) * weight
                        red += Int(address[offset + 2]) * weight
                    }
                }
                write(x, y, SIMD3((blue + divisor / 2) / divisor,
                                  (green + divisor / 2) / divisor,
                                  (red + divisor / 2) / divisor))
            }
        }
    }
}
