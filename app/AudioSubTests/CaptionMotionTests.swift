import XCTest
@testable import AudioSub

final class CaptionMotionTests: XCTestCase {
    private let first = CaptionRow(
        id: CaptionRunID(source: .sys, phraseID: 1, row: 0),
        text: "первая",
        latest: true
    )
    private let second = CaptionRow(
        id: CaptionRunID(source: .sys, phraseID: 1, row: 1),
        text: "вторая строка",
        latest: true
    )
    private let third = CaptionRow(
        id: CaptionRunID(source: .sys, phraseID: 2, row: 0),
        text: "новая",
        latest: true
    )

    func testFirstSameRolloverAndReplaceFrames() {
        for elapsed in [0, 25, 50, 75, 100] {
            let appearMs = elapsed * CaptionTiming.firstAppearMs / 100
            let appear = CaptionMotion.firstAppear(rows: [first], elapsedMs: appearMs, reduceMotion: false)
            if appearMs >= CaptionTiming.firstAppearMs {
                XCTAssertFalse(appear.blank)
                XCTAssertEqual(appear.opacity[first.id], 1)
            }

            let grown = CaptionRow(id: first.id, text: "первая строка", latest: true)
            let same = CaptionMotion.sameLine(previous: [first], next: [grown], elapsedMs: elapsed, reduceMotion: false)
            XCTAssertEqual(same.opacity[first.id], 1)
            XCTAssertFalse(same.blank)

            let rolled = CaptionMotion.rollover(
                previous: [first],
                next: [second],
                lineHeight: 20,
                elapsedMs: elapsed * CaptionTiming.lineChangeMs / 100,
                reduceMotion: false
            )
            if elapsed == 100 {
                XCTAssertEqual(rolled.offsetY[second.id] ?? 0, 0, accuracy: 0.01)
                XCTAssertEqual(rolled.opacity[second.id], 1)
            } else if elapsed > 0 {
                XCTAssertGreaterThan(rolled.offsetY[first.id] ?? 0, 0)
            }

            let replaced = CaptionMotion.replaceSingleLine(
                previous: first,
                next: third,
                elapsedMs: elapsed * CaptionTiming.lineChangeMs / 100,
                reduceMotion: false
            )
            if elapsed == 50 {
                XCTAssertNotEqual(replaced.opacity[first.id], 1)
                XCTAssertNotEqual(replaced.opacity[third.id], 1)
                XCTAssertGreaterThan((replaced.opacity[first.id] ?? 0) + (replaced.opacity[third.id] ?? 0), 0)
            }
        }

        let reduced = CaptionMotion.firstAppear(rows: [first], elapsedMs: 0, reduceMotion: true)
        XCTAssertEqual(reduced.opacity[first.id], 1)
        XCTAssertFalse(reduced.blank)

        let sameText = CaptionMotion.sameLine(previous: [first], next: [first], elapsedMs: 40, reduceMotion: false)
        XCTAssertEqual(sameText.offsetY[first.id], 0)
    }
}
