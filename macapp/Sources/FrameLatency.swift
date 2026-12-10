import CoreMedia
import Foundation

// AVFoundation timestamps are in the session synchronization clock. Keep them
// in that domain until explicitly converted; wall-clock Date is not comparable.
func captureHostPTS(_ pts: CMTime, clock: CMClock?) -> CMTime? {
    guard pts.isNumeric, let clock else { return nil }
    let time = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
    return time.isNumeric ? time : nil
}

// Only numbers, only during the short in-process readback. Matching unique
// output PTS permits end-to-end measurement without looking at frame pixels.
final class FrameLatencyProbe {
    struct Stamp {
        let pts: Double
        let offered: Double
        let captured: Double?
    }
    private let lock = NSLock()
    private var endpoint: CameraEndpoint?
    private var ring = [Stamp?](repeating: nil, count: 128)
    private var next = 0

    func begin(_ target: CameraEndpoint) {
        lock.withLock {
            endpoint = target
            ring = Array(repeating: nil, count: ring.count)
            next = 0
        }
    }
    func end() {
        lock.withLock {
            endpoint = nil
            ring = Array(repeating: nil, count: ring.count)
        }
    }
    func offer(_ stamp: Stamp, endpoint target: CameraEndpoint) {
        lock.withLock {
            guard endpoint == target, stamp.pts.isFinite else { return }
            ring[next] = stamp
            next = (next + 1) % ring.count
        }
    }
    func take(pts: Double) -> Stamp? {
        guard pts.isFinite else { return nil }
        return lock.withLock {
            guard endpoint != nil else { return nil }
            // Sub-microsecond tolerance only for timestamp representation.
            // A re-timed extension must show "unmatched", never a guessed latency.
            for index in ring.indices {
                if let stamp = ring[index], abs(stamp.pts - pts) <= 0.000001 {
                    ring[index] = nil
                    return stamp
                }
            }
            return nil
        }
    }
}

func latencyQuantile(_ samples: [Double], percentile: Int) -> Double? {
    guard !samples.isEmpty else { return nil }
    return samples.sorted()[(samples.count * percentile + 99) / 100 - 1]
}
