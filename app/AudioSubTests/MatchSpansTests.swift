import Darwin
import Foundation

@main
struct MatchSpansTest {
    static func main() {
        run()
    }
}

private func check(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL \(message)\n", stderr)
        exit(1)
    }
}

private func run() {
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

    print("ok")
}
