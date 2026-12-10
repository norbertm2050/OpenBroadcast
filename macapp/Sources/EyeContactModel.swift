import CoreML
import CoreVideo
import Foundation

enum CorrectionStrength: String, CaseIterable {
    case standard
    case moderate
    case gentle

    var fraction: Float {
        switch self {
        case .standard: return 1
        case .moderate: return 0.8
        case .gentle: return 0.6
        }
    }
}

enum CorrectionRange: String, CaseIterable {
    case standard
    case narrow

    var gazeThresholds: (Double, Double) {
        switch self {
        case .standard: return (20, 30)
        case .narrow: return (14, 24)
        }
    }
}

struct CorrectionOptions {
    var strength: CorrectionStrength = .standard
    var range: CorrectionRange = .standard
    var protectOcclusion = true
}

final class EyeContactModel {
    private let encoder: MLModel
    private let decoder: MLModel
    private let input: MLMultiArray
    private let gaze: MLMultiArray
    private let encoderFeatures: MLDictionaryFeatureProvider

    static func isAvailable(in resources: URL) -> Bool {
        ["encoder", "decoder"].allSatisfy { name in
            ["mlpackage", "mlmodelc"].contains { ext in
                FileManager.default.fileExists(atPath: resources.appendingPathComponent("\(name).\(ext)").path)
            }
        }
    }

    init(resources: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        func load(_ name: String) throws -> MLModel {
            let compiled = resources.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            if FileManager.default.fileExists(atPath: compiled.path) {
                return try MLModel(contentsOf: compiled, configuration: configuration)
            }
            let package = resources.appendingPathComponent("\(name).mlpackage", isDirectory: true)
            guard FileManager.default.fileExists(atPath: package.path) else {
                throw MediaError("缺少 \(name) Core ML 模型。请使用你有权使用的本地模型构建应用。")
            }
            return try MLModel(contentsOf: MLModel.compileModel(at: package), configuration: configuration)
        }
        encoder = try load("encoder")
        decoder = try load("decoder")
        input = try MLMultiArray(shape: [1, 3, 64, 256], dataType: .float32)
        gaze = try MLMultiArray(shape: [1, 2], dataType: .float32)
        // The tensor is updated in place; only its immutable feature-name mapping is shared.
        encoderFeatures = try MLDictionaryFeatureProvider(dictionary: ["input_image": input])
    }

    func predict(_ patch: CVPixelBuffer, headAmount: Float,
                 options: CorrectionOptions) throws -> (image: MLMultiArray, lids: [[CGPoint]], visibility: Float)? {
        var visibility: Float = 0
        let prediction = try predict(patch) { pitch, yaw in
            let (lower, upper) = options.range.gazeThresholds
            let degrees = Double(max(abs(pitch), abs(yaw))) * 180 / .pi
            visibility = min(1 - softRamp(degrees, from: lower, to: upper), headAmount)
            guard visibility > 0.02 else { return nil }
            let sourceFraction = 1 - options.strength.fraction * visibility
            return (sourceFraction * pitch, sourceFraction * yaw)
        }
        guard let prediction else { return nil }
        return (prediction.image, prediction.lids, visibility)
    }

    func predict(_ patch: CVPixelBuffer, target: (Float, Float) -> (Float, Float)?)
        throws -> (image: MLMultiArray, lids: [[CGPoint]])? {
        try fillInput(patch)
        let encoded = try encoder.prediction(from: encoderFeatures)
        guard let embedding = encoded.featureValue(for: "embeddings_flat")?.multiArrayValue,
              let labels = encoded.featureValue(for: "pseudo_labels_flat")?.multiArrayValue,
              labels.count >= 12 else {
            throw MediaError("编码模型输出不兼容：缺少视线张量。")
        }
        let pitch = labels[10].floatValue
        let yaw = labels[11].floatValue
        guard pitch.isFinite, yaw.isFinite, let (targetPitch, targetYaw) = target(pitch, yaw) else { return nil }
        gaze[0] = NSNumber(value: targetPitch)
        gaze[1] = NSNumber(value: targetYaw)
        let decoded = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "embeddings_flat": embedding, "pseudo_labels_flat": labels, "gaze_por": gaze,
        ]))
        guard let image = decoded.featureValue(for: "gaze_redirected_image")?.multiArrayValue,
              Self.isEyeImageTensor(image),
              let landmarks = decoded.featureValue(for: "gaze_landmarks")?.multiArrayValue,
              landmarks.count == 24 else { throw MediaError("解码模型输出不兼容：预期 256 × 64 的眼区及 24 个关键点坐标。") }
        let lids = [0..<6, 6..<12].map { range in
            range.map { i in
                CGPoint(x: (0.5 + landmarks[i].doubleValue) * 256,
                        y: (0.5 + landmarks[12 + i].doubleValue) * 64)
            }
        }
        return (image, lids)
    }

    // The decoder can also be supplied by the user. Do not index raw tensor
    // storage until both the shape and the interleaving contract are known.
    static func isEyeImageTensor(_ image: MLMultiArray) -> Bool {
        image.dataType == .float32 && image.shape.map(\.intValue) == [1, 3, 64, 256]
    }

    private func fillInput(_ patch: CVPixelBuffer) throws {
        guard CVPixelBufferLockBaseAddress(patch, .readOnly) == kCVReturnSuccess else {
            throw MediaError("Cannot read eye patch.")
        }
        defer { CVPixelBufferUnlockBaseAddress(patch, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(patch) else { throw MediaError("Cannot read eye patch.") }
        let stride = CVPixelBufferGetBytesPerRow(patch)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let values = input.dataPointer.assumingMemoryBound(to: Float32.self)
        let rowStride = input.strides[2].intValue
        let pixelStride = input.strides[3].intValue
        let channelStride = input.strides[1].intValue
        for y in 0..<64 {
            for x in 0..<256 {
                let offset = y * stride + x * 4
                let index = y * rowStride + x * pixelStride
                values[index] = Float(bytes[offset + 2]) / 255
                values[channelStride + index] = Float(bytes[offset + 1]) / 255
                values[2 * channelStride + index] = Float(bytes[offset]) / 255
            }
        }
    }
}

func transition(_ radians: Double, from lowerDegrees: Double, to upperDegrees: Double) -> Float {
    let degrees = abs(radians) * 180 / .pi
    return Float(max(0, min(1, (degrees - lowerDegrees) / (upperDegrees - lowerDegrees))))
}

func softRamp(_ value: Double, from lower: Double, to upper: Double) -> Float {
    guard value.isFinite else { return 0 }
    let x = Float(max(0, min(1, (value - lower) / (upper - lower))))
    return x * x * (3 - 2 * x)
}
