import CoreGraphics
import Foundation

struct CaptionFrame: Equatable {
    var rows: [CaptionRow]
    var opacity: [CaptionRunID: Double]
    var offsetY: [CaptionRunID: CGFloat]
    var blank: Bool
}

enum CaptionMotion {
    static func firstAppear(rows: [CaptionRow], elapsedMs: Int, reduceMotion: Bool) -> CaptionFrame {
        let progress = amount(elapsedMs, duration: CaptionTiming.firstAppearMs, reduceMotion: reduceMotion)
        return frame(rows: rows, opacity: progress, offset: 0, blank: rows.isEmpty)
    }

    static func sameLine(
        previous: [CaptionRow],
        next: [CaptionRow],
        elapsedMs: Int,
        reduceMotion: Bool
    ) -> CaptionFrame {
        let progress = amount(elapsedMs, duration: CaptionTiming.sameLineMs, reduceMotion: reduceMotion)
        let old = Set(previous.map(\.id))
        var opacity: [CaptionRunID: Double] = [:]
        var offset: [CaptionRunID: CGFloat] = [:]
        for row in next {
            opacity[row.id] = old.contains(row.id) ? 1 : progress
            offset[row.id] = 0
        }
        return CaptionFrame(rows: next, opacity: opacity, offsetY: offset, blank: next.isEmpty)
    }

    static func rollover(
        previous: [CaptionRow],
        next: [CaptionRow],
        lineHeight: CGFloat,
        elapsedMs: Int,
        reduceMotion: Bool
    ) -> CaptionFrame {
        let progress = amount(elapsedMs, duration: CaptionTiming.lineChangeMs, reduceMotion: reduceMotion)
        let nextIDs = Set(next.map(\.id))
        let previousIDs = Set(previous.map(\.id))
        let outgoing = previous.filter { !nextIDs.contains($0.id) }
        let incoming = next.filter { !previousIDs.contains($0.id) }
        let retained = next.filter { previousIDs.contains($0.id) }
        let inserted = CGFloat(max(incoming.count, outgoing.count))
        var rows = outgoing + next
        var opacity: [CaptionRunID: Double] = [:]
        var offset: [CaptionRunID: CGFloat] = [:]
        for row in outgoing {
            opacity[row.id] = 1 - progress
            offset[row.id] = CGFloat(progress) * inserted * lineHeight
        }
        for row in retained {
            opacity[row.id] = progress >= 1 && row.id != next.last?.id ? 0.8 : 1
            offset[row.id] = CGFloat(progress) * inserted * lineHeight
        }
        for row in incoming {
            opacity[row.id] = row.id == next.last?.id ? 1 : progress
            offset[row.id] = CGFloat(progress - 1) * lineHeight
        }
        if progress >= 1 {
            rows = next
            for row in next {
                opacity[row.id] = row.id == next.last?.id ? 1 : 0.8
                offset[row.id] = 0
            }
        }
        return CaptionFrame(rows: rows, opacity: opacity, offsetY: offset, blank: next.isEmpty && outgoing.isEmpty)
    }

    static func replaceSingleLine(
        previous: CaptionRow?,
        next: CaptionRow,
        elapsedMs: Int,
        reduceMotion: Bool
    ) -> CaptionFrame {
        let progress = amount(elapsedMs, duration: CaptionTiming.lineChangeMs, reduceMotion: reduceMotion)
        guard let previous, previous.id != next.id || previous.text != next.text else {
            return frame(rows: [next], opacity: 1, offset: 0, blank: false)
        }
        if progress >= 1 {
            return frame(rows: [next], opacity: 1, offset: 0, blank: false)
        }
        // Середина замены не держит две полноконтрастные строки: каждая не выше 1 - progress / progress.
        let outgoing = min(1 - progress, 0.999)
        let incoming = min(progress, 0.999)
        return CaptionFrame(
            rows: [previous, next],
            opacity: [previous.id: outgoing, next.id: incoming],
            offsetY: [previous.id: 0, next.id: 0],
            blank: false
        )
    }

    private static func amount(_ elapsedMs: Int, duration: Int, reduceMotion: Bool) -> Double {
        if reduceMotion || duration <= 0 { return 1 }
        let t = min(1, max(0, Double(elapsedMs) / Double(duration)))
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private static func frame(rows: [CaptionRow], opacity: Double, offset: CGFloat, blank: Bool) -> CaptionFrame {
        var opacities: [CaptionRunID: Double] = [:]
        var offsets: [CaptionRunID: CGFloat] = [:]
        for row in rows {
            opacities[row.id] = opacity
            offsets[row.id] = offset
        }
        return CaptionFrame(rows: rows, opacity: opacities, offsetY: offsets, blank: blank)
    }
}
