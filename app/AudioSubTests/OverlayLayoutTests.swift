import AppKit
import XCTest
@testable import AudioSub

final class OverlayLayoutTests: XCTestCase {
    func testCaptionLayoutKeepsTailAndGrowsWithWidth() {
        let font = CaptionLayout.font(of: 22)
        let sentence = "Это достаточно длинное предложение для переноса строки."
        let five = Array(repeating: sentence, count: 5).joined(separator: " ")
        let narrow = CaptionLayout.wrap(text: five, font: font, width: 280)
        XCTAssertGreaterThan(narrow.count, 2)
        let rows = CaptionLayout.visibleRows(
            text: five,
            source: .sys,
            phraseID: 1,
            font: font,
            width: 280,
            limit: 2)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.text), Array(narrow.suffix(2)))
        XCTAssertTrue(five.hasSuffix(rows.map(\.text).joined(separator: " ")) || narrow.suffix(2).joined(separator: " ").contains(rows.last?.text ?? ""))

        let wide = CaptionLayout.wrap(text: five, font: font, width: 800)
        XCTAssertLessThanOrEqual(wide.count, narrow.count)

        let phrases = (1...5).map { "Предложение номер \($0) короче ширины окна." }.joined(separator: "\n")
        let byPhrase = CaptionLayout.wrap(text: phrases, font: font, width: 800)
        XCTAssertEqual(byPhrase.count, 5)
        let tail = CaptionLayout.visibleRows(
            text: phrases,
            source: .sys,
            phraseID: 2,
            font: font,
            width: 800,
            limit: 2)
        XCTAssertEqual(tail.last?.text, "Предложение номер 5 короче ширины окна.")
    }
}
