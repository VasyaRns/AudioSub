import AppKit
import Darwin
import XCTest
@testable import AudioSub

final class CaptionReplayTests: XCTestCase {
    func testReplayKeepsTextCapsPagesAndPrintsMetrics() throws {
        let events = try loadFixture()
        XCTAssertFalse(events.isEmpty)

        var clock = ManualCaptionClock(ms: 0)
        var reducer = CaptionReducer(session: events[0].session)
        reducer.begin(session: events[0].session)
        let activity = CaptionActivity(collapseMs: CaptionTiming.collapseMsDefault)
        let font = CaptionLayout.font(of: 30)
        let width: CGFloat = 180
        let lineLimit = 2
        let lineHeight = CaptionLayout.lineHeight(for: font)

        var pendingPages = 0
        var queuePeak = 0
        var sysPage = 0
        var micPage = 0
        var sysPageAt = 0
        var micPageAt = 0
        var previousRows: [CaptionRow] = []
        var appeared = false
        var share = 1.0
        var shareFrom = 1.0
        var shareTo = 1.0
        var shareStarted = 0
        var seenText = false
        var firstApplyAt: ContinuousClock.Instant?
        var latencyMs: Double?
        var frameTimes: [ContinuousClock.Instant] = []
        var rssPeak = residentBytes()
        var committedWords: [(CaptionSource, String)] = []

        func visibleRows() -> [CaptionRow] {
            var rows: [CaptionRow] = []
            let sysText = pagedText(reducer.visibleText(for: .sys), page: sysPage)
            let micText = pagedText(reducer.visibleText(for: .mic), page: micPage)
            if !sysText.isEmpty {
                rows.append(contentsOf: CaptionLayout.visibleRows(
                    text: sysText, source: .sys, phraseID: reducer.sys.draftID ?? reducer.sys.committed.last?.id ?? 0,
                    font: font, width: width, limit: lineLimit))
            }
            if !micText.isEmpty {
                rows.append(contentsOf: CaptionLayout.visibleRows(
                    text: micText, source: .mic, phraseID: reducer.mic.draftID ?? reducer.mic.committed.last?.id ?? 0,
                    font: font, width: width, limit: lineLimit))
            }
            return rows
        }

        func pagedText(_ full: String, page: Int) -> String {
            guard !full.isEmpty else { return "" }
            let lines = CaptionLayout.wrap(text: full, font: font, width: width)
            guard lines.count > lineLimit else { return full }
            let start = min(page * lineLimit, max(0, lines.count - lineLimit))
            return lines[start..<min(lines.count, start + lineLimit)].joined(separator: " ")
        }

        func enqueuePages(for source: CaptionSource) {
            let full = reducer.visibleText(for: source)
            let lines = CaptionLayout.wrap(text: full, font: font, width: width)
            let pages = max(1, Int(ceil(Double(lines.count) / Double(lineLimit))))
            pendingPages = min(8, pendingPages + max(0, pages - 1))
            queuePeak = max(queuePeak, pendingPages)
            if source == .mic {
                micPage = 0
                micPageAt = clock.nowMs()
            } else {
                sysPage = 0
                sysPageAt = clock.nowMs()
            }
        }

        func advancePages() {
            func advance(text: String, page: inout Int, stamped: inout Int) {
                let lines = CaptionLayout.wrap(text: text, font: font, width: width)
                let pages = max(1, Int(ceil(Double(max(lines.count, 1)) / Double(lineLimit))))
                guard pages > 1, clock.nowMs() - stamped >= CaptionTiming.pageHoldMs else { return }
                if page + 1 < pages {
                    page += 1
                    stamped = clock.nowMs()
                    pendingPages = max(0, pendingPages - 1)
                }
            }
            advance(text: reducer.visibleText(for: .sys), page: &sysPage, stamped: &sysPageAt)
            advance(text: reducer.visibleText(for: .mic), page: &micPage, stamped: &micPageAt)
        }

        func renderFrame() {
            advancePages()
            let now = clock.nowMs()
            let snap = activity.snapshot(at: now, microphoneEnabled: true)
            if snap.targetShare != shareTo {
                shareFrom = share
                shareTo = snap.targetShare
                shareStarted = now
            }
            share = CaptionRegions.interpolatedShare(
                from: shareFrom,
                to: shareTo,
                elapsedMs: now - shareStarted,
                durationMs: CaptionTiming.regionMs,
                reduceMotion: false)
            _ = CaptionRegions.geometry(capacity: 4, share: share)
            let rows = visibleRows()
            let frame: CaptionFrame
            if !appeared {
                frame = CaptionMotion.firstAppear(rows: rows, elapsedMs: 0, reduceMotion: false)
            } else if previousRows.map(\.id) == rows.map(\.id) {
                frame = CaptionMotion.sameLine(
                    previous: previousRows,
                    next: rows,
                    elapsedMs: CaptionTiming.sameLineMs,
                    reduceMotion: false)
            } else {
                frame = CaptionMotion.rollover(
                    previous: previousRows,
                    next: rows,
                    lineHeight: lineHeight,
                    elapsedMs: CaptionTiming.lineChangeMs,
                    reduceMotion: false)
            }
            previousRows = rows
            frameTimes.append(ContinuousClock.now)
            rssPeak = max(rssPeak, residentBytes())
            let hasText = !reducer.visibleText(for: .sys).isEmpty || !reducer.visibleText(for: .mic).isEmpty
            if hasText {
                seenText = true
                if latencyMs == nil, let firstApplyAt {
                    latencyMs = milliseconds(from: firstApplyAt, to: ContinuousClock.now)
                }
            }
            if seenText {
                XCTAssertFalse(frame.blank)
                XCTAssertFalse(frame.rows.isEmpty)
                XCTAssertFalse(reducer.visibleText(for: .sys).contains("{mic}"))
                XCTAssertFalse(reducer.visibleText(for: .mic).contains("{mic}"))
            }
            XCTAssertLessThanOrEqual(pendingPages, 8)
        }

        var previousAt = events[0].at_ms
        for event in events {
            var tick = previousAt
            while tick + 16 < event.at_ms {
                tick += 16
                clock.ms = tick
                renderFrame()
            }
            clock.ms = event.at_ms
            previousAt = event.at_ms
            if firstApplyAt == nil {
                firstApplyAt = ContinuousClock.now
            }
            let subtitle = Subtitle(
                id: event.id,
                start: Double(event.at_ms) / 1000,
                end: Double(event.at_ms) / 1000,
                text: event.text,
                partial: event.partial,
                source: event.source)
            XCTAssertTrue(reducer.apply(subtitle, session: event.session))
            if !event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                activity.note(source: event.source, text: event.text, at: clock.nowMs())
                if !appeared {
                    appeared = true
                }
            }
            if !event.partial {
                if !event.text.isEmpty {
                    for word in event.text.split(whereSeparator: \.isWhitespace) {
                        committedWords.append((event.source, String(word)))
                    }
                }
                enqueuePages(for: event.source)
            }
            renderFrame()
        }

        var tail = clock.nowMs()
        let endAt = tail + CaptionTiming.pageHoldMs * 2
        while tail + 16 <= endAt {
            tail += 16
            clock.ms = tail
            renderFrame()
        }

        for (source, word) in committedWords {
            let stored = (source == .mic ? reducer.mic.committed : reducer.sys.committed)
                .map(\.text)
                .joined(separator: " ")
            XCTAssertTrue(stored.split(whereSeparator: \.isWhitespace).map(String.init).contains(word))
        }
        XCTAssertFalse(reducer.sys.committed.isEmpty)
        XCTAssertFalse(reducer.mic.committed.isEmpty)
        XCTAssertLessThanOrEqual(queuePeak, 8)
        XCTAssertGreaterThan(queuePeak, 0)

        var intervals: [Double] = []
        if frameTimes.count >= 2 {
            for index in 1..<frameTimes.count {
                intervals.append(milliseconds(from: frameTimes[index - 1], to: frameTimes[index]))
            }
        }
        let p95 = percentile95(intervals)
        print("caption_ui_latency_ms=\(latencyMs ?? 0)")
        print("caption_frame_ms_p95=\(p95)")
        print("caption_queue_peak=\(queuePeak)")
        print("caption_rss_peak_bytes=\(rssPeak)")
    }

    private func loadFixture() throws -> [CaptionReplayEvent] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "service/replay/caption_events.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([CaptionReplayEvent].self, from: data)
    }

    private func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: end)
        return Double(duration.components.seconds) * 1000
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }

    private func percentile95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1))
        return sorted[index]
    }

    private func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return UInt64(info.resident_size)
    }
}

private struct CaptionReplayEvent: Decodable {
    var session: Int
    var source: CaptionSource
    var id: Int
    var partial: Bool
    var text: String
    var at_ms: Int
}

extension CaptionSource: Decodable {}
