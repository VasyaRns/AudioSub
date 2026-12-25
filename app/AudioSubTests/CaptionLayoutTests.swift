import AppKit
import XCTest
@testable import AudioSub

final class CaptionLayoutTests: XCTestCase {
    func testWrapWidensAndKeepsPrepositionsAndGraphemes() {
        let font = CaptionLayout.font(of: 30)
        let sentence = "смотри в городе на длинной улице"
        let narrow = CaptionLayout.wrap(text: sentence, font: font, width: 90)
        let wide = CaptionLayout.wrap(text: sentence, font: font, width: 800)
        XCTAssertGreaterThan(narrow.count, 1)
        XCTAssertLessThanOrEqual(wide.count, narrow.count)
        XCTAssertGreaterThan(wide.joined(separator: " ").split(separator: " ").count, 0)

        let prepWidth = widthWherePrepositionWouldDangle(font: font)
        let prep = CaptionLayout.wrap(text: "смотри в городе", font: font, width: prepWidth)
        XCTAssertGreaterThanOrEqual(prep.count, 2, "узкая ширина должна перенести фразу: \(prep)")
        XCTAssertEqual(CaptionLayout.wrap(text: "в городе", font: font, width: prepWidth).count, 1)
        XCTAssertNotEqual(prep[0].split(separator: " ").last.map(String.init), "в", "предлог не остаётся в конце строки: \(prep)")
        XCTAssertTrue(prep.contains(where: { $0.hasPrefix("в ") || $0 == "в городе" }), "предлог уходит со следующим словом: \(prep)")

        let emoji = "🙂🙂🙂🙂🙂🙂"
        let emojiLines = CaptionLayout.wrap(text: emoji, font: font, width: 40)
        XCTAssertEqual(emojiLines.joined(), emoji)
        for line in emojiLines {
            XCTAssertFalse(line.contains("\u{FFFD}"))
            XCTAssertEqual(line, String(line.map { $0 }))
        }
    }

    func testVisibleRowsKeepTailAndIdentity() {
        let font = CaptionLayout.font(of: 30)
        let text = "один два три четыре пять шесть семь восемь девять десять"
        let rows = CaptionLayout.visibleRows(
            text: text,
            source: .mic,
            phraseID: 7,
            font: font,
            width: 80,
            limit: 2
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last?.latest, true)
        XCTAssertEqual(rows.first?.id.source, .mic)
        XCTAssertEqual(rows.first?.id.phraseID, 7)
        XCTAssertNotEqual(rows.first?.id.row, rows.last?.id.row)
        let all = CaptionLayout.wrap(text: text, font: font, width: 80)
        XCTAssertEqual(rows.map(\.text), Array(all.suffix(2)))
    }

    private func widthWherePrepositionWouldDangle(font: NSFont) -> CGFloat {
        let full = ceil(("смотри в городе" as NSString).size(withAttributes: [.font: font]).width)
        let head = ceil(("смотри в" as NSString).size(withAttributes: [.font: font]).width)
        let pair = ceil(("в городе" as NSString).size(withAttributes: [.font: font]).width)
        return min(full - 1, max(head, pair, 40))
    }
}
