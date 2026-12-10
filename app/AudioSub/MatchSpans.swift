import Foundation

/// Все вхождения запроса. Список и читалка берут число отсюда, чтобы оно не разъезжалось.
struct MatchSpans: Equatable {
    var ranges: [Range<String.Index>]
    var count: Int { ranges.count }

    static func count(in texts: [String], query: String) -> Int {
        texts.reduce(0) { $0 + spans(in: $1, query: query).count }
    }

    /// Слова запроса — префиксы слов текста, без регистра и диакритики.
    /// «приложе» находит «приложение», но не «неприложение» и не «ложе» в середине.
    /// `* " :` убираются до нарезки: это служебные символы FTS, не часть слова.
    /// Несколько слов — все должны встретиться, иначе вхождений ноль.
    static func spans(in text: String, query: String) -> MatchSpans {
        let tokens = pieces(in: stripFTS(query)).map(\.text)
        guard !tokens.isEmpty else { return MatchSpans(ranges: []) }
        var matched: [Range<String.Index>] = []
        var seen = Array(repeating: false, count: tokens.count)
        for piece in pieces(in: text) {
            for (index, token) in tokens.enumerated() where hasPrefix(piece.text, token) {
                matched.append(piece.range)
                seen[index] = true
                break
            }
        }
        guard seen.allSatisfy({ $0 }) else { return MatchSpans(ranges: []) }
        return MatchSpans(ranges: matched)
    }
}

private struct TextPiece {
    var text: String
    var range: Range<String.Index>
}

private func stripFTS(_ text: String) -> String {
    text.filter { $0 != "*" && $0 != "\"" && $0 != ":" }
}

private func pieces(in text: String) -> [TextPiece] {
    var result: [TextPiece] = []
    var index = text.startIndex
    while index < text.endIndex {
        while index < text.endIndex, !isWord(text[index]) {
            index = text.index(after: index)
        }
        guard index < text.endIndex else { break }
        let start = index
        while index < text.endIndex, isWord(text[index]) {
            index = text.index(after: index)
        }
        result.append(TextPiece(text: String(text[start..<index]), range: start..<index))
    }
    return result
}

private func isWord(_ character: Character) -> Bool {
    character.isLetter || character.isNumber
}

private let matchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

private func hasPrefix(_ word: String, _ token: String) -> Bool {
    guard word.count >= token.count else { return false }
    let head = String(word.prefix(token.count))
    return head.compare(token, options: matchOptions, locale: .current) == .orderedSame
}
