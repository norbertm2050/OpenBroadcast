import Foundation

/// One frame per ideal 30-Hz deadline, not one full interval after the last
/// *observed* frame. All state belongs to the capture delegate queue.
struct MediaFramePacer {
    private let period = 1.0 / 30
    private var next: Double?
    private var mediaOrigin: Double?
    private var arrivalOrigin = 0.0
    private var lastMedia: Double?
    private var lastMediaArrival = 0.0
    private var lastArrival: Double?

    mutating func reset() { self = Self() }

    mutating func shouldAccept(mediaTime: Double?, arrival: Double) -> Bool {
        guard arrival.isFinite else { return false }
        var media = mediaTime.flatMap { $0.isFinite ? $0 : nil }
        if let prev = lastArrival, arrival < prev || arrival - prev > 0.5 { reset() }
        lastArrival = arrival
        if let valid = media, let prev = lastMedia {
            let dm = valid - prev, da = arrival - lastMediaArrival
            if dm == 0 {
                // Ignore an isolated duplicate but never strand a live camera
                // whose driver repeats one timestamp forever. Leave the media
                // anchor intact so a progressing clock can be recognized.
                if da < 0.050 { return false }
                media = nil
            } else if dm < 0 || abs(dm - da) > 0.5 {
                next = nil; mediaOrigin = nil; lastMedia = nil
            }
        }
        var now = arrival
        if let media {
            if mediaOrigin == nil { mediaOrigin = media; arrivalOrigin = arrival }
            now = arrivalOrigin + (media - (mediaOrigin ?? media))
            lastMedia = media; lastMediaArrival = arrival
        }
        guard let deadline = next else { next = now + period; return true }
        // The first sample can be 3 ms late and a later one 3 ms early.
        // Advance on the ideal grid, not at the observed arrival. A missed-slot
        // jump uses the opposite margin so jitter cannot repeatedly consume
        // two slots then reject the next perfectly usable 30 Hz sample.
        let delta = now - deadline
        let tolerance = 0.006_001
        guard delta >= -tolerance else { return false }
        next = deadline + (floor(max(0, delta - tolerance) / period) + 1) * period
        return true
    }
}

enum PublishFreshness {
    static func shouldDiscard(received: Double, completed: Double, newerReady: Bool,
                              lastPublished: Double) -> Bool {
        guard newerReady, received.isFinite, completed.isFinite, lastPublished.isFinite,
              lastPublished > 0, completed >= received, completed >= lastPublished else { return false }
        // The absence of a newer *ready* frame is not a reason to starve output.
        return completed - received >= 0.080 && completed - lastPublished < 2.0 / 30
    }
}

// Statistics windows usually have ~30 samples, but a blocked timer must not
// make telemetry retain an ever-growing history.
struct BoundedStageSamples {
    private(set) var values = [Double]()
    private var next = 0
    static let limit = 256
    mutating func append(_ x: Double) {
        guard x.isFinite else { return }
        if values.count < Self.limit { values.append(x) }
        else { values[next] = x }
        next = (next + 1) % Self.limit
    }
}
