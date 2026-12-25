import CoreGraphics
import Foundation

struct CaptionRegionState: Equatable {
    var share: Double
    var sysRows: Double
    var micRows: Double
    var columns: Bool
}

enum CaptionRegions {
    static func capacity(
        availableHeight: CGFloat,
        lineHeight: CGFloat,
        inset: CGFloat,
        automaticLimit: Int,
        manual: Bool
    ) -> Int {
        let usable = availableHeight - inset * 2
        let rows = max(1, Int(floor(usable / max(lineHeight, 1))))
        if manual { return rows }
        return min(rows, max(1, automaticLimit))
    }

    static func settledRows(capacity: Int) -> (sys: Int, mic: Int) {
        let n = max(1, capacity)
        if n == 1 { return (1, 1) }
        let sys = Int(ceil(Double(n) / 2))
        return (sys, n - sys)
    }

    static func geometry(capacity: Int, share: Double) -> CaptionRegionState {
        let n = max(1, capacity)
        let s = min(1, max(0, share))
        if n == 1 {
            return CaptionRegionState(share: s, sysRows: 1, micRows: 1, columns: true)
        }
        let upper = ceil(Double(n) / 2)
        let sysRows: Double
        if s <= 0.5 {
            sysRows = 2 * s * upper
        } else {
            sysRows = upper + (2 * s - 1) * (Double(n) - upper)
        }
        return CaptionRegionState(
            share: s,
            sysRows: sysRows,
            micRows: Double(n) - sysRows,
            columns: false
        )
    }

    static func interpolatedShare(
        from: Double,
        to: Double,
        elapsedMs: Int,
        durationMs: Int,
        reduceMotion: Bool
    ) -> Double {
        if reduceMotion || durationMs <= 0 { return to }
        let t = min(1, max(0, Double(elapsedMs) / Double(durationMs)))
        let eased = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        return from + (to - from) * eased
    }
}

final class CaptionActivity {
    var collapseMs: Int
    private var sysAt: Int?
    private var micAt: Int?
    private var lastShare = 1.0
    private var frozenAt: Int?

    init(collapseMs: Int) {
        self.collapseMs = collapseMs
    }

    func note(source: CaptionSource, text: String, at ms: Int) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        switch source {
        case .sys: sysAt = ms
        case .mic: micAt = ms
        }
    }

    func freeze(at ms: Int) {
        frozenAt = ms
    }

    func unfreeze(at ms: Int) {
        if let frozenAt {
            let delta = ms - frozenAt
            if let sysAt { self.sysAt = sysAt + delta }
            if let micAt { self.micAt = micAt + delta }
        }
        frozenAt = nil
    }

    func snapshot(at ms: Int, microphoneEnabled: Bool) -> (sys: Bool, mic: Bool, targetShare: Double) {
        let ms = frozenAt ?? ms
        if !microphoneEnabled {
            lastShare = 1
            return (true, false, 1)
        }
        let sys = isActive(sysAt, at: ms)
        let mic = isActive(micAt, at: ms)
        if sys && mic {
            lastShare = 0.5
        } else if sys {
            lastShare = 1
        } else if mic {
            lastShare = 0
        }
        return (sys, mic, lastShare)
    }

    private func isActive(_ last: Int?, at ms: Int) -> Bool {
        guard let last else { return false }
        return ms - last < collapseMs
    }
}
