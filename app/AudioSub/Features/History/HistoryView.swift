import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HistoryList: View {
    @ObservedObject var store: HistoryStore
    var searchFocusTick = 0
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: SpaceToken.control) {
            searchField
            Picker("Период", selection: $store.filter) {
                ForEach(HistoryRange.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity, minHeight: 28)
            .accessibilityLabel("Период")
            if store.searchFailed {
                Text("Поиск недоступен")
                    .font(TypeToken.font(TypeToken.caption, weight: .medium))
                    .foregroundStyle(ColorToken.stop)
                    .padding(.horizontal, SpaceToken.tight)
            } else if store.searching, !store.loadingMatches, !store.matchesFailed {
                Text(HistoryFormat.matchSummary(matches: store.matchTotal, sessions: store.rows().count))
                    .font(TypeToken.font(TypeToken.caption))
                    .foregroundStyle(ColorToken.tertiary)
                    .padding(.horizontal, SpaceToken.tight)
            }
            sessions
        }
        .padding(SpaceToken.list)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.window)
        .tint(ColorToken.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Список записей")
        .onChange(of: store.query) { _, _ in
            store.scheduleSearch()
        }
        .onChange(of: store.filter) { _, _ in
            Task { await store.reload() }
        }
        .onChange(of: searchFocusTick) { _, _ in
            searchFocused = true
        }
        .onAppear {
            if searchFocusTick > 0 {
                searchFocused = true
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: SpaceToken.inline) {
            Image(systemName: "magnifyingglass")
                .font(TypeToken.font(TypeToken.body, weight: .medium))
                .foregroundStyle(ColorToken.secondary)
                .accessibilityHidden(true)
            TextField("Поиск", text: $store.query)
                .textFieldStyle(.plain)
                .font(TypeToken.font(TypeToken.body))
                .foregroundStyle(ColorToken.text)
                .focused($searchFocused)
                .onSubmit { Task { await store.commitSearchNow() } }
                .accessibilityLabel("Поиск записей")
        }
        .padding(.horizontal, SpaceToken.control)
        .frame(height: 30)
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
    }

    @ViewBuilder
    private var sessions: some View {
        let groups = store.groups()
        if store.loadingMatches {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Поиск")
        } else if groups.isEmpty {
            Text(emptyTitle)
                .font(TypeToken.font(TypeToken.body))
                .foregroundStyle(ColorToken.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: SpaceToken.sm) {
                    ForEach(groups) { group in
                        Text(group.title)
                            .font(TypeToken.font(TypeToken.caption, weight: .medium))
                            .foregroundStyle(ColorToken.tertiary)
                            .padding(.horizontal, SpaceToken.tight)
                            .padding(.top, SpaceToken.chip)
                            .accessibilityAddTraits(.isHeader)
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
            VStack(alignment: .leading, spacing: SpaceToken.sm) {
                HStack(alignment: .firstTextBaseline, spacing: SpaceToken.chip) {
                    Text(HistoryFormat.rowTitle(name: row.session.name, id: row.session.id, startedAt: row.session.startedAt))
                        .font(TypeToken.font(TypeToken.callout, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(ColorToken.text)
                        .lineLimit(1)
                    if row.session.active {
                        Circle()
                            .fill(ColorToken.stop)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: SpaceToken.inline)
                    Text(HistoryFormat.duration(row.session.durationS))
                        .font(TypeToken.font(TypeToken.caption))
                        .foregroundStyle(ColorToken.tertiary)
                        .monospacedDigit()
                }
                Text(HistoryFormat.rowMeta(phrases: row.session.phrases, matches: row.matchCount, searching: store.searching))
                    .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                    .foregroundStyle(store.searching ? ColorToken.accent : ColorToken.secondary)
                    .lineLimit(1)
                if store.searching, !row.snippet.isEmpty {
                    Text(row.snippet)
                        .font(TypeToken.font(TypeToken.captionLoose))
                        .foregroundStyle(ColorToken.secondary)
                        .lineSpacing(SpaceToken.tight)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(SpaceToken.card)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
            .background(selected ? ColorToken.accent.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: RadiusToken.card))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: RadiusToken.card)
                        .strokeBorder(ColorToken.accent.opacity(0.7), lineWidth: 1)
                }
            }
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(HistoryFormat.rowTitle(name: row.session.name, id: row.session.id, startedAt: row.session.startedAt))
        .accessibilityValue(sessionValue(row))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("Переименовать") { store.rename(row.session) }
                .disabled(row.session.active)
            Button("Удалить", role: .destructive) { store.delete(row.session) }
                .disabled(row.session.active)
        }
    }

    private func sessionValue(_ row: HistoryRow) -> String {
        var parts = [
            HistoryFormat.duration(row.session.durationS),
            HistoryFormat.rowMeta(phrases: row.session.phrases, matches: row.matchCount, searching: store.searching),
        ]
        if row.session.active {
            parts.append("Идёт запись")
        }
        if store.searching, !row.snippet.isEmpty {
            parts.append(row.snippet)
        }
        return parts.joined(separator: ", ")
    }
}

struct HistoryReader: View {
    @ObservedObject var store: HistoryStore
    var livePartial: String
    @ObservedObject var model: CaptureModel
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
                    .accessibilityLabel("Загрузка записи")
            } else {
                ContentUnavailableView(
                    store.catalog.isEmpty ? "Записей пока нет" : "Выберите запись",
                    systemImage: "text.bubble")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.window)
        .tint(ColorToken.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Чтение записи")
        .onChange(of: store.mode) { _, _ in
            seekMs = nil
            Task { await store.loadRawIfNeeded() }
        }
        .onChange(of: store.selectedID) { _, _ in
            seekMs = nil
            visibleMs = 0
            followTail = true
            registerCopy()
        }
        .onAppear { registerCopy() }
        .onDisappear { model.historyCopyHandler = nil }
    }

    private func registerCopy() {
        let store = store
        let focus = focus
        model.historyCopyHandler = {
            guard let detail = store.selectedDetail() else { return }
            let text = focus.selectedText() ?? Self.copiedBody(detail, store: store)
            guard !text.isEmpty else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    private static func copiedBody(_ detail: ServiceSessionDetail, store: HistoryStore) -> String {
        guard store.mode == .feed, store.paragraphs else {
            return HistoryFormat.plainText(detail.phrases.map(\.text))
        }
        let lines = detail.phrases.map {
            FeedPhrase(startMs: $0.startMs, endMs: $0.endMs, ts: $0.ts, text: $0.text)
        }
        return HistoryFormat.paragraphText(HistoryFormat.paragraphs(lines))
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
        return VStack(alignment: .leading, spacing: SpaceToken.list) {
            HStack(alignment: .center, spacing: SpaceToken.card) {
                VStack(alignment: .leading, spacing: SpaceToken.tight) {
                    Text(heading.title)
                        .font(TypeToken.font(TypeToken.readerTitle, weight: .bold))
                        .foregroundStyle(ColorToken.text)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    if detail.session.active {
                        Text("● Идёт запись")
                            .font(TypeToken.font(TypeToken.body, weight: .medium))
                            .foregroundStyle(ColorToken.stop)
                            .accessibilityLabel("Идёт запись")
                    }
                    if let subtitle = heading.subtitle {
                        Text(subtitle)
                            .font(TypeToken.font(TypeToken.body))
                            .foregroundStyle(ColorToken.secondary)
                    }
                }
                Spacer(minLength: SpaceToken.card)
                toolbar(detail)
            }
            HStack(spacing: SpaceToken.card) {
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
                .accessibilityLabel("Вид")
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
                .accessibilityLabel("Абзацы")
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
                    .accessibilityLabel("Загрузка markdown")
            } else if detail.phrases.isEmpty && store.mode == .feed && hypothesis.isEmpty {
                Text("В записи пока нет фраз")
                    .font(TypeToken.font(TypeToken.body))
                    .foregroundStyle(ColorToken.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                let durationMs = max(detail.session.durationS * 1000, detail.phrases.map(\.endMs).max() ?? 0)
                let showRail = store.mode == .feed && durationMs > 0 && !shown.anchors.isEmpty
                ZStack(alignment: .bottom) {
                    HStack(alignment: .top, spacing: SpaceToken.inline) {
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
                                .frame(width: TimeRail.width)
                                .frame(maxHeight: .infinity)
                        }
                    }
                    if detail.session.active && !followTail {
                        Button {
                            followTail = true
                        } label: {
                            Text("К концу ↓")
                                .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                                .foregroundStyle(ColorToken.text)
                                .padding(.horizontal, SpaceToken.card)
                                .frame(minHeight: 28)
                                .contentShape(Capsule())
                                .background(ColorToken.field, in: Capsule())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("К концу записи")
                        .padding(.bottom, SpaceToken.inline)
                    }
                }
            }
        }
        .padding(.horizontal, SpaceToken.page)
        .padding(.vertical, SpaceToken.reader)
        .frame(maxWidth: 840, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func toolbar(_ detail: ServiceSessionDetail) -> some View {
        HStack(spacing: SpaceToken.inline) {
            ReaderButton(title: "Копировать", systemImage: "doc.on.doc") {
                copy(detail)
            }
            .disabled(detail.phrases.isEmpty)
            .accessibilityLabel("Копировать")
            Menu {
                Button("Markdown") { export(.markdown, detail: detail) }
                Button("Текст") { export(.text, detail: detail) }
                Button("SubRip") { export(.srt, detail: detail) }
            } label: {
                ReaderLabel(title: "Экспорт", systemImage: "square.and.arrow.down")
            }
            .menuStyle(.button)
            .buttonStyle(PressableButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Экспорт")
            Button {
                reveal(detail.session.id)
            } label: {
                Image(systemName: "folder")
                    .font(TypeToken.font(TypeToken.callout, weight: .medium))
                    .foregroundStyle(ColorToken.text)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
                    .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("Показать в Finder")
        }
    }

    private func chips(_ session: ServiceSession) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: SpaceToken.chip) {
                Chip(text: HistoryFormat.duration(session.durationS), weight: .regular, shape: .capsule)
                Chip(text: HistoryFormat.phraseCount(session.phrases), weight: .regular, shape: .capsule)
                Chip(text: HistoryFormat.wordCount(session.words), weight: .regular, shape: .capsule)
                Chip(text: HistoryFormat.wordsPerMinute(words: session.words, durationS: session.durationS), weight: .regular, shape: .capsule)
                if let model = HistoryFormat.modelTitle(session.modelId) {
                    Chip(text: model, weight: .regular, shape: .capsule)
                }
            }
        }
        .frame(height: 22)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Сведения о записи")
    }

    private func matchBar(count: Int, index: Int) -> some View {
        HStack(spacing: SpaceToken.control) {
            Text("Совпадения: \(count.formatted())")
                .font(TypeToken.font(TypeToken.footnote))
                .foregroundStyle(ColorToken.secondary)
            Spacer(minLength: SpaceToken.inline)
            if count > 0 {
                Text("\(index + 1) из \(count.formatted())")
                    .font(TypeToken.font(TypeToken.footnote))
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
            .buttonStyle(PressableButtonStyle())
            .disabled(count == 0 || index <= 0)
            .accessibilityLabel("Предыдущее совпадение")
            .accessibilityValue(count > 0 ? "\(index + 1) из \(count.formatted())" : "Нет совпадений")
            Button {
                store.matchIndex = min(count - 1, index + 1)
            } label: {
                Image(systemName: "chevron.down")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(count == 0 || index >= count - 1)
            .accessibilityLabel("Следующее совпадение")
            .accessibilityValue(count > 0 ? "\(index + 1) из \(count.formatted())" : "Нет совпадений")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Совпадения")
        .accessibilityValue(count > 0 ? "\(index + 1) из \(count.formatted())" : "Нет совпадений")
        .font(TypeToken.font(TypeToken.caption, weight: .semibold))
        .foregroundStyle(ColorToken.text)
        .padding(.horizontal, SpaceToken.card)
        .frame(height: 30)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.control))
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
        Self.copiedBody(detail, store: store)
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

private struct ReaderLabel: View {
    var title: String
    var systemImage: String

    var body: some View {
        HStack(spacing: SpaceToken.chip) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(TypeToken.font(TypeToken.body, weight: .medium))
        .foregroundStyle(ColorToken.text)
        .padding(.horizontal, SpaceToken.card)
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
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
        .buttonStyle(PressableButtonStyle())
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
        style.lineSpacing = SpaceToken.xs
        style.paragraphSpacing = SpaceToken.tight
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
        let bold = TypeToken.AppKit.font(TypeToken.headline, weight: .bold)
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
        style.paragraphSpacing = SpaceToken.cardPad
        style.lineSpacing = SpaceToken.sm
        return style
    }

    private static let bodyFont = TypeToken.AppKit.font(TypeToken.headline)
    private static let timeFont = TypeToken.AppKit.monospacedDigit(TypeToken.footnote, weight: .regular)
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
        textView.textContainerInset = NSSize(width: 0, height: SpaceToken.sm)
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
    /// 10 pt «ЧЧ:ММ» с monospacedDigit не влезает в прежние 28 pt.
    static let width: CGFloat = 40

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
                    if abs(y(for: tick.ms, height: height) - thumbY) > 16 {
                        Text(label(tick.ms))
                            .font(TypeToken.font(TypeToken.railTick))
                            .monospacedDigit()
                            .foregroundStyle(ColorToken.tertiary)
                            .lineLimit(1)
                            .frame(width: Self.width, alignment: .trailing)
                            .offset(y: y(for: tick.ms, height: height) - 6)
                            .accessibilityHidden(true)
                    }
                }
                Text(label(shown))
                    .font(TypeToken.font(TypeToken.railTick, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ColorToken.text)
                    .lineLimit(1)
                    .padding(.horizontal, SpaceToken.xs)
                    .frame(height: 18)
                    .background(ColorToken.field, in: Capsule())
                    .fixedSize()
                    .frame(width: Self.width, alignment: .trailing)
                    .offset(y: min(max(0, thumbY - 9), height - 18))
                    .accessibilityHidden(true)
            }
            .frame(width: Self.width, height: height, alignment: .topLeading)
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
