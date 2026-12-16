import AppKit
import XCTest
@testable import AudioSub

final class OverlayLayoutTests: XCTestCase {
    func testOverlayLayout() {
        exercise()
    }

    private func check(_ condition: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(condition, message, file: file, line: line)
    }

    private func exercise() {
    let sentence = "Это достаточно длинное предложение для переноса строки."
    let five = Array(repeating: sentence, count: 5).joined(separator: " ")
    let packed = SubtitleLines.layout(
        text: five,
        userFontSize: 22,
        contentWidth: 280,
        lineLimit: 2,
        fit: false,
        draftActive: false,
        previous: nil)
    check(packed.snapshot.fragments.count > 2, "пять предложений занимают больше двух строк: \(packed.snapshot.fragments.count)")
    check(packed.result.lines.count == 2, "на экране \(packed.result.lines.count) строк")
    let shown = packed.result.lines.map(\.text).joined(separator: " ")
    check(text: five, hasSuffix: shown, "виден хвост, а не начало: \(shown)")
    check(packed.result.textHeight == packed.result.lineHeight * 2, "высота ровно две строки")
    let font = SubtitleLines.font(of: packed.result.fontSize)
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = packed.result.lineHeight
    paragraph.maximumLineHeight = packed.result.lineHeight
    let drawn = NSAttributedString(
        string: packed.result.lines.map(\.text).joined(separator: "\n"),
        attributes: [.font: font, .paragraphStyle: paragraph])
    let bounds = drawn.boundingRect(
        with: NSSize(width: 280, height: 2000),
        options: [.usesLineFragmentOrigin])
    check(abs(bounds.height - packed.result.textHeight) <= 1, "отрисовка \(bounds.height) выше лимита \(packed.result.textHeight)")
    check(packed.result.lines.last?.text.hasSuffix("строки.") == true, "хвост кончается последним предложением")

    let phrases = (1...5).map { "Предложение номер \($0) короче ширины окна." }.joined(separator: "\n")
    let byPhrase = SubtitleLines.layout(
        text: phrases,
        userFontSize: 22,
        contentWidth: 800,
        lineLimit: 2,
        fit: false,
        draftActive: false,
        previous: nil)
    check(byPhrase.snapshot.fragments.count == 5, "пять фраз — пять строк, получили \(byPhrase.snapshot.fragments.count)")
    check(byPhrase.result.lines.count == 2, "лимит режет фразы до двух видимых строк")
    check(byPhrase.result.lines.last?.text == "Предложение номер 5 короче ширины окна.", "последняя строка — пятая фраза")

    let partial = SubtitleLines.layout(
        text: five,
        userFontSize: 22,
        contentWidth: 280,
        lineLimit: 2,
        fit: false,
        draftActive: true,
        previous: nil)
    check(partial.result.lines == packed.result.lines, "гипотеза и финал режутся одинаково")

    let narrow = SubtitleLines.layout(
        text: "альфа бета гамма дельта",
        userFontSize: 22,
        contentWidth: 90,
        lineLimit: 3,
        fit: false,
        draftActive: true,
        previous: nil)
    check(narrow.snapshot.fragments.count >= 2, "узкая ширина переносит строку")
    let grown = SubtitleLines.layout(
        text: "альфа бета гамма дельта эпсилон",
        userFontSize: 22,
        contentWidth: 90,
        lineLimit: 3,
        fit: false,
        draftActive: true,
        previous: narrow.snapshot)
    check(
        grown.snapshot.fragments.first?.text == narrow.snapshot.fragments.first?.text,
        "дописанная гипотеза не сдвигает первую строку: \(grown.snapshot.fragments.map(\.text))")

    let fitted = SubtitleLines.layout(
        text: five,
        userFontSize: 36,
        contentWidth: 280,
        lineLimit: 2,
        fit: true,
        draftActive: false,
        previous: nil)
    check(fitted.result.lines.count == 2, "подгонка тоже оставляет две строки")
    let floor = SubtitleLines.minimumFitSize(36)
    check(floor == 26, "70 % от 36 — 26, получили \(floor)")
    check(fitted.result.fontSize <= 36 && fitted.result.fontSize + 0.1 >= floor, "шрифт не ниже 70 %, сейчас \(fitted.result.fontSize)")
    let pinned = SubtitleLines.layout(
        text: five,
        userFontSize: 40,
        contentWidth: 40,
        lineLimit: 1,
        fit: true,
        draftActive: false,
        previous: nil)
    check(pinned.result.fontSize == 28, "упор 70 % от 40 — 28, получили \(pinned.result.fontSize)")
    check(SubtitleLines.minimumFitSize(14) == 12, "ниже 12 пт подгонка не опускается")
    let shrunk = SubtitleLines.layout(
        text: "короткая гипотеза",
        userFontSize: 36,
        contentWidth: 280,
        lineLimit: 2,
        fit: true,
        draftActive: true,
        previous: SubtitleLines.Snapshot(
            text: five,
            userSize: 36,
            fontSize: fitted.result.fontSize,
            width: 280,
            lineLimit: 2,
            fragments: fitted.snapshot.fragments,
            fitFloor: fitted.result.fontSize))
    check(shrunk.result.fontSize <= fitted.result.fontSize, "во время гипотезы шрифт не растёт обратно")
    }

    private func check(text: String, hasSuffix suffix: String, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        check(text.hasSuffix(suffix), message, file: file, line: line)
    }
}
