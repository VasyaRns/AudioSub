import Foundation

enum WAVWriter {
    static let sampleRate = 16_000

    static func int16(_ sample: Float) -> Int16 {
        let clamped = max(-1 as Float, min(1, sample))
        return Int16(clamped * Float(Int16.max))
    }
}
