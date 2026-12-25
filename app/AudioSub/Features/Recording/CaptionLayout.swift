import AppKit
import Foundation

struct CaptionRunID: Hashable, Sendable {
    var source: CaptionSource
    var phraseID: Int
    var row: Int
}

struct CaptionRow: Equatable {
    var id: CaptionRunID
    var text: String
    var latest: Bool
}

enum CaptionLayout {
    static let inset: CGFloat = 16
    private static let hanging: Set<String> = ["в", "на", "с", "к", "о", "у", "и", "а"]

    static func font(of size: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: .bold)
    }

    static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    static func wrap(text: String, font: NSFont, width: CGFloat) -> [String] {
        if text.isEmpty { return [] }
        let limit = max(1, width)
        var lines: [String] = []
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            lines.append(contentsOf: wrapParagraph(paragraph, font: font, width: limit))
        }
        return lines
    }

    static func visibleRows(
        text: String,
        source: CaptionSource,
        phraseID: Int,
        font: NSFont,
        width: CGFloat,
        limit: Int
    ) -> [CaptionRow] {
        let lines = wrap(text: text, font: font, width: width)
        let cap = max(1, limit)
        let start = max(0, lines.count - cap)
        return lines.enumerated().dropFirst(start).map { index, line in
            CaptionRow(
                id: CaptionRunID(source: source, phraseID: phraseID, row: index),
                text: line,
                latest: index == lines.count - 1
            )
        }
    }

    private static func wrapParagraph(_ paragraph: String, font: NSFont, width: CGFloat) -> [String] {
        if paragraph.isEmpty { return [""] }
        let words = paragraph.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.isEmpty { return [paragraph] }
        var lines: [String] = []
        var current = ""
        for word in words {
            if measure(word, font: font) > width {
                if !current.isEmpty {
                    lines.append(current)
                    current = ""
                }
                lines.append(contentsOf: splitLong(word, font: font, width: width, into: &current))
                continue
            }
            let candidate = current.isEmpty ? word : current + " " + word
            if current.isEmpty || measure(candidate, font: font) <= width {
                current = candidate
            } else {
                lines.append(current)
                current = word
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return keepPrepositions(lines, font: font, width: width)
    }

    private static func splitLong(
        _ word: String,
        font: NSFont,
        width: CGFloat,
        into current: inout String
    ) -> [String] {
        var lines: [String] = []
        var chunk = ""
        for character in word {
            let next = chunk + String(character)
            if chunk.isEmpty || measure(next, font: font) <= width {
                chunk = next
            } else {
                lines.append(chunk)
                chunk = String(character)
            }
        }
        current = chunk
        return lines
    }

    private static func keepPrepositions(_ lines: [String], font: NSFont, width: CGFloat) -> [String] {
        guard lines.count >= 2 else { return lines }
        var result = lines
        var index = 0
        while index < result.count - 1 {
            let parts = result[index].split(separator: " ").map(String.init)
            guard let last = parts.last, isHanging(last) else {
                index += 1
                continue
            }
            let next = result[index + 1]
            let firstNext = next.split(separator: " ").first.map(String.init) ?? next
            let pair = last + " " + firstNext
            guard measure(pair, font: font) <= width else {
                index += 1
                continue
            }
            let moved = last + " " + next
            if measure(moved, font: font) <= width {
                result[index + 1] = moved
            } else {
                result[index + 1] = pair
                let rest = next.dropFirst(firstNext.count).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    result.insert(rest, at: index + 2)
                }
            }
            if parts.count == 1 {
                result.remove(at: index)
            } else {
                result[index] = parts.dropLast().joined(separator: " ")
                index += 1
            }
        }
        return result.filter { !$0.isEmpty }
    }

    private static func isHanging(_ token: String) -> Bool {
        hanging.contains(token.trimmingCharacters(in: .punctuationCharacters).lowercased())
    }

    private static func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}
