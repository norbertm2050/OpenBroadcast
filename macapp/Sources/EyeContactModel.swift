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
    }

    func predict(_ patch: CVPixelBuffer, headTransition: Float,
                 options: CorrectionOptions) throws -> (image: MLMultiArray, lids: [[CGPoint]])? {
        try predict(patch) { pitch, yaw in
            let (lower, upper) = options.range.gazeThresholds
            let gazeTransition = transition(Double(max(abs(pitch), abs(yaw))), from: lower, to: upper)
            let sourceFraction = 1 - options.strength.fraction * (1 - max(gazeTransition, headTransition))
            guard sourceFraction < 0.98 else { return nil }
            return (sourceFraction * pitch, sourceFraction * yaw)
        }
    }

    func predict(_ patch: CVPixelBuffer, target: (Float, Float) -> (Float, Float)?)
        throws -> (image: MLMultiArray, lids: [[CGPoint]])? {
        try fillInput(patch)
        let encoded = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_image": input]))
        guard let embedding = encoded.featureValue(for: "embeddings_flat")?.multiArrayValue,
              let labels = encoded.featureValue(for: "pseudo_labels_flat")?.multiArrayValue else {
            throw MediaError("The encoder did not return its gaze tensors.")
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
              image.dataType == .float32,
              let landmarks = decoded.featureValue(for: "gaze_landmarks")?.multiArrayValue,
              landmarks.count == 24 else { throw MediaError("The decoder did not return an eye patch and landmarks.") }
        let lids = [0..<6, 6..<12].map { range in
            range.map { i in
                CGPoint(x: (0.5 + landmarks[i].doubleValue) * 256,
                        y: (0.5 + landmarks[12 + i].doubleValue) * 64)
            }
        }
        return (image, lids)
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
