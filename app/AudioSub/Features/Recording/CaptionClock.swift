import Foundation

protocol CaptionClock: Sendable {
    func nowMs() -> Int
}

struct ManualCaptionClock: CaptionClock {
    var ms: Int
    func nowMs() -> Int { ms }
}

struct SystemCaptionClock: CaptionClock {
    private let start = ContinuousClock.now

    func nowMs() -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
