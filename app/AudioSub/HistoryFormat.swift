import Foundation

enum HistoryRange: String, CaseIterable, Identifiable {
    case today
    case week
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: "Сегодня"
        case .week: "Неделя"
        case .all: "Все"
        }
    }

    /// Границы `from`/`to` включительно. Неделя — сегодня и шесть дней до него.
    func query(now: Date = Date(), calendar: Calendar = .current) -> (from: String?, to: String?) {
        switch self {
        case .all:
            return (nil, nil)
        case .today:
            let day = HistoryDay.string(now, calendar: calendar)
            return (day, day)
        case .week:
            let start = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) ?? now
            return (HistoryDay.string(start, calendar: calendar), HistoryDay.string(now, calendar: calendar))
        }
    }
}

enum HistoryFormat {
    /// Сервис сам пишет `# 2026-12-10 10:52`. Это не имя, которое задал человек.
    static func hasCustomName(name: String, id: String, startedAt: String) -> Bool {
        if name == id { return false }
        return name != automaticStamp(startedAt)
    }

    static func rowTitle(name: String, id: String, startedAt: String) -> String {
        if hasCustomName(name: name, id: id, startedAt: startedAt) { return name }
        return clock(startedAt, seconds: false)
    }

    static func readerHeading(name: String, id: String, startedAt: String) -> (title: String, subtitle: String?) {
        let date = readerDate(startedAt)
        if hasCustomName(name: name, id: id, startedAt: startedAt) {
            return (name, date)
        }
        return (date, nil)
    }

    static func readerDate(_ startedAt: String) -> String {
        guard let parts = HistoryDay.parts(startedAt) else { return startedAt }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "ru_RU")
        guard let date = HistoryDay.date(startedAt, calendar: calendar) else { return startedAt }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.calendar = calendar
        formatter.dateFormat = "d MMMM yyyy, HH:mm"
        let text = formatter.string(from: date)
        if text.isEmpty {
            return String(format: "%d.%02d.%04d, %02d:%02d", parts.day, parts.month, parts.year, parts.hour, parts.minute)
        }
        return text
    }

    static func groupTitle(for startedAt: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = HistoryDay.date(startedAt, calendar: calendar) else {
            return String(startedAt.prefix(10))
        }
        if calendar.isDate(date, inSameDayAs: now) { return "Сегодня" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Вчера"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.calendar = calendar
        formatter.dateFormat = "d MMMM yyyy"
        return formatter.string(from: date)
    }

    static func groupKey(for startedAt: String) -> String {
        guard let parts = HistoryDay.parts(startedAt) else { return startedAt }
        return String(format: "%04d-%02d-%02d", parts.year, parts.month, parts.day)
    }

    static func clock(_ value: String, seconds: Bool) -> String {
        let time = value.split(separator: "T").last.map(String.init) ?? value
        let count = seconds ? 8 : 5
        if time.count >= count { return String(time.prefix(count)) }
        return time
    }

    static func duration(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds) с" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) мин" }
        let hours = minutes / 60
        let rest = minutes % 60
        if rest == 0 { return "\(hours) ч" }
        return "\(hours) ч \(rest) мин"
    }

    static func wordsPerMinute(words: Int, durationS: Int) -> String {
        guard durationS >= 60 else { return "—" }
        let rate = Int((Double(words) / (Double(durationS) / 60)).rounded())
        return "\(rate) слово/мин"
    }

    static func modelTitle(_ id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        if id == "gigaam-v3-e2e-ctc" { return "GigaAM v3" }
        return id
    }

    static func countText(_ count: Int, one: String, few: String, many: String) -> String {
        "\(count.formatted()) \(plural(count, one: one, few: few, many: many))"
    }

    static func rowMeta(phrases: Int, matches: Int, searching: Bool) -> String {
        let phraseText = countText(phrases, one: "фраза", few: "фразы", many: "фраз")
        guard searching else { return phraseText }
        let matchText = countText(matches, one: "совпадение", few: "совпадения", many: "совпадений")
        return "\(phraseText) · \(matchText)"
    }

    static func matchSummary(matches: Int, sessions: Int) -> String {
        let matchText = countText(matches, one: "совпадение", few: "совпадения", many: "совпадений")
        return "\(matchText) в \(sessions.formatted()) \(sessionsWord(sessions))"
    }

    /// Окно вокруг первого вхождения. Многоточие стоит там, где фраза обрезана.
    static func snippet(in text: String, around range: Range<String.Index>, radius: Int = 42) -> String {
        let lower = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let upper = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        let clippedStart = lower > text.startIndex
        let clippedEnd = upper < text.endIndex
        let body = text[lower..<upper].trimmingCharacters(in: .whitespacesAndNewlines)
        return (clippedStart ? "…" : "") + body + (clippedEnd ? "…" : "")
    }

    static func firstSnippet(in texts: [String], query: String) -> String {
        for text in texts {
            guard let range = MatchSpans.spans(in: text, query: query).ranges.first else { continue }
            return snippet(in: text, around: range)
        }
        return ""
    }

    static func srtStamp(_ milliseconds: Int) -> String {
        let value = max(0, milliseconds)
        let hours = value / 3_600_000
        let minutes = (value / 60_000) % 60
        let seconds = (value / 1000) % 60
        let millis = value % 1000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, seconds, millis)
    }

    static func srt(phrases: [(startMs: Int, endMs: Int, text: String)]) -> String {
        phrases.enumerated().map { offset, phrase in
            "\(offset + 1)\n\(srtStamp(phrase.startMs)) --> \(srtStamp(phrase.endMs))\n\(phrase.text)\n"
        }.joined(separator: "\n")
    }

    static func plainText(_ lines: [String]) -> String {
        lines.joined(separator: "\n")
    }

    private static func automaticStamp(_ startedAt: String) -> String {
        guard let parts = HistoryDay.parts(startedAt) else { return startedAt }
        return String(format: "%04d-%02d-%02d %02d:%02d", parts.year, parts.month, parts.day, parts.hour, parts.minute)
    }

    private static func sessionsWord(_ count: Int) -> String {
        let value = abs(count) % 100
        let tail = value % 10
        if value > 10 && value < 20 { return "сессиях" }
        if tail == 1 { return "сессии" }
        return "сессиях"
    }

    private static func plural(_ count: Int, one: String, few: String, many: String) -> String {
        let value = abs(count) % 100
        let tail = value % 10
        if value > 10 && value < 20 { return many }
        if tail == 1 { return one }
        if (2...4).contains(tail) { return few }
        return many
    }
}

enum HistoryDay {
    struct Parts {
        var year: Int
        var month: Int
        var day: Int
        var hour: Int
        var minute: Int
        var second: Int
    }

    static func parts(_ value: String) -> Parts? {
        let halves = value.split(separator: "T")
        guard halves.count == 2 else { return nil }
        let date = halves[0].split(separator: "-")
        let time = halves[1].split(separator: ":")
        guard date.count == 3, time.count >= 2,
              let year = Int(date[0]), let month = Int(date[1]), let day = Int(date[2]),
              let hour = Int(time[0]), let minute = Int(time[1]) else { return nil }
        let second = time.count >= 3 ? Int(time[2].prefix(2)) ?? 0 : 0
        return Parts(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    static func date(_ value: String, calendar: Calendar) -> Date? {
        guard let parts = parts(value) else { return nil }
        var components = DateComponents()
        components.calendar = calendar
        components.year = parts.year
        components.month = parts.month
        components.day = parts.day
        components.hour = parts.hour
        components.minute = parts.minute
        components.second = parts.second
        return calendar.date(from: components)
    }

    static func string(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
