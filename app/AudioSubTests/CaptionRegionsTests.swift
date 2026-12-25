import XCTest
@testable import AudioSub

final class CaptionRegionsTests: XCTestCase {
    func testSettledRowsAndTimeline() {
        XCTAssertEqual(CaptionRegions.settledRows(capacity: 1).sys, 1)
        XCTAssertEqual(CaptionRegions.settledRows(capacity: 4).sys, 2)
        XCTAssertEqual(CaptionRegions.settledRows(capacity: 4).mic, 2)
        XCTAssertEqual(CaptionRegions.settledRows(capacity: 5).sys, 3)
        XCTAssertEqual(CaptionRegions.settledRows(capacity: 5).mic, 2)
        XCTAssertEqual(CaptionRegions.settledRows(capacity: 6).sys, 3)
        XCTAssertEqual(CaptionRegions.geometry(capacity: 1, share: 0.5).columns, true)
        XCTAssertEqual(CaptionRegions.capacity(availableHeight: 16 * 4 + 32, lineHeight: 16, inset: 16, automaticLimit: 2, manual: false), 2)
        XCTAssertEqual(CaptionRegions.capacity(availableHeight: 16 * 4 + 32, lineHeight: 16, inset: 16, automaticLimit: 2, manual: true), 4)

        let activity = CaptionActivity(collapseMs: 6_000)
        activity.note(source: .sys, text: "раз", at: 0)
        XCTAssertEqual(activity.snapshot(at: 0, microphoneEnabled: true).targetShare, 1)
        activity.note(source: .mic, text: "два", at: 800)
        XCTAssertEqual(activity.snapshot(at: 1_280, microphoneEnabled: true).targetShare, 0.5)
        activity.note(source: .sys, text: "три", at: 5_900)
        XCTAssertTrue(activity.snapshot(at: 6_799, microphoneEnabled: true).mic)
        XCTAssertFalse(activity.snapshot(at: 6_800, microphoneEnabled: true).mic)
        activity.note(source: .mic, text: "четыре", at: 6_900)
        XCTAssertEqual(activity.snapshot(at: 6_900, microphoneEnabled: true).targetShare, 0.5)
        activity.note(source: .sys, text: "   ", at: 7_000)
        XCTAssertEqual(CaptionRegions.interpolatedShare(from: 1, to: 0.5, elapsedMs: 240, durationMs: 480, reduceMotion: false), 0.75, accuracy: 0.02)
        XCTAssertEqual(CaptionRegions.interpolatedShare(from: 1, to: 0.5, elapsedMs: 10, durationMs: 480, reduceMotion: true), 0.5)
    }

    func testSilenceKeepsLastShareAndMicFirstGoesToZero() {
        let activity = CaptionActivity(collapseMs: 6_000)
        activity.note(source: .mic, text: "сначала", at: 0)
        XCTAssertEqual(activity.snapshot(at: 0, microphoneEnabled: true).targetShare, 0)
        activity.note(source: .sys, text: "потом", at: 100)
        XCTAssertEqual(activity.snapshot(at: 100, microphoneEnabled: true).targetShare, 0.5)
        XCTAssertEqual(activity.snapshot(at: 6_200, microphoneEnabled: true).targetShare, 0.5)
        XCTAssertFalse(activity.snapshot(at: 6_200, microphoneEnabled: true).sys)
        XCTAssertFalse(activity.snapshot(at: 6_200, microphoneEnabled: true).mic)
    }

    func testCollapseBoundsAndMicrophoneOff() {
        let short = CaptionActivity(collapseMs: 1_000)
        short.note(source: .sys, text: "раз", at: 0)
        short.note(source: .mic, text: "два", at: 0)
        XCTAssertTrue(short.snapshot(at: 999, microphoneEnabled: true).mic)
        XCTAssertFalse(short.snapshot(at: 1_000, microphoneEnabled: true).mic)

        let long = CaptionActivity(collapseMs: 30_000)
        long.note(source: .mic, text: "два", at: 0)
        XCTAssertTrue(long.snapshot(at: 29_999, microphoneEnabled: true).mic)
        XCTAssertFalse(long.snapshot(at: 30_000, microphoneEnabled: true).mic)

        let off = CaptionActivity(collapseMs: 6_000)
        off.note(source: .mic, text: "два", at: 0)
        XCTAssertEqual(off.snapshot(at: 0, microphoneEnabled: false).targetShare, 1)
        XCTAssertEqual(off.snapshot(at: 10_000, microphoneEnabled: false).targetShare, 1)
    }
}
