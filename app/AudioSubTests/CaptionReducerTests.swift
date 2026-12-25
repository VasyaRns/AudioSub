import XCTest
@testable import AudioSub

final class CaptionReducerTests: XCTestCase {
    func testHypothesisFinalDuplicateRepeatAndTwoSources() {
        var reducer = CaptionReducer(session: 1)
        reducer.begin(session: 1)
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.2, text: "good", partial: true, source: .sys), session: 1))
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.4, text: "good mor", partial: true, source: .sys), session: 1))
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.6, text: "good morning", partial: true, source: .sys), session: 1))
        XCTAssertEqual(reducer.visibleText(for: .sys), "good morning")
        XCTAssertEqual(reducer.phraseID(for: .sys), 1)
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.8, text: "Good morning.", partial: false, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.committed.map(\.text), ["Good morning."])
        XCTAssertEqual(reducer.phraseID(for: .sys), 1)
        XCTAssertEqual(reducer.sys.draft, "")
        XCTAssertFalse(reducer.apply(Subtitle(id: 1, start: 0, end: 0.8, text: "Good morning.", partial: false, source: .sys), session: 1))
        XCTAssertTrue(reducer.apply(Subtitle(id: 2, start: 1, end: 1.2, text: "Good morning.", partial: false, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.committed.map(\.text), ["Good morning.", "Good morning."])
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.3, text: "Good morning.", partial: false, source: .mic), session: 1))
        XCTAssertEqual(reducer.visibleText(for: .mic), "Good morning.")
        XCTAssertEqual(reducer.phraseID(for: .mic), 1)
        XCTAssertEqual(reducer.phraseID(for: .sys), 2)
        XCTAssertFalse(reducer.apply(Subtitle(id: 1, start: 0, end: 0.3, text: "late", partial: true, source: .sys), session: 1))
        XCTAssertFalse(reducer.apply(Subtitle(id: 3, start: 2, end: 2.1, text: "чужое", partial: true, source: .sys), session: 2))
        reducer.begin(session: 2)
        XCTAssertEqual(reducer.visibleText(for: .sys), "")
        XCTAssertFalse(reducer.apply(Subtitle(id: 9, start: 0, end: 0.1, text: "старое", partial: false, source: .sys), session: 1))
    }

    func testEmptyFinalClearsDraftAndKeepsSpaces() {
        var reducer = CaptionReducer(session: 1)
        reducer.begin(session: 1)
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.2, text: " хвост", partial: true, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.draft, " хвост")
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.3, text: "", partial: true, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.draft, "")
        XCTAssertTrue(reducer.sys.committed.isEmpty)
    }
}
