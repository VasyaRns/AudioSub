import XCTest
@testable import AudioSub

final class MatchSpansTests: XCTestCase {
    func testMatchSpansAndHistoryFormat() {
        exercise()
    }

    private func check(_ condition: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(condition, message, file: file, line: line)
    }

    private func exercise() {
    // Список считал строки, где запрос встречается как подстрока: обе «неприложение» давали 2.
    // Сравнение с целым словом давало читалке 0. Оба экрана зовут MatchSpans.count.
    let falseHits = ["неприложение слева", "неприложение справа"]
    check(MatchSpans.spans(in: falseHits[0], query: "приложе").count == 0, "префикс не ищется в середине слова")
    check(MatchSpans.count(in: falseHits, query: "приложе") == 0, "две ложные строки — ноль совпадений")

    let lines = ["приложение здесь", "и ещё приложение"]
    let list = MatchSpans.count(in: lines, query: "приложе")
    let reader = MatchSpans.count(in: lines, query: "приложе")
    check(list == 2, "в списке 2, получили \(list)")
    check(reader == list, "читалка \(reader), список \(list)")

    let twice = MatchSpans.spans(in: "приложение и приложение", query: "приложе")
    check(twice.count == 2, "два вхождения в одной фразе считаются как два, получили \(twice.count)")
    check(twice.ranges.count == twice.count, "число диапазонов совпадает со счётчиком")

    check(MatchSpans.count(in: ["Приложение"], query: "ПРИЛОЖЕ") == 1, "без учёта регистра")
    check(MatchSpans.count(in: ["Ёлка на холме"], query: "елк") == 1, "ё и е — одно")
    check(MatchSpans.count(in: ["приложение"], query: "ложе") == 0, "середина слова не совпадение")
    check(MatchSpans.count(in: ["в приложении без сети"], query: "приложе сети") == 2, "оба слова запроса")
    check(MatchSpans.count(in: ["в приложении"], query: "приложе сети") == 0, "нет второго слова — ноль")
    check(MatchSpans.count(in: ["приложение"], query: "приложе*") == 1, "звезда FTS не часть слова")
    check(MatchSpans.count(in: ["приложение"], query: "\"приложе\"") == 1, "кавычки FTS не часть слова")
    check(MatchSpans.count(in: ["приложение"], query: "приложе:") == 1, "двоеточие FTS не часть слова")
    check(MatchSpans.count(in: ["приложение"], query: "* \":") == 0, "одни служебные символы — пустой запрос")

    check(HistoryFormat.hasCustomName(name: "2026-12-10_10-52", id: "2026-12-10_10-52", startedAt: "2026-12-10T10:52:00") == false, "имя равно id")
    check(HistoryFormat.hasCustomName(name: "2026-12-10 10:52", id: "2026-12-10_10-52", startedAt: "2026-12-10T10:52:00") == false, "автоматическая метка сервиса")
    check(HistoryFormat.hasCustomName(name: "Разговор про приложение", id: "2026-12-10_10-52", startedAt: "2026-12-10T10:52:00"), "своё имя")
    check(HistoryFormat.rowTitle(name: "2026-12-10 10:52", id: "2026-12-10_10-52", startedAt: "2026-12-10T10:52:00") == "10:52", "без своего имени — время")
    check(HistoryFormat.readerDate("2026-12-10T10:49:00") == "10 декабря 2026, 10:49", "заголовок читалки \(HistoryFormat.readerDate("2026-12-10T10:49:00"))")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 15))!
    let week = HistoryRange.week.query(now: now, calendar: calendar)
    check(week.from == "2026-12-04" && week.to == "2026-12-10", "неделя \(week.from ?? "")…\(week.to ?? "")")
    let today = HistoryRange.today.query(now: now, calendar: calendar)
    check(today.from == "2026-12-10" && today.to == "2026-12-10", "сегодня")
    let all = HistoryRange.all.query(now: now, calendar: calendar)
    check(all.from == nil && all.to == nil, "все без границ")

    let phrase = "Напишешь агента, который будет отвечать пользователю в приложении"
    let range = MatchSpans.spans(in: phrase, query: "приложе").ranges[0]
    let snippet = HistoryFormat.snippet(in: phrase, around: range, radius: 24)
    check(snippet.hasPrefix("…"), "сниппет обрезан слева: \(snippet)")
    check(snippet.contains("приложении"), "сниппет держит совпадение: \(snippet)")
    check(HistoryFormat.srtStamp(120) == "00:00:00,120", "srt старт")
    check(HistoryFormat.srtStamp(3480) == "00:00:03,480", "srt конец")
    let srt = HistoryFormat.srt(phrases: [(startMs: 120, endMs: 3480, text: "текст фразы")])
    check(srt == "1\n00:00:00,120 --> 00:00:03,480\nтекст фразы\n", "srt cue \(srt)")
    check(HistoryFormat.matchSummary(matches: 3, sessions: 2) == "3 совпадения в 2 сессиях", HistoryFormat.matchSummary(matches: 3, sessions: 2))
    check(HistoryFormat.matchSummary(matches: 1, sessions: 1) == "1 совпадение в 1 сессии", HistoryFormat.matchSummary(matches: 1, sessions: 1))
    check(HistoryFormat.matchSummary(matches: 21, sessions: 21) == "21 совпадение в 21 сессии", HistoryFormat.matchSummary(matches: 21, sessions: 21))
    check(HistoryFormat.matchSummary(matches: 11, sessions: 11) == "11 совпадений в 11 сессиях", HistoryFormat.matchSummary(matches: 11, sessions: 11))
    check(HistoryFormat.forSessions(1) == "за 1 сессию", HistoryFormat.forSessions(1))
    check(HistoryFormat.forSessions(2) == "за 2 сессии", HistoryFormat.forSessions(2))
    check(HistoryFormat.forSessions(5) == "за 5 сессий", HistoryFormat.forSessions(5))
    check(HistoryFormat.forSessions(11) == "за 11 сессий", HistoryFormat.forSessions(11))
    check(HistoryFormat.forSessions(21) == "за 21 сессию", HistoryFormat.forSessions(21))
    check(HistoryFormat.phraseCount(1) == "1 фраза", HistoryFormat.phraseCount(1))
    check(HistoryFormat.phraseCount(2) == "2 фразы", HistoryFormat.phraseCount(2))
    check(HistoryFormat.phraseCount(5) == "5 фраз", HistoryFormat.phraseCount(5))
    check(HistoryFormat.phraseCount(0) == "0 фраз", HistoryFormat.phraseCount(0))
    check(HistoryFormat.wordCount(22) == "22 слова", HistoryFormat.wordCount(22))
    check(HistoryFormat.wordCount(25) == "25 слов", HistoryFormat.wordCount(25))
    check(HistoryFormat.minuteCount(1) == "1 минута", HistoryFormat.minuteCount(1))
    check(HistoryFormat.minuteCount(2) == "2 минуты", HistoryFormat.minuteCount(2))
    check(HistoryFormat.minuteCount(5) == "5 минут", HistoryFormat.minuteCount(5))
    check(HistoryFormat.minuteCount(11) == "11 минут", HistoryFormat.minuteCount(11))
    check(HistoryFormat.minuteCount(21) == "21 минута", HistoryFormat.minuteCount(21))
    check(HistoryFormat.plural(101, one: "файл", few: "файла", many: "файлов") == "файл", "101 файл")
    check(HistoryFormat.plural(104, one: "замена", few: "замены", many: "замен") == "замены", "104 замены")
    check(HistoryFormat.duration(45) == "45 с", HistoryFormat.duration(45))
    check(HistoryFormat.duration(60) == "1 минута", HistoryFormat.duration(60))
    check(HistoryFormat.duration(120) == "2 минуты", HistoryFormat.duration(120))
    check(HistoryFormat.duration(300) == "5 минут", HistoryFormat.duration(300))
    check(HistoryFormat.duration(3600) == "1 ч", HistoryFormat.duration(3600))
    check(HistoryFormat.duration(3660) == "1 ч 1 минута", HistoryFormat.duration(3660))
    check(HistoryFormat.duration(3900) == "1 ч 5 минут", HistoryFormat.duration(3900))
    check(HistoryFormat.wordsPerMinute(words: 10, durationS: 30) == "—", "короче минуты")
    check(HistoryFormat.wordsPerMinute(words: 1, durationS: 60) == "1 слово/мин", HistoryFormat.wordsPerMinute(words: 1, durationS: 60))
    check(HistoryFormat.wordsPerMinute(words: 2, durationS: 60) == "2 слова/мин", HistoryFormat.wordsPerMinute(words: 2, durationS: 60))
    check(HistoryFormat.wordsPerMinute(words: 5, durationS: 60) == "5 слов/мин", HistoryFormat.wordsPerMinute(words: 5, durationS: 60))
    check(HistoryFormat.wordsPerMinute(words: 21, durationS: 60) == "21 слово/мин", HistoryFormat.wordsPerMinute(words: 21, durationS: 60))
    check(HistoryFormat.speechRate(words: 1, durationS: 30) == "2 слова/мин", HistoryFormat.speechRate(words: 1, durationS: 30))

    let line = { (start: Int, end: Int, text: String) in
        FeedPhrase(startMs: start, endMs: end, ts: "2026-12-10T10:49:0\(start / 1000)", text: text)
    }
    let glued = HistoryFormat.paragraphs([
        line(0, 400, "Первая"),
        line(500, 900, "вторая."),
        line(1_900, 2_300, "После точки"),
        line(2_500, 2_900, "ещё рядом"),
        line(5_000, 5_400, "После паузы"),
    ])
    check(glued.count == 3, "три абзаца, получили \(glued.count)")
    check(glued[0].map(\.text) == ["Первая", "вторая."], "короткая пауза без точки склеивает")
    check(glued[1].map(\.text) == ["После точки", "ещё рядом"], "точка и секунда начинают абзац, короткая пауза его не рвёт")
    check(glued[2].map(\.text) == ["После паузы"], "пауза от 2 с начинает абзац")
    check(glued[0][0].ts == line(0, 400, "Первая").ts, "таймкод абзаца — первая фраза")
    check(
        HistoryFormat.paragraphText(glued) == "Первая вторая.\n\nПосле точки ещё рядом\n\nПосле паузы",
        HistoryFormat.paragraphText(glued))
    let tight = HistoryFormat.paragraphs([
        line(0, 400, "Конец."),
        line(1_399, 1_800, "ещё в абзаце"),
    ])
    check(tight.count == 1, "999 мс после точки не рвёт абзац")
    }
}
