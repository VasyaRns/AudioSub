import CoreGraphics
import Darwin
import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case dashboard, history, models, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: "Дашборд"
        case .history: "История"
        case .models: "Модели"
        case .settings: "Настройки"
        }
    }

    var symbol: String {
        switch self {
        case .dashboard: "square.grid.2x2"
        case .history: "clock"
        case .models: "cube"
        case .settings: "slider.horizontal.3"
        }
    }
}

struct MainWindow: View {
    static let windowID = "library"

    @ObservedObject var model: CaptureModel
    @ObservedObject var settings: AppSettings
    @StateObject private var history = HistoryStore()
    @State private var section = AppSection.dashboard
    @State private var health: ServiceHealth?
    @State private var stats: ServiceStats?
    /// Окно между опросами, тот же user+system, что у сервиса. Первые 2 с ещё не с чем сравнить.
    @State private var appCPU: Double?
    /// Макет не прячет сайдбар. Если колонка всё же свернётся, возвращаем её.
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    // Колонка сайдбара сама уходит под заголовок, светофор рисует система и не перекрывает текст.
    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 200, max: 200)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
                .toolbar(removing: .title)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 960, minHeight: 560)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .containerBackground(ColorToken.window, for: .window)
        .tint(ColorToken.accent)
        .preferredColorScheme(.dark)
        .accessibilityLabel("Субтитры")
        .task { await poll() }
        .task(id: model.endpoint) { await watchHistory() }
        .onAppear { applyRequestedSection(model.requestedSection) }
        .onChange(of: model.requestedSection) { _, value in
            applyRequestedSection(value)
        }
        .onChange(of: model.searchFocusTick) { _, _ in
            section = .history
        }
        .onChange(of: columnVisibility) { _, value in
            if value == .detailOnly {
                columnVisibility = .all
            }
        }
        .onChange(of: model.savedPhraseTick) { _, _ in
            Task { await history.reload() }
        }
    }

    private func applyRequestedSection(_ value: String?) {
        guard let value, let next = AppSection(rawValue: value) else { return }
        section = next
        model.requestedSection = nil
    }

    /// Дашборд в макете без строк сессий. Когда строка появится, она зовёт этот метод.
    func openHistory(sessionID: String) {
        section = .history
        history.openSession(sessionID)
        Task { await history.reload() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: SpaceToken.xs) {
            HStack(spacing: SpaceToken.inline) {
                Image(systemName: "waveform")
                    .font(TypeToken.font(TypeToken.callout, weight: .semibold))
                    .foregroundStyle(ColorToken.accent)
                    .accessibilityHidden(true)
                Text("Субтитры")
                    .font(TypeToken.font(TypeToken.headline, weight: .semibold))
                    .foregroundStyle(ColorToken.text)
            }
            .padding(.horizontal, SpaceToken.control)
            .padding(.top, SpaceToken.inline)
            .padding(.bottom, SpaceToken.cardPad)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel("Субтитры")

            ForEach(AppSection.allCases) { item in
                let selected = section == item
                Button {
                    section = item
                } label: {
                    HStack(spacing: SpaceToken.row) {
                        Image(systemName: item.symbol)
                            .font(TypeToken.font(TypeToken.body, weight: .regular))
                            .foregroundStyle(selected ? ColorToken.accent : ColorToken.secondary)
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                        Text(item.title)
                            .font(TypeToken.font(TypeToken.body, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? ColorToken.text : ColorToken.text.opacity(0.82))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, SpaceToken.control)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(Rectangle())
                    .background(selected ? ColorToken.selected : Color.clear, in: RoundedRectangle(cornerRadius: RadiusToken.field))
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }

            Spacer(minLength: 0)
            serviceCard
        }
        .padding(.horizontal, SpaceToken.sidebar)
        .padding(.bottom, SpaceToken.section)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ColorToken.sidebar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Разделы")
        .onMoveCommand { direction in
            moveSection(direction)
        }
    }

    private func moveSection(_ direction: MoveCommandDirection) {
        let all = AppSection.allCases
        guard let index = all.firstIndex(of: section) else { return }
        switch direction {
        case .up where index > all.startIndex:
            section = all[index - 1]
        case .down where index < all.endIndex - 1:
            section = all[index + 1]
        default:
            break
        }
    }

    private var serviceCard: some View {
        VStack(alignment: .leading, spacing: SpaceToken.sm) {
            HStack(spacing: SpaceToken.inline) {
                serviceMark
                Text(serviceTitle)
                    .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                    .foregroundStyle(ColorToken.text)
                    .lineLimit(1)
            }
            Text(serviceDetail)
                .font(TypeToken.font(TypeToken.caption))
                .foregroundStyle(ColorToken.tertiary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(SpaceToken.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.card))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(serviceTitle)
        .accessibilityValue(serviceDetail.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Работает — залитый круг, иначе кольцо: статус читается и без цвета.
    private var serviceMark: some View {
        Group {
            if serviceUp {
                Circle()
                    .fill(ColorToken.ok)
            } else {
                Circle()
                    .strokeBorder(ColorToken.stop, lineWidth: 1.5)
            }
        }
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
    }

    private var serviceTitle: String {
        serviceUp ? "Сервис работает" : (model.endpoint == nil && model.serviceProblem == nil ? "Сервис запускается" : "Сервис недоступен")
    }

    private var detail: some View {
        Group {
            switch section {
            case .dashboard:
                DashboardPage(model: model, health: health, stats: stats)
                    .frame(maxWidth: 1120)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .history:
                HStack(spacing: 0) {
                    HistoryList(store: history, searchFocusTick: model.searchFocusTick)
                        .frame(width: 276)
                    Divider()
                    HistoryReader(store: history, livePartial: model.livePartial, model: model)
                }
            case .models:
                ModelsPage(model: model)
            case .settings:
                SettingsPage(model: model, settings: settings)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.window)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(section.title)
    }

    private var serviceUp: Bool {
        model.endpoint != nil && health != nil
    }

    private var serviceDetail: String {
        if let health, let cpu = health.cpuPercent, let memory = health.memoryBytes {
            let service = Int(cpu.rounded())
            let app = appCPU.map { "Приложение \(Int($0.rounded()))%" } ?? "Приложение —"
            return "Сервис: \(service)% ядра · \(app) · ОЗУ \(formatBytes(memory))"
        }
        if let problem = model.serviceProblem {
            return problem
        }
        return " "
    }

    private func watchHistory() async {
        history.endpoint = model.endpoint
        await history.reload()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            history.endpoint = model.endpoint
            await history.reload()
        }
    }

    private func poll() async {
        while !Task.isCancelled {
            appCPU = AppCPU.sample()
            await model.prepareService()
            if let endpoint = model.endpoint {
                let api = endpoint.client()
                health = try? await api.health()
                stats = try? await api.stats(days: 7)
            } else {
                health = nil
                stats = nil
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}

private struct DashboardPage: View {
    @ObservedObject var model: CaptureModel
    var health: ServiceHealth?
    var stats: ServiceStats?

    var body: some View {
        VStack(alignment: .leading, spacing: SpaceToken.reader) {
            VStack(alignment: .leading, spacing: SpaceToken.tight) {
                Text("Дашборд")
                    .font(TypeToken.font(TypeToken.pageTitle, weight: .bold))
                    .foregroundStyle(ColorToken.text)
                    .accessibilityAddTraits(.isHeader)
                Text(todayCaption)
                    .font(TypeToken.font(TypeToken.body))
                    .foregroundStyle(ColorToken.secondary)
            }

            hero
            statRow

            HStack(alignment: .top, spacing: SpaceToken.sidebar) {
                chart
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                checks
                    .frame(width: 292)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, SpaceToken.dashboardPage)
        .padding(.top, SpaceToken.settingsPage)
        .padding(.bottom, SpaceToken.dashboardPage)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var hero: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: SpaceToken.tight) {
                HStack(spacing: SpaceToken.inline) {
                    statusMark
                    Text(statusTitle)
                        .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                        .foregroundStyle(ColorToken.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Статус записи")
                .accessibilityValue(statusTitle)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(clock(context.date))
                        .font(TypeToken.font(TypeToken.heroClock, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(ColorToken.text)
                        .accessibilityLabel("Длительность записи")
                        .accessibilityValue(clock(context.date))
                }
                Text(heroCaption)
                    .font(TypeToken.font(TypeToken.footnote))
                    .foregroundStyle(ColorToken.tertiary)
                    .lineLimit(failure == nil ? 2 : 3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .contain)
            Spacer(minLength: SpaceToken.section)
            HStack(spacing: SpaceToken.sheet) {
                meter
                Button {
                    model.overlay.setVisible(!model.overlay.isVisible)
                } label: {
                    Image(systemName: "captions.bubble")
                        .font(TypeToken.font(TypeToken.body, weight: .medium))
                        .foregroundStyle(ColorToken.text)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(model.overlay.isVisible ? "Скрыть субтитры" : "Показать субтитры")
                Button {
                    model.requestedSection = "settings"
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(TypeToken.font(TypeToken.body, weight: .medium))
                        .foregroundStyle(ColorToken.text)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Настройки")
                if model.offersInstall || model.isInstalling {
                    Button {
                        Task { await model.install() }
                    } label: {
                        Group {
                            if model.isInstalling {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Установить")
                            }
                        }
                        .font(TypeToken.font(TypeToken.body, weight: .medium))
                        .foregroundStyle(ColorToken.text)
                        .padding(.horizontal, SpaceToken.list)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(model.isInstalling)
                    .accessibilityLabel(model.isInstalling ? "Установка" : "Установить")
                }
                Button {
                    Task {
                        if model.canStop {
                            await model.recording.stop()
                        } else {
                            await model.recording.start()
                        }
                    }
                } label: {
                    Text(recording ? "Остановить" : "Начать")
                        .font(TypeToken.font(TypeToken.body, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, SpaceToken.list)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                        .background(recording ? ColorToken.stop : ColorToken.accent, in: RoundedRectangle(cornerRadius: RadiusToken.control))
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(model.phase == .stopping || (model.isBusy && !model.canStop))
                .accessibilityLabel(recording ? "Остановить запись" : "Начать запись")
            }
        }
        .padding(.horizontal, SpaceToken.hero)
        .padding(.vertical, SpaceToken.cardPad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Запись")
    }

    /// Запись — залитый круг, покой — кольцо: статус читается и без цвета.
    private var statusMark: some View {
        Group {
            if recording {
                Circle()
                    .fill(ColorToken.stop)
            } else {
                Circle()
                    .strokeBorder(ColorToken.tertiary, lineWidth: 1.5)
            }
        }
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
    }

    private var meter: some View {
        MeterView(levels: model.meter, active: model.isLive, style: .dashboard)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Уровень звука")
            .accessibilityValue(model.isLive ? "Идёт запись" : "Запись не идёт")
    }

    private var statRow: some View {
        HStack(spacing: SpaceToken.list) {
            StatTile(title: "Сегодня", value: HistoryFormat.duration(stats?.today.durationS ?? 0), caption: deltaCaption)
            StatTile(title: "Фраз", value: grouped(stats?.today.phrases ?? 0), caption: sessionsCaption(stats?.today.sessions ?? 0))
            StatTile(title: "Слов", value: grouped(stats?.today.words ?? 0), caption: rateCaption)
            StatTile(title: "Задержка", value: formatDelay(stats?.latencyMs.p50), caption: p95Caption)
        }
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: SpaceToken.sheet) {
            HStack {
                Text("Активность за 7 дней")
                    .font(TypeToken.font(TypeToken.headline, weight: .semibold))
                    .foregroundStyle(ColorToken.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("минут в день")
                    .font(TypeToken.font(TypeToken.caption))
                    .foregroundStyle(ColorToken.tertiary)
            }
            GeometryReader { geo in
                let days = chartDays
                let maxSeconds = max(days.map(\.seconds).max() ?? 0, 1)
                let barSpace = max(0, geo.size.height - 21)
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                        if index > 0 { Spacer(minLength: SpaceToken.sm) }
                        VStack(spacing: SpaceToken.chart) {
                            RoundedRectangle(cornerRadius: RadiusToken.chip)
                                .fill(day.isToday ? ColorToken.accent : ColorToken.bar)
                                .frame(width: 37, height: max(3, barSpace * Double(day.seconds) / Double(maxSeconds)))
                                .accessibilityHidden(true)
                            Text(weekday(day.id))
                                .font(TypeToken.font(TypeToken.caption, weight: day.isToday ? .bold : .regular))
                                .foregroundStyle(day.isToday ? ColorToken.text : ColorToken.tertiary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(weekday(day.id))
                        .accessibilityValue(HistoryFormat.duration(day.seconds))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .padding(.horizontal, SpaceToken.cardPad)
        .padding(.top, SpaceToken.cardPad)
        .padding(.bottom, SpaceToken.section)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Активность за 7 дней")
    }

    // Всегда семь дней до сегодня: без данных макет показывает подписи и нулевые столбики.
    private var chartDays: [ChartDay] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var seconds: [String: Int] = [:]
        for day in stats?.days ?? [] {
            seconds[day.date, default: 0] += day.durationS
        }
        let now = Date()
        return (0..<7).reversed().compactMap { offset in
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: now) else { return nil }
            let key = formatter.string(from: date)
            return ChartDay(id: key, seconds: seconds[key] ?? 0, isToday: offset == 0)
        }
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: SpaceToken.card) {
            Text("Проверки")
                .font(TypeToken.font(TypeToken.headline, weight: .semibold))
                .foregroundStyle(ColorToken.text)
                .padding(.bottom, SpaceToken.tight)
                .accessibilityAddTraits(.isHeader)
            CheckRow(ok: screenAllowed, title: "Разрешение на запись звука", value: screenAllowed ? "ОК" : "Нет")
            CheckRow(ok: health?.audio == true, title: "Звук приходит", value: soundValue)
            CheckRow(ok: health?.modelLoaded == true, title: "Модель загружена", value: health?.modelId ?? "нет")
            CheckRow(ok: (health?.diskFreeBytes ?? 0) >= Self.minFreeDiskBytes, title: "Место на диске", value: health.map { formatBytes($0.diskFreeBytes) } ?? "—")
            Spacer(minLength: 0)
        }
        .padding(SpaceToken.cardPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Проверки")
    }

    /// Десятичные байты, как в `formatBytes`: порог совпадает с подписью «500 МБ».
    private static let minFreeDiskBytes = 500_000_000

    private var recording: Bool { model.isRecording }

    private var failure: String? {
        if case .failed(let message, _) = model.phase { return message }
        return nil
    }

    private var statusTitle: String {
        switch model.phase {
        case .live: "Идёт запись"
        case .startingLive: "Запуск"
        case .restarting: "Перезапуск"
        case .stopping: "Остановка"
        case .installing: "Установка"
        case .failed: "Ошибка"
        default: "Остановлено"
        }
    }

    private var heroCaption: String {
        if let failure { return failure }
        if case .installing(let progress) = model.phase {
            return progress.detail.isEmpty ? progress.title : "\(progress.title) · \(progress.detail)"
        }
        let id = health?.modelId ?? model.selectedID
        let known = model.models.first { $0.id == id }
        let modelName = id.isEmpty ? "модель не выбрана" : (known?.displayName ?? ModelInfo.title(id: id))
        return "Системный звук · \(modelName) · задержка \(formatDelay(stats?.latencyMs.p50))"
    }

    private var deltaCaption: String {
        let delta = ((stats?.today.durationS ?? 0) - (stats?.yesterday.durationS ?? 0)) / 60
        if delta == 0 { return "как вчера" }
        let minutes = HistoryFormat.minuteCount(abs(delta))
        if delta > 0 { return "+\(minutes) ко вчера" }
        return "−\(minutes) ко вчера"
    }

    private var rateCaption: String {
        let seconds = stats?.today.durationS ?? 0
        guard seconds > 0 else { return "—" }
        return "≈ \(HistoryFormat.speechRate(words: stats?.today.words ?? 0, durationS: seconds))"
    }

    private var p95Caption: String {
        guard let p95 = stats?.latencyMs.p95 else { return "p95 · —" }
        return "p95 · \(formatDelay(p95))"
    }

    private var soundValue: String {
        guard health?.audio == true, let level = health?.levelDb else { return "нет" }
        return "−\(abs(Int(level.rounded()))) дБ"
    }

    private var screenAllowed: Bool {
        CGPreflightScreenCaptureAccess()
    }

    private var todayCaption: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM"
        return "Сегодня, \(formatter.string(from: Date()))"
    }

    private func clock(_ now: Date) -> String {
        guard recording, let started = model.recordingStarted else { return "—" }
        let total = max(0, Int(now.timeIntervalSince(started)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private func weekday(_ iso: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: iso) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "EE"
        let raw = formatter.string(from: date).replacingOccurrences(of: ".", with: "")
        guard let first = raw.first else { return raw }
        return first.uppercased() + raw.dropFirst()
    }
}

private struct ChartDay: Identifiable {
    var id: String
    var seconds: Int
    var isToday: Bool
}

private struct StatTile: View {
    var title: String
    var value: String
    var caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: SpaceToken.xs) {
            Text(title)
                .font(TypeToken.font(TypeToken.caption, weight: .medium))
                .foregroundStyle(ColorToken.tertiary)
            Text(value)
                .font(TypeToken.font(TypeToken.statValue, weight: .bold))
                .foregroundStyle(ColorToken.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(caption)
                .font(TypeToken.font(TypeToken.caption))
                .foregroundStyle(ColorToken.secondary)
                .lineLimit(1)
        }
        .padding(SpaceToken.sidebar)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue("\(value), \(caption)")
    }
}

private struct CheckRow: View {
    var ok: Bool
    var title: String
    var value: String

    var body: some View {
        HStack(spacing: SpaceToken.inline) {
            Image(systemName: ok ? "checkmark" : "xmark")
                .font(TypeToken.font(TypeToken.caption, weight: .bold))
                .foregroundStyle(ok ? ColorToken.ok : ColorToken.stop)
                .frame(width: 14, height: 16)
                .accessibilityHidden(true)
            Text(title)
                .font(TypeToken.font(TypeToken.footnoteLoose))
                .foregroundStyle(ColorToken.text)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: SpaceToken.inline)
            Text(value)
                .font(TypeToken.font(TypeToken.captionLoose))
                .foregroundStyle(ok ? ColorToken.secondary : ColorToken.stop)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(ok ? "ОК, \(value)" : "Ошибка, \(value)")
    }
}

private func formatDelay(_ ms: Int?) -> String {
    guard let ms else { return "—" }
    let text = String(format: "%.1f", Double(ms) / 1000).replacingOccurrences(of: ".", with: ",")
    return "\(text) с"
}

private func formatBytes(_ bytes: Int) -> String {
    let gb = Double(bytes) / 1_000_000_000
    if gb >= 10 {
        return "\(Int(gb.rounded())) ГБ"
    }
    if gb >= 1 {
        let text = String(format: "%.1f", gb).replacingOccurrences(of: ".", with: ",")
        return "\(text) ГБ"
    }
    return "\(Int((Double(bytes) / 1_000_000).rounded())) МБ"
}

private func grouped(_ value: Int) -> String {
    value.formatted(.number.locale(Locale(identifier: "ru_RU")))
}

private func sessionsCaption(_ count: Int) -> String {
    HistoryFormat.forSessions(count)
}

/// Доля одного ядра у этого процесса: user+system между опросами, как Activity Monitor и /debug/threads.
@MainActor
private enum AppCPU {
    private static var mark: (time: TimeInterval, seconds: Double)?

    static func sample() -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = cpuSeconds()
        defer { mark = (now, seconds) }
        guard let mark else { return nil }
        let elapsed = now - mark.time
        guard elapsed >= 0.4 else { return nil }
        return max(0, (seconds - mark.seconds) / elapsed * 100)
    }

    private static func cpuSeconds() -> Double {
        var info = task_thread_times_info_data_t()
        // Макрос TASK_THREAD_TIMES_INFO_COUNT в Swift недоступен: это число natural_t в структуре.
        var count = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return mark?.seconds ?? 0 }
        return ticks(info.user_time) + ticks(info.system_time)
    }

    private static func ticks(_ value: time_value_t) -> Double {
        Double(value.seconds) + Double(value.microseconds) / 1_000_000
    }
}
