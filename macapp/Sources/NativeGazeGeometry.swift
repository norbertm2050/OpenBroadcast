import CoreGraphics
import Foundation
import simd

struct NativeEyeRegion {
    let toPatch: simd_double3x3
    let fromPatch: simd_double3x3
    let lids: [[CGPoint]]
    let relativePitch: Double
    let relativeYaw: Double
    let relativeRoll: Double

    static func project(_ matrix: simd_double3x3, _ x: Double, _ y: Double) -> CGPoint {
        let p = matrix * SIMD3(x, y, 1)
        return CGPoint(x: p.x / p.z, y: p.y / p.z)
    }
}

struct NativeGazeGeometry {
    private struct Calibration: Decodable {
        let facePoints: [SIMD3<Float>]
        let initialPose: [Float]
    }

    private let calibration: Calibration
    private static let poseIndices = [51, 52, 53, 54, 57, 58, 59, 60, 61, 64, 68, 81, 85]

    init(resources: URL) throws {
        let path = resources.appendingPathComponent("nvidia-geometry.json")
        let data = try Data(contentsOf: path)
        calibration = try JSONDecoder().decode(Calibration.self, from: data)
        guard calibration.facePoints.count == Self.poseIndices.count,
              calibration.initialPose.count == 6,
              calibration.initialPose.allSatisfy(\.isFinite),
              calibration.facePoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw MediaError("Invalid face geometry calibration.")
        }
    }

    private static func rotation(_ angles: SIMD3<Float>) -> simd_float3x3 {
        let x = simd_quatf(angle: angles.x, axis: SIMD3(1, 0, 0))
        let y = simd_quatf(angle: angles.y, axis: SIMD3(0, 1, 0))
        let z = simd_quatf(angle: angles.z, axis: SIMD3(0, 0, 1))
        return simd_float3x3(x * y * z)
    }

    func region(width: Int, height: Int, landmarks: [CGPoint]) -> NativeEyeRegion? {
        let focal = Double(width) / (2 * tan(40 * .pi / 180))
        let cx = Double(width) / 2
        let cy = Double(height) / 2
        let intrinsics = simd_double3x3(columns: (SIMD3(focal, 0, 0),
                                                SIMD3(0, focal, 0), SIMD3(cx, cy, 1)))
        let observations = Self.poseIndices.map { landmarks[$0] }
        let facePoints = calibration.facePoints
        func project(_ parameters: [Float]) -> [Float] {
            let r = Self.rotation(SIMD3(parameters[0], parameters[1], parameters[2]))
            let t = SIMD3(parameters[3], parameters[4], parameters[5])
            var result = [Float]()
            result.reserveCapacity(facePoints.count * 2)
            for point in facePoints {
                let p = r * point + t
                result.append((Float(focal) * p.x + Float(cx) * p.z) / p.z)
                result.append((Float(focal) * p.y + Float(cy) * p.z) / p.z)
            }
            return result
        }
        var parameters = calibration.initialPose
        let target = observations.flatMap { [Float($0.x), Float($0.y)] }
        for _ in 0..<5 {
            let predicted = project(parameters)
            let jacobian = parameters.indices.map { index in
                var offset = parameters
                offset[index] += 0.1
                return zip(project(offset), predicted).map { Double(($0 - $1) / 0.1) }
            }
            let residual = zip(target, predicted).map { Double($0 - $1) }
            guard let update = Self.leastSquares(jacobian, residual) else { return nil }
            for index in parameters.indices { parameters[index] += Float(update[index]) }
        }
        let angles = SIMD3(parameters[0], parameters[1], parameters[2])
        let r = Self.rotation(angles)
        let t = SIMD3(parameters[3], parameters[4], parameters[5])
        var center = SIMD3<Double>(r * (0.5 * (facePoints[10] + facePoints[11])) + t)
        center.y -= 0.5
        guard center.z > 0 else { return nil }
        let distance = simd_length(center)
        let forward = center / distance
        let down = simd_normalize(simd_cross(forward, SIMD3<Double>(r.columns.0)))
        let right = simd_normalize(simd_cross(down, forward))
        let basis = simd_double3x3(rows: [right, down, forward * (600 / distance)])
        let cropCamera = simd_double3x3(columns: (SIMD3(1300, 0, 0),
                                                 SIMD3(0, 1300, 0), SIMD3(128, 32, 1)))
        let toPatch = cropCamera * basis * intrinsics.inverse
        let fromPatch = toPatch.inverse
        guard fromPatch.determinant.isFinite else { return nil }
        let lids = [64..<72, 81..<89].map { range in
            range.map { index in
                let p = landmarks[index]
                return NativeEyeRegion.project(toPatch, p.x, p.y)
            }
        }
        let headForward = SIMD3<Double>(r.columns.2)
        let projected = simd_double3x3(rows: [right, down, forward]) * headForward
        let pitch = atan2(-projected.y, hypot(projected.x, projected.z))
        let yaw = atan2(projected.x, projected.z)
        let roll = atan2(right.y, right.x)
        return NativeEyeRegion(toPatch: toPatch, fromPatch: fromPatch, lids: lids,
                               relativePitch: pitch, relativeYaw: yaw, relativeRoll: roll)
    }

    // The system is overdetermined. Modified Gram–Schmidt avoids forming JᵀJ.
    private static func leastSquares(_ columns: [[Double]], _ residual: [Double]) -> [Double]? {
        func dot(_ lhs: [Double], _ rhs: [Double]) -> Double {
            zip(lhs, rhs).reduce(0) { $0 + $1.0 * $1.1 }
        }
        var basis = columns
        var triangular = Array(repeating: Array(repeating: 0.0, count: 6), count: 6)
        for i in 0..<6 {
            let length = sqrt(dot(basis[i], basis[i]))
            guard length.isFinite, length > 1e-10 else { return nil }
            triangular[i][i] = length
            basis[i] = basis[i].map { $0 / length }
            for j in (i + 1)..<6 {
                let projection = dot(basis[i], basis[j])
                triangular[i][j] = projection
                basis[j] = zip(basis[j], basis[i]).map { $0 - projection * $1 }
            }
        }
        var result = basis.map { dot($0, residual) }
        for i in (0..<6).reversed() {
            for j in (i + 1)..<6 { result[i] -= triangular[i][j] * result[j] }
            result[i] /= triangular[i][i]
            guard result[i].isFinite else { return nil }
        }
        return result
    }
}
