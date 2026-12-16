import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ReaderMode: String {
    case feed
    case raw
}

struct HistoryGroup: Identifiable {
    var id: String
    var title: String
    var rows: [HistoryRow]
}

struct HistoryRow: Identifiable {
    var id: String { session.id }
    var session: ServiceSession
    var matchCount: Int
    var snippet: String
}

@MainActor
final class HistoryStore: ObservableObject {
    @Published var query = ""
    @Published var filter = HistoryRange.all
    @Published var catalog: [ServiceSession] = []
    @Published var hits: [SearchHit]?
    @Published var details: [String: ServiceSessionDetail] = [:]
    @Published var detailErrors: [String: String] = [:]
    /// `nil` — markdown ещё не пришёл. Пустая строка — файл действительно пустой (SRT без фраз).
    @Published var rawText: String?
    @Published var rawError: String?
    @Published var searchFailed = false
    @Published var listFailed = false
    @Published var selectedID: String?
    @Published var mode = ReaderMode.feed
    /// Лента склеивает фразы в абзацы. «Построчно» оставляет прежний вид, файл не меняется.
    @Published var paragraphs = true
    @Published var matchIndex = 0
    @Published private(set) var committedQuery = ""

    var endpoint: ServiceEndpoint?
    private var searchGeneration = 0
    private var reloadToken = 0

    /// Пустой запрос сюда не доходит: сеть для поиска вызывается только с непустым `committedQuery`.
    var searching: Bool { !committedQuery.isEmpty && !searchFailed }

    func rows() -> [HistoryRow] {
        let source: [ServiceSession]
        if searching {
            let allowed = Set((hits ?? []).map(\.sessionId))
            source = catalog.filter { allowed.contains($0.id) }
        } else {
            source = catalog
        }
        return source.compactMap { session in
            guard searching else {
                return HistoryRow(session: session, matchCount: 0, snippet: "")
            }
            guard let detail = details[session.id] else { return nil }
            let texts = detail.phrases.map(\.text)
            let count = MatchSpans.count(in: texts, query: committedQuery)
            guard count > 0 else { return nil }
            return HistoryRow(
                session: session,
                matchCount: count,
                snippet: HistoryFormat.firstSnippet(in: texts, query: committedQuery))
        }
    }

    func groups() -> [HistoryGroup] {
        var order: [String] = []
        var buckets: [String: [HistoryRow]] = [:]
        for row in rows() {
            let key = HistoryFormat.groupKey(for: row.session.startedAt)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(row)
        }
        return order.map { key in
            let sample = buckets[key]?.first?.session.startedAt ?? key
            return HistoryGroup(id: key, title: HistoryFormat.groupTitle(for: sample), rows: buckets[key] ?? [])
        }
    }

    var matchTotal: Int {
        rows().reduce(0) { $0 + $1.matchCount }
    }

    /// Детали поиска ещё в пути: пустой список в этот момент не значит «ничего не найдено».
    var loadingMatches: Bool {
        guard searching else { return false }
        let allowed = Set((hits ?? []).map(\.sessionId))
        return catalog.contains { allowed.contains($0.id) && details[$0.id] == nil && detailErrors[$0.id] == nil }
    }

    /// Показать нечего, потому что детали найденных сессий не загрузились.
    var matchesFailed: Bool {
        guard searching, !loadingMatches, rows().isEmpty else { return false }
        let allowed = Set((hits ?? []).map(\.sessionId))
        return catalog.contains { allowed.contains($0.id) && details[$0.id] == nil && detailErrors[$0.id] != nil }
    }

    func selectedDetail() -> ServiceSessionDetail? {
        guard let selectedID else { return nil }
        return details[selectedID]
    }

    func scheduleSearch() {
        searchGeneration += 1
        let generation = searchGeneration
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            committedQuery = ""
            hits = nil
            searchFailed = false
            matchIndex = 0
            reloadToken += 1
            return
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard generation == searchGeneration else { return }
            committedQuery = trimmed
            matchIndex = 0
            await reload()
        }
    }

    func commitSearchNow() async {
        searchGeneration += 1
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            committedQuery = ""
            hits = nil
            searchFailed = false
            matchIndex = 0
            return
        }
        committedQuery = trimmed
        matchIndex = 0
        await reload()
    }

    func openSession(_ id: String) {
        filter = .all
        selectedID = id
        matchIndex = 0
        rawText = nil
        rawError = nil
        detailErrors[id] = nil
    }

    func select(_ id: String) {
        guard selectedID != id else { return }
        selectedID = id
        matchIndex = 0
        rawText = nil
        rawError = nil
        detailErrors[id] = nil
        Task { await refreshSelection() }
    }

    func reload() async {
        reloadToken += 1
        let token = reloadToken
        guard let api = api() else {
            catalog = []
            listFailed = true
            if !committedQuery.isEmpty { searchFailed = true }
            return
        }
        let bounds = filter.query()
        var nextCatalog: [ServiceSession] = []
        var failedList = false
        do {
            nextCatalog = try await api.sessions(from: bounds.from, to: bounds.to)
        } catch {
            failedList = true
        }
        var nextHits: [SearchHit]?
        var failedSearch = false
        if !committedQuery.isEmpty {
            do {
                nextHits = try await api.search(committedQuery)
            } catch {
                failedSearch = true
            }
        }
        guard token == reloadToken else { return }
        catalog = failedList ? [] : nextCatalog
        listFailed = failedList
        if committedQuery.isEmpty {
            hits = nil
            searchFailed = false
        } else {
            hits = nextHits
            searchFailed = failedSearch
        }
        await refreshDetails(token: token, api: api)
        guard token == reloadToken else { return }
        if selectedID == nil, !listFailed {
            selectedID = catalog.first?.id
        }
        await loadRaw(token: token, api: api)
    }

    func loadRawIfNeeded() async {
        guard let api = api() else { return }
        await loadRaw(token: reloadToken, api: api)
    }

    func rename(_ session: ServiceSession) {
        guard !session.active else { return }
        let current = HistoryFormat.hasCustomName(name: session.name, id: session.id, startedAt: session.startedAt) ? session.name : ""
        guard let name = promptName(current: current) else { return }
        do {
            try TranscriptEdits.rename(id: session.id, to: name)
        } catch {
            showError(error.localizedDescription)
            return
        }
        if let index = catalog.firstIndex(where: { $0.id == session.id }) {
            catalog[index].name = name
        }
        if var detail = details[session.id] {
            detail.session.name = name
            details[session.id] = detail
        }
        rawText = nil
        Task { await reload() }
    }

    func delete(_ session: ServiceSession) {
        guard !session.active else { return }
        guard confirmDelete() else { return }
        do {
            try TranscriptEdits.trash(id: session.id)
        } catch {
            showError(error.localizedDescription)
            return
        }
        catalog.removeAll { $0.id == session.id }
        details[session.id] = nil
        if selectedID == session.id {
            selectedID = catalog.first?.id
            rawText = nil
            rawError = nil
            matchIndex = 0
        }
        Task { await reload() }
    }

    func markdown(for id: String) async -> String? {
        if selectedID == id, let rawText { return rawText }
        guard let api = api() else { return nil }
        return try? await api.raw(id)
    }

    func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func refreshSelection() async {
        reloadToken += 1
        let token = reloadToken
        guard let api = api(), let id = selectedID else { return }
        do {
            let detail = try await api.session(id)
            if token == reloadToken {
                details[id] = detail
                detailErrors[id] = nil
            }
        } catch {
            if token == reloadToken { detailErrors[id] = error.localizedDescription }
        }
        await loadRaw(token: token, api: api)
    }

    private func refreshDetails(token: Int, api: ServiceAPI) async {
        for id in detailIDs() {
            guard token == reloadToken else { return }
            do {
                details[id] = try await api.session(id)
                detailErrors[id] = nil
            } catch {
                detailErrors[id] = error.localizedDescription
            }
        }
    }

    private func loadRaw(token: Int, api: ServiceAPI) async {
        guard mode == .raw, let id = selectedID else { return }
        let text: String
        do {
            text = try await api.raw(id)
        } catch {
            guard token == reloadToken, selectedID == id else { return }
            rawError = error.localizedDescription
            return
        }
        guard token == reloadToken, selectedID == id else { return }
        rawText = text
        rawError = nil
    }

    private func detailIDs() -> [String] {
        var ids: [String] = []
        if let selectedID { ids.append(selectedID) }
        if searching {
            let allowed = Set(catalog.map(\.id))
            ids.append(contentsOf: (hits ?? []).map(\.sessionId).filter { allowed.contains($0) })
        }
        var seen: [String] = []
        for id in ids where !seen.contains(id) {
            seen.append(id)
        }
        return seen
    }

    private func api() -> ServiceAPI? {
        guard let endpoint else { return nil }
        return ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
    }

    private func promptName(current: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Переименовать"
        alert.informativeText = "Название запишется первой строкой файла."
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func confirmDelete() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Удалить запись?"
        alert.informativeText = "Файл будет перемещён в Корзину."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Удалить")
        alert.addButton(withTitle: "Отмена")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

struct HistoryList: View {
    @ObservedObject var store: HistoryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            searchField
            Picker("Период", selection: $store.filter) {
                ForEach(HistoryRange.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity, minHeight: 28)
            if store.searchFailed {
                Text("Поиск недоступен")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ColorToken.stop)
                    .padding(.horizontal, 2)
            } else if store.searching, !store.loadingMatches, !store.matchesFailed {
                Text(HistoryFormat.matchSummary(matches: store.matchTotal, sessions: store.rows().count))
                    .font(.system(size: 11))
                    .foregroundStyle(ColorToken.tertiary)
                    .padding(.horizontal, 2)
            }
            sessions
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.window)
        .tint(ColorToken.accent)
        .onChange(of: store.query) { _, _ in
            store.scheduleSearch()
        }
        .onChange(of: store.filter) { _, _ in
            Task { await store.reload() }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ColorToken.tertiary)
            TextField("Поиск", text: $store.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(ColorToken.text)
                .onSubmit { Task { await store.commitSearchNow() } }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var sessions: some View {
        let groups = store.groups()
        if store.loadingMatches {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if groups.isEmpty {
            Text(emptyTitle)
                .font(.system(size: 13))
                .foregroundStyle(ColorToken.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(groups) { group in
                        Text(group.title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(ColorToken.tertiary)
                            .padding(.horizontal, 2)
                            .padding(.top, 6)
                        ForEach(group.rows) { row in
                            sessionButton(row)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(QuietScrollers())
            .onMoveCommand { direction in
                moveSelection(direction, in: groups.flatMap(\.rows))
            }
        }
    }

    private func moveSelection(_ direction: MoveCommandDirection, in rows: [HistoryRow]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.session.id == store.selectedID }
        let next: Int
        switch direction {
        case .up:
            next = max(0, (index ?? rows.count) - 1)
        case .down:
            next = min(rows.count - 1, (index ?? -1) + 1)
        default:
            return
        }
        store.select(rows[next].session.id)
    }

    private var emptyTitle: String {
        if store.listFailed { return "Сервис недоступен" }
        if store.matchesFailed { return "Поиск недоступен" }
        if store.searching { return "Ничего не найдено" }
        return "Записей пока нет"
    }

    private func sessionButton(_ row: HistoryRow) -> some View {
        let selected = store.selectedID == row.session.id
        return Button {
            store.select(row.session.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(HistoryFormat.rowTitle(name: row.session.name, id: row.session.id, startedAt: row.session.startedAt))
                        .font(.system(size: 14, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(ColorToken.text)
                        .lineLimit(1)
                    if row.session.active {
                        Circle()
                            .fill(ColorToken.stop)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("Идёт запись")
                    }
                    Spacer(minLength: 8)
                    Text(HistoryFormat.duration(row.session.durationS))
                        .font(.system(size: 11))
                        .foregroundStyle(ColorToken.tertiary)
                        .monospacedDigit()
                }
                Text(HistoryFormat.rowMeta(phrases: row.session.phrases, matches: row.matchCount, searching: store.searching))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(store.searching ? ColorToken.accent : ColorToken.secondary)
                    .lineLimit(1)
                if store.searching, !row.snippet.isEmpty {
                    Text(row.snippet)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ColorToken.secondary)
                        .lineSpacing(2)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
            .background(selected ? ColorToken.accent.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(ColorToken.accent.opacity(0.7), lineWidth: 1)
                }
            }
        }
        .buttonStyle(PressableButtonStyle())
        .contextMenu {
            Button("Переименовать") { store.rename(row.session) }
                .disabled(row.session.active)
            Button("Удалить", role: .destructive) { store.delete(row.session) }
                .disabled(row.session.active)
        }
    }
}

struct HistoryReader: View {
    @ObservedObject var store: HistoryStore
    var livePartial: String
    @State private var focus = TranscriptFocus()
    @State private var followTail = true
    /// Куда ведёт рельс. `nil` — пользователь листает текст сам.
    @State private var seekMs: Int?
    /// Растёт на каждый жест, иначе повторный клик по той же минуте ничего не двигает.
    @State private var seekToken = 0
    @State private var visibleMs = 0

    var body: some View {
        Group {
            if let detail = store.selectedDetail() {
                reader(detail)
            } else if store.listFailed {
                ContentUnavailableView(
                    "Сервис недоступен",
                    systemImage: "bolt.horizontal.circle",
                    description: Text("История появится, когда сервис снова заработает."))
            } else if let id = store.selectedID, let message = store.detailErrors[id] {
                ContentUnavailableView(
                    "Не удалось прочитать запись",
                    systemImage: "bolt.horizontal.circle",
                    description: Text(message))
            } else if store.selectedID != nil {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    store.catalog.isEmpty ? "Записей пока нет" : "Выберите запись",
                    systemImage: "text.bubble")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.window)
        .tint(ColorToken.accent)
        .onChange(of: store.mode) { _, _ in
            seekMs = nil
            Task { await store.loadRawIfNeeded() }
        }
        .onChange(of: store.selectedID) { _, _ in
            seekMs = nil
            visibleMs = 0
            followTail = true
        }
    }

    private func reader(_ detail: ServiceSessionDetail) -> some View {
        let heading = HistoryFormat.readerHeading(
            name: detail.session.name,
            id: detail.session.id,
            startedAt: detail.session.startedAt)
        let query = store.searching ? store.committedQuery : ""
        let textReady = store.mode == .feed || store.rawText != nil
        let hypothesis = detail.session.active ? livePartial.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let draft = TranscriptDocument.make(
            detail: detail,
            raw: store.rawText ?? "",
            mode: store.mode,
            paragraphs: store.paragraphs,
            draft: hypothesis,
            query: query,
            current: store.matchIndex)
        let count = textReady
            ? draft.ranges.count
            : MatchSpans.count(in: detail.phrases.map(\.text), query: query)
        let index = clampedIndex(count: count)
        let shown = store.matchIndex == index
            ? draft
            : TranscriptDocument.make(
                detail: detail,
                raw: store.rawText ?? "",
                mode: store.mode,
                paragraphs: store.paragraphs,
                draft: hypothesis,
                query: query,
                current: index)
        let pinToEnd = detail.session.active && followTail && !store.searching
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(heading.title)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(ColorToken.text)
                        .lineLimit(2)
                    if detail.session.active {
                        Text("● Идёт запись")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(ColorToken.stop)
                    }
                    if let subtitle = heading.subtitle {
                        Text(subtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(ColorToken.secondary)
                    }
                }
                Spacer(minLength: 12)
                toolbar(detail)
            }
            HStack(spacing: 12) {
                chips(detail.session)
                Picker("Вид", selection: $store.mode) {
                    Text("Лента").tag(ReaderMode.feed)
                    Text("Markdown").tag(ReaderMode.raw)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(minHeight: 28)
                .help("Лента или исходный markdown")
                Picker("Абзацы", selection: $store.paragraphs) {
                    Text("Абзацы").tag(true)
                    Text("Построчно").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(minHeight: 28)
                .disabled(store.mode != .feed)
                .help("Абзацы только на экране. Файл и SRT остаются по фразам")
            }
            if store.searching {
                matchBar(count: count, index: index)
            }
            if store.mode == .raw, store.rawText == nil, let message = store.rawError {
                ContentUnavailableView(
                    "Не удалось прочитать запись",
                    systemImage: "bolt.horizontal.circle",
                    description: Text(message))
            } else if store.mode == .raw && store.rawText == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if detail.phrases.isEmpty && store.mode == .feed && hypothesis.isEmpty {
                Text("В записи пока нет фраз")
                    .font(.system(size: 13))
                    .foregroundStyle(ColorToken.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                let durationMs = max(detail.session.durationS * 1000, detail.phrases.map(\.endMs).max() ?? 0)
                let showRail = store.mode == .feed && durationMs > 0 && !shown.anchors.isEmpty
                ZStack(alignment: .bottom) {
                    HStack(alignment: .top, spacing: 8) {
                        TranscriptView(
                            text: shown.text,
                            anchors: shown.anchors,
                            scrollToken: "\(detail.session.id)-\(store.mode.rawValue)-\(store.paragraphs)-\(index)-\(store.committedQuery)",
                            scrollTo: count > 0 ? shown.ranges[index] : nil,
                            pinToEnd: pinToEnd,
                            seekMs: showRail ? seekMs : nil,
                            seekToken: seekToken,
                            onLeaveTail: { followTail = false },
                            onVisibleMs: { visibleMs = $0 },
                            focus: focus)
                        if showRail {
                            TimeRail(
                                startedAt: detail.session.startedAt,
                                durationMs: durationMs,
                                visibleMs: detail.session.active && followTail ? durationMs : visibleMs,
                                onSeek: { ms in
                                    if detail.session.active, ms >= durationMs - 1_500 {
                                        followTail = true
                                        seekMs = nil
                                    } else {
                                        followTail = false
                                        seekMs = ms
                                        seekToken += 1
                                    }
                                })
                                .frame(width: 28)
                                .frame(maxHeight: .infinity)
                        }
                    }
                    if detail.session.active && !followTail {
                        Button {
                            followTail = true
                        } label: {
                            Text("К концу ↓")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ColorToken.text)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 28)
                                .contentShape(Capsule())
                                .background(ColorToken.field, in: Capsule())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .padding(.bottom, 8)
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(maxWidth: 840, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func toolbar(_ detail: ServiceSessionDetail) -> some View {
        HStack(spacing: 8) {
            ReaderButton(title: "Копировать", systemImage: "doc.on.doc") {
                copy(detail)
            }
            .disabled(detail.phrases.isEmpty)
            Menu {
                Button("Markdown") { export(.markdown, detail: detail) }
                Button("Текст") { export(.text, detail: detail) }
                Button("SubRip") { export(.srt, detail: detail) }
            } label: {
                ReaderLabel(title: "Экспорт", systemImage: "square.and.arrow.down")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            Button {
                reveal(detail.session.id)
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ColorToken.text)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
                    .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Показать в Finder")
        }
    }

    private func chips(_ session: ServiceSession) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                HistoryChip(text: HistoryFormat.duration(session.durationS))
                HistoryChip(text: HistoryFormat.phraseCount(session.phrases))
                HistoryChip(text: HistoryFormat.wordCount(session.words))
                HistoryChip(text: HistoryFormat.wordsPerMinute(words: session.words, durationS: session.durationS))
                if let model = HistoryFormat.modelTitle(session.modelId) {
                    HistoryChip(text: model)
                }
            }
        }
        .frame(height: 22)
    }

    private func matchBar(count: Int, index: Int) -> some View {
        HStack(spacing: 10) {
            Text("Совпадения: \(count.formatted())")
                .font(.system(size: 12))
                .foregroundStyle(ColorToken.secondary)
            Spacer(minLength: 8)
            if count > 0 {
                Text("\(index + 1) из \(count.formatted())")
                    .font(.system(size: 12))
                    .foregroundStyle(ColorToken.text)
                    .monospacedDigit()
            }
            Button {
                store.matchIndex = max(0, index - 1)
            } label: {
                Image(systemName: "chevron.up")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(count == 0 || index <= 0)
            .accessibilityLabel("Предыдущее совпадение")
            Button {
                store.matchIndex = min(count - 1, index + 1)
            } label: {
                Image(systemName: "chevron.down")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(count == 0 || index >= count - 1)
            .accessibilityLabel("Следующее совпадение")
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(ColorToken.text)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func clampedIndex(count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, store.matchIndex), count - 1)
    }

    private func copy(_ detail: ServiceSessionDetail) {
        let text = focus.selectedText() ?? copiedBody(detail)
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Выделение копируется как есть. Без него абзацы склеиваются, построчный вид остаётся по фразе.
    private func copiedBody(_ detail: ServiceSessionDetail) -> String {
        guard store.mode == .feed, store.paragraphs else {
            return HistoryFormat.plainText(detail.phrases.map(\.text))
        }
        let lines = detail.phrases.map {
            FeedPhrase(startMs: $0.startMs, endMs: $0.endMs, ts: $0.ts, text: $0.text)
        }
        return HistoryFormat.paragraphText(HistoryFormat.paragraphs(lines))
    }

    private func reveal(_ id: String) {
        let url = TranscriptEdits.fileURL(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            store.showError("Файл не найден.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func export(_ kind: ExportKind, detail: ServiceSessionDetail) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        switch kind {
        case .markdown:
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.nameFieldStringValue = "\(detail.session.id).md"
        case .text:
            panel.allowedContentTypes = [.plainText]
            panel.nameFieldStringValue = "\(detail.session.id).txt"
        case .srt:
            panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
            panel.nameFieldStringValue = "\(detail.session.id).srt"
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                let body: String
                switch kind {
                case .markdown:
                    guard let raw = await store.markdown(for: detail.session.id) else {
                        store.showError("Не удалось прочитать запись.")
                        return
                    }
                    body = raw
                case .text:
                    body = HistoryFormat.plainText(detail.phrases.map(\.text))
                case .srt:
                    body = HistoryFormat.srt(phrases: detail.phrases.map { ($0.startMs, $0.endMs, $0.text) })
                }
                do {
                    try Data(body.utf8).write(to: url, options: .atomic)
                } catch {
                    store.showError(error.localizedDescription)
                }
            }
        }
    }
}

private enum ExportKind {
    case markdown
    case text
    case srt
}

private struct HistoryChip: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(ColorToken.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(ColorToken.field, in: Capsule())
    }
}

private struct ReaderLabel: View {
    var title: String
    var systemImage: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(ColorToken.text)
        .padding(.horizontal, 12)
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ReaderButton: View {
    var title: String
    var systemImage: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ReaderLabel(title: title, systemImage: systemImage)
        }
        .buttonStyle(.plain)
    }
}

private struct TranscriptAnchor {
    var location: Int
    var startMs: Int
}

@MainActor
private struct TranscriptDocument {
    var text: NSAttributedString
    var ranges: [NSRange]
    var anchors: [TranscriptAnchor]

    static func make(
        detail: ServiceSessionDetail,
        raw: String,
        mode: ReaderMode,
        paragraphs: Bool,
        draft: String,
        query: String,
        current: Int
    ) -> TranscriptDocument {
        switch mode {
        case .feed:
            return feed(detail.phrases, paragraphs: paragraphs, draft: draft, query: query, current: current)
        case .raw:
            return source(raw, query: query, current: current)
        }
    }

    private static func feed(
        _ phrases: [ServicePhrase],
        paragraphs: Bool,
        draft: String,
        query: String,
        current: Int
    ) -> TranscriptDocument {
        let lines = phrases.map { FeedPhrase(startMs: $0.startMs, endMs: $0.endMs, ts: $0.ts, text: $0.text) }
        let groups = paragraphs ? HistoryFormat.paragraphs(lines) : lines.map { [$0] }
        let result = NSMutableAttributedString()
        var ranges: [NSRange] = []
        var anchors: [TranscriptAnchor] = []
        let style = feedStyle()
        for group in groups {
            guard let first = group.first else { continue }
            anchors.append(TranscriptAnchor(location: result.length, startMs: first.startMs))
            let time = HistoryFormat.clock(first.ts, seconds: true)
            append(result, "\(time)\t", font: timeFont, color: ColorToken.AppKit.secondary, style: style)
            let bodyStart = result.length
            var body = ""
            var pieces: [(text: String, at: Int)] = []
            for phrase in group {
                if !body.isEmpty { body += " " }
                if phrase.startMs != first.startMs {
                    anchors.append(TranscriptAnchor(location: bodyStart + (body as NSString).length, startMs: phrase.startMs))
                }
                pieces.append((phrase.text, (body as NSString).length))
                body += phrase.text
            }
            append(result, body + "\n", font: bodyFont, color: ColorToken.AppKit.text, style: style)
            if !query.isEmpty {
                for piece in pieces {
                    for range in MatchSpans.spans(in: piece.text, query: query).ranges {
                        ranges.append(shift(range, in: piece.text, by: bodyStart + piece.at))
                    }
                }
            }
        }
        if !draft.isEmpty {
            let tail = phrases.last?.endMs ?? phrases.last?.startMs ?? 0
            anchors.append(TranscriptAnchor(location: result.length, startMs: tail))
            append(result, "\t" + draft + "\n", font: bodyFont, color: ColorToken.AppKit.secondary, style: style)
        }
        paint(result, ranges: ranges, current: current)
        return TranscriptDocument(text: result, ranges: ranges, anchors: anchors)
    }

    private static func source(_ raw: String, query: String, current: Int) -> TranscriptDocument {
        let result = NSMutableAttributedString()
        var ranges: [NSRange] = []
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = 2
        for line in lines(of: raw) {
            if let parts = phraseLine(line) {
                append(result, parts.prefix, font: timeFont, color: ColorToken.AppKit.secondary, style: style)
                let bodyStart = result.length
                append(result, parts.body, font: bodyFont, color: ColorToken.AppKit.text, style: style)
                if !query.isEmpty {
                    for range in MatchSpans.spans(in: parts.body, query: query).ranges {
                        ranges.append(shift(range, in: parts.body, by: bodyStart))
                    }
                }
                append(result, parts.newline, font: bodyFont, color: ColorToken.AppKit.text, style: style)
            } else {
                append(result, line, font: bodyFont, color: ColorToken.AppKit.text, style: style)
            }
        }
        paint(result, ranges: ranges, current: current)
        return TranscriptDocument(text: result, ranges: ranges, anchors: [])
    }

    private static func paint(_ text: NSMutableAttributedString, ranges: [NSRange], current: Int) {
        let bold = NSFont.systemFont(ofSize: 15, weight: .bold)
        for (index, range) in ranges.enumerated() {
            guard NSMaxRange(range) <= text.length else { continue }
            text.addAttribute(.foregroundColor, value: ColorToken.AppKit.accent, range: range)
            text.addAttribute(.font, value: bold, range: range)
            if index == current {
                text.addAttribute(.backgroundColor, value: ColorToken.AppKit.accentFill, range: range)
            }
        }
    }

    private static func append(
        _ text: NSMutableAttributedString,
        _ string: String,
        font: NSFont,
        color: NSColor,
        style: NSParagraphStyle
    ) {
        text.append(NSAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]))
    }

    private static func shift(_ range: Range<String.Index>, in text: String, by location: Int) -> NSRange {
        let lower = text.utf16.distance(from: text.startIndex, to: range.lowerBound)
        let upper = text.utf16.distance(from: text.startIndex, to: range.upperBound)
        return NSRange(location: location + lower, length: upper - lower)
    }

    private static func lines(of raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in raw {
            current.append(character)
            if character == "\n" {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Таймкод остаётся отдельно, чтобы подсветка не попала в скобки.
    private static func phraseLine(_ line: String) -> (prefix: String, body: String, newline: String)? {
        let newline = line.hasSuffix("\n") ? "\n" : ""
        let content = newline.isEmpty ? line : String(line.dropLast())
        guard content.count >= 11 else { return nil }
        let marker = content.prefix(11)
        let chars = Array(marker)
        guard chars.count == 11,
              chars[0] == "[", chars[3] == ":", chars[6] == ":", chars[9] == "]", chars[10] == " " else { return nil }
        guard number(chars[1], chars[2], max: 23),
              number(chars[4], chars[5], max: 59),
              number(chars[7], chars[8], max: 59) else { return nil }
        return (String(marker), String(content.dropFirst(11)), newline)
    }

    private static func number(_ tens: Character, _ ones: Character, max: Int) -> Bool {
        guard let value = Int(String(tens) + String(ones)) else { return false }
        return value <= max
    }

    private static func feedStyle() -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: 74)]
        style.headIndent = 74
        style.firstLineHeadIndent = 0
        style.paragraphSpacing = 18
        style.lineSpacing = 4
        return style
    }

    private static let bodyFont = NSFont.systemFont(ofSize: 15)
    private static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
}

@MainActor
enum TranscriptEdits {
    static func fileURL(id: String) -> URL {
        let folder = SubtitlesFolder.url
        for ext in ["md", "txt", "srt"] {
            let url = folder.appendingPathComponent("\(id).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder.appendingPathComponent("\(id).md")
    }

    /// Временный файл в той же папке: обрыв записи не оставляет обрезанный markdown на месте сессии.
    static func rename(id: String, to name: String) throws {
        let cleaned = name
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let file = fileURL(id: id)
        let original = try String(contentsOf: file, encoding: .utf8)
        let header = "# \(cleaned)\n"
        let updated: String
        if original.hasPrefix("#") {
            if let newline = original.firstIndex(of: "\n") {
                updated = header + original[original.index(after: newline)...]
            } else {
                updated = header
            }
        } else {
            updated = header + original
        }
        let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).tmp")
        do {
            try Data(updated.utf8).write(to: temp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    static func trash(id: String) throws {
        var destination: NSURL?
        try FileManager.default.trashItem(at: fileURL(id: id), resultingItemURL: &destination)
    }
}

@MainActor
final class TranscriptFocus {
    weak var textView: NSTextView?

    func selectedText() -> String? {
        guard let textView else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0, range.location != NSNotFound else { return nil }
        return (textView.string as NSString).substring(with: range)
    }
}

private final class TailScroll: NSScrollView {
    var onUserScroll: (@MainActor () -> Void)?

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        onUserScroll?()
    }
}

private struct TranscriptView: NSViewRepresentable {
    var text: NSAttributedString
    var anchors: [TranscriptAnchor]
    var scrollToken: String
    var scrollTo: NSRange?
    var pinToEnd: Bool
    var seekMs: Int?
    var seekToken: Int
    var onLeaveTail: () -> Void
    var onVisibleMs: (Int) -> Void
    var focus: TranscriptFocus

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.selectedTextAttributes = [.backgroundColor: ColorToken.AppKit.selection]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        let scroll = TailScroll()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = textView
        applyScroller(scroll, trackTime: !anchors.isEmpty)
        let coordinator = context.coordinator
        scroll.onUserScroll = { @MainActor [weak coordinator] in
            coordinator?.noteUser(scroll)
        }
        coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scroll,
            queue: .main
        ) { [weak coordinator] _ in
            // Очередь `.main`: колбэк уже на главном потоке, протокол уведомления этого не говорит.
            MainActor.assumeIsolated {
                coordinator?.noteUser(scroll)
            }
        }
        focus.textView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.onLeaveTail = onLeaveTail
        coordinator.onVisibleMs = onVisibleMs
        coordinator.anchors = anchors
        coordinator.pinning = pinToEnd
        focus.textView = textView
        applyScroller(scroll, trackTime: !anchors.isEmpty)
        let width = scroll.contentSize.width
        let needsScroll = coordinator.token != scrollToken || (coordinator.width == 0 && width > 0)
        coordinator.width = width
        if width > 0 {
            textView.frame.size.width = width
            textView.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        let textChanged = !textView.attributedString().isEqual(to: text)
        let samePlace = !needsScroll
        if pinToEnd && (textChanged || !coordinator.wasPinning) {
            coordinator.programmatic = true
        }
        if textChanged {
            let selected = textView.selectedRange()
            let origin = scroll.contentView.bounds.origin
            textView.textStorage?.setAttributedString(text)
            let length = (textView.string as NSString).length
            if selected.location != NSNotFound, NSMaxRange(selected) <= length {
                textView.setSelectedRange(selected)
            }
            if samePlace && !pinToEnd {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        if pinToEnd && (textChanged || !coordinator.wasPinning) {
            pin(scroll, textView: textView)
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.programmatic = false
            }
        } else if needsScroll {
            coordinator.lastSeekToken = seekToken
            coordinator.token = scrollToken
            guard let scrollTo else {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                coordinator.wasPinning = pinToEnd
                coordinator.publish(scroll, textView: textView, fromScroll: false)
                return
            }
            if let container = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: container)
            }
            textView.scrollRangeToVisible(scrollTo)
        } else if let seekMs, seekToken != coordinator.lastSeekToken, !pinToEnd {
            coordinator.lastSeekToken = seekToken
            coordinator.programmatic = true
            reveal(seekMs, in: scroll, textView: textView, anchors: anchors)
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.programmatic = false
            }
        }
        coordinator.wasPinning = pinToEnd
        if needsScroll {
            coordinator.token = scrollToken
        }
        coordinator.publish(scroll, textView: textView, fromScroll: false)
    }

    private func applyScroller(_ scroll: NSScrollView, trackTime: Bool) {
        if trackTime {
            scroll.hasVerticalScroller = false
        } else {
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
        }
    }

    /// Фраза с этим временем оказывается у верхнего края, а не в центре экрана.
    private func reveal(_ ms: Int, in scroll: NSScrollView, textView: NSTextView, anchors: [TranscriptAnchor]) {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return }
        layout.ensureLayout(for: container)
        let length = (textView.string as NSString).length
        guard length > 0 else { return }
        let location = min(anchors.last(where: { $0.startMs <= ms })?.location ?? 0, length - 1)
        let glyph = layout.glyphIndexForCharacter(at: location)
        let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let clip = scroll.contentView
        let limit = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        let y = min(limit, max(0, rect.origin.y - textView.textContainerInset.height))
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    private func pin(_ scroll: NSScrollView, textView: NSTextView) {
        if let container = textView.textContainer {
            textView.layoutManager?.ensureLayout(for: container)
        }
        let clip = scroll.contentView
        let height = scroll.documentView?.frame.height ?? 0
        let origin = NSPoint(x: 0, y: max(0, height - clip.bounds.height))
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }

    @MainActor
    final class Coordinator {
        var token: String?
        var width: CGFloat = 0
        var programmatic = false
        var pinning = false
        var wasPinning = false
        var lastSeekToken = 0
        var lastEmitted = -1
        var anchors: [TranscriptAnchor] = []
        var onLeaveTail: () -> Void = {}
        var onVisibleMs: (Int) -> Void = { _ in }

        func publish(_ scroll: NSScrollView, textView: NSTextView, fromScroll: Bool) {
            guard !anchors.isEmpty else { return }
            if pinning && !fromScroll { return }
            guard let ms = visibleTime(scroll, textView: textView) else { return }
            if abs(ms - lastEmitted) < 800 { return }
            lastEmitted = ms
            let report = onVisibleMs
            if fromScroll {
                report(ms)
            } else {
                DispatchQueue.main.async {
                    report(ms)
                }
            }
        }

        private func visibleTime(_ scroll: NSScrollView, textView: NSTextView) -> Int? {
            guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
            layout.ensureLayout(for: container)
            let y = scroll.contentView.bounds.minY + textView.textContainerInset.height + 1
            let glyph = layout.glyphIndex(for: NSPoint(x: 1, y: max(0, y)), in: container)
            let char = layout.characterIndexForGlyph(at: glyph)
            var found = anchors[0].startMs
            for anchor in anchors where anchor.location <= char {
                found = anchor.startMs
            }
            return found
        }
        /// Токен уведомления. `deinit` не изолирован, а снимается наблюдатель только здесь.
        nonisolated(unsafe) var observer: NSObjectProtocol?

        func noteUser(_ scroll: NSScrollView) {
            if let textView = scroll.documentView as? NSTextView {
                publish(scroll, textView: textView, fromScroll: true)
            }
            guard pinning, !programmatic else { return }
            guard let doc = scroll.documentView else { return }
            let visible = scroll.contentView.bounds
            if doc.frame.height <= visible.height + 1 { return }
            if doc.frame.maxY - visible.maxY > 48 {
                onLeaveTail()
            }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}

/// Минуты записи вместо полосы прокрутки. Плашка — текущее время, её тащат; риск переносит к этой минуте.
private struct TimeRail: View {
    var startedAt: String
    var durationMs: Int
    var visibleMs: Int
    var onSeek: (Int) -> Void

    @State private var dragY: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height, 1)
            let shown = dragY.map { ms(at: $0, height: height) } ?? visibleMs
            let thumbY = y(for: shown, height: height)
            ZStack(alignment: .topLeading) {
                ForEach(ticks(height: height)) { tick in
                    if abs(y(for: tick.ms, height: height) - thumbY) > 14 {
                        Text(label(tick.ms))
                            .font(.system(size: 8))
                            .monospacedDigit()
                            .foregroundStyle(ColorToken.tertiary)
                            .lineLimit(1)
                            .frame(width: 28, alignment: .trailing)
                            .offset(y: y(for: tick.ms, height: height) - 5)
                    }
                }
                Text(label(shown))
                    .font(.system(size: 9, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ColorToken.text)
                    .lineLimit(1)
                    .padding(.horizontal, 3)
                    .frame(height: 18)
                    .background(ColorToken.field, in: Capsule())
                    .fixedSize()
                    .frame(width: 28, alignment: .trailing)
                    .offset(y: min(max(0, thumbY - 9), height - 18))
            }
            .frame(width: 28, height: height, alignment: .topLeading)
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { value in
                let next = min(max(0, value.location.y), height)
                dragY = next
                onSeek(ms(at: next, height: height))
            }.onEnded { value in
                let next = min(max(0, value.location.y), height)
                dragY = nil
                onSeek(ms(at: next, height: height))
            })
            .accessibilityElement()
            .accessibilityLabel("Место в записи")
            .accessibilityValue(label(visibleMs))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 60_000 : -60_000
                onSeek(min(durationMs, max(0, visibleMs + step)))
            }
        }
    }

    private struct Tick: Identifiable {
        var ms: Int
        var id: Int { ms }
    }

    private func ticks(height: CGFloat) -> [Tick] {
        let minutes = max(1, durationMs / 60_000)
        let slots = max(1, Int(height / 36))
        let raw = max(1, Int((Double(minutes) / Double(slots)).rounded(.up)))
        let choices = [1, 2, 5, 10, 15, 20, 30, 60]
        let step = (choices.first { $0 >= raw } ?? 60) * 60_000
        var marks: [Tick] = []
        var ms = step
        while ms < durationMs {
            marks.append(Tick(ms: ms))
            ms += step
        }
        return marks
    }

    private func y(for ms: Int, height: CGFloat) -> CGFloat {
        guard durationMs > 0 else { return 0 }
        return height * CGFloat(min(max(0, ms), durationMs)) / CGFloat(durationMs)
    }

    private func ms(at y: CGFloat, height: CGFloat) -> Int {
        guard height > 1, durationMs > 0 else { return 0 }
        let fraction = min(1, max(0, y / height))
        return Int((fraction * Double(durationMs)).rounded())
    }

    private func label(_ ms: Int) -> String {
        let base = HistoryFormat.clock(startedAt, seconds: false)
        let parts = base.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]) else { return base }
        let total = hour * 60 + minute + max(0, ms) / 60_000
        return String(format: "%02d:%02d", (total / 60) % 24, total % 60)
    }
}

/// Полоса списка появляется только на время прокрутки и без дорожки.
private struct QuietScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { QuietHook() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class QuietHook: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        quieten()
    }

    override func layout() {
        super.layout()
        quieten()
    }

    /// Фон списка — сосед прокрутки, а не её содержимое, поэтому смотрим и вверх, и рядом.
    private func quieten() {
        var current: NSView? = self
        var depth = 0
        while let view = current, depth < 6 {
            if let scroll = view as? NSScrollView {
                apply(scroll)
                return
            }
            if let scroll = nearestScroll(in: view) {
                apply(scroll)
                return
            }
            current = view.superview
            depth += 1
        }
    }

    private func nearestScroll(in view: NSView) -> NSScrollView? {
        for subview in view.subviews {
            if let scroll = subview as? NSScrollView { return scroll }
            for nested in subview.subviews {
                if let scroll = nested as? NSScrollView { return scroll }
            }
        }
        return nil
    }

    private func apply(_ scroll: NSScrollView) {
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
    }
}
