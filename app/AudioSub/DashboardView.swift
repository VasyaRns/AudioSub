import AppKit
import CoreGraphics
import SwiftUI

enum Palette {
    static let window = Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1F / 255)
    static let sidebar = Color(red: 0x24 / 255, green: 0x24 / 255, blue: 0x28 / 255)
    static let card = Color(red: 0x2A / 255, green: 0x2A / 255, blue: 0x2F / 255)
    static let field = Color(red: 0x35 / 255, green: 0x35 / 255, blue: 0x3B / 255)
    static let selected = Color(red: 0x3A / 255, green: 0x3A / 255, blue: 0x41 / 255)
    static let text = Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF5 / 255)
    static let secondary = Color(red: 0xA1 / 255, green: 0xA1 / 255, blue: 0xAA / 255)
    static let tertiary = Color(red: 0x71 / 255, green: 0x71 / 255, blue: 0x7A / 255)
    static let accent = Color(red: 0x0A / 255, green: 0x84 / 255, blue: 1)
    static let bar = Color(red: 0x2B / 255, green: 0x5C / 255, blue: 0x9E / 255)
    static let ok = Color(red: 0x30 / 255, green: 0xD1 / 255, blue: 0x58 / 255)
    static let stop = Color(red: 1, green: 0x45 / 255, blue: 0x3A / 255)
    static let border = Color(red: 0x3C / 255, green: 0x3C / 255, blue: 0x43 / 255)
}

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
    @StateObject private var history = HistoryStore()
    @State private var section = AppSection.dashboard
    @State private var health: ServiceHealth?
    @State private var stats: ServiceStats?

    // NavigationSplitView на macOS умеет прятать сайдбар, а макет требует его всегда.
    // Поэтому обычный HStack: сайдбар фиксированной ширины плюс содержимое раздела.
    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 200)
            detail
        }
        .frame(minWidth: 960, minHeight: 560)
        // Заголовок окна скрыт, светофор окна лежит поверх сайдбара, как в макете.
        .ignoresSafeArea()
        .toolbar(.hidden, for: .windowToolbar)
        .background(WindowChrome())
        .tint(Palette.accent)
        .preferredColorScheme(.dark)
        .task { await poll() }
        .task(id: model.endpoint) { await watchHistory() }
        .onAppear { applyRequestedSection(model.requestedSection) }
        .onChange(of: model.requestedSection) { _, value in
            applyRequestedSection(value)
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
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                Text("Субтитры")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.text)
            }
            .padding(.horizontal, 10)
            .padding(.top, 48)
            .padding(.bottom, 18)

            ForEach(AppSection.allCases) { item in
                let selected = section == item
                Button {
                    section = item
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(selected ? Palette.accent : Palette.secondary)
                            .frame(width: 16, height: 16)
                        Text(item.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Palette.text : Palette.text.opacity(0.82))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(selected ? Palette.selected : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
            serviceCard
        }
        .padding(.horizontal, 15)
        .padding(.bottom, 16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Palette.sidebar)
    }

    private var serviceCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(serviceUp ? Palette.ok : Palette.stop)
                    .frame(width: 8, height: 8)
                Text(serviceUp ? "Сервис работает" : (model.endpoint == nil && model.serviceProblem == nil ? "Сервис запускается" : "Сервис недоступен"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
            }
            Text(serviceDetail)
                .font(.system(size: 11))
                .foregroundStyle(Palette.tertiary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
    }

    private var detail: some View {
        Group {
            switch section {
            case .dashboard:
                DashboardPage(model: model, health: health, stats: stats)
            case .history:
                HStack(spacing: 0) {
                    HistoryList(store: history)
                        .frame(width: 276)
                    Divider()
                    HistoryReader(store: history)
                }
            case .models:
                ModelsPage(model: model)
            case .settings:
                SettingsPage(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.window)
    }

    private var serviceUp: Bool {
        model.endpoint != nil && health != nil
    }

    private var serviceDetail: String {
        if let health, let cpu = health.cpuPercent, let memory = health.memoryBytes {
            return "CPU \(Int(cpu.rounded()))% · ОЗУ \(formatBytes(memory))"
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
            await model.prepareService()
            if let endpoint = model.endpoint {
                let api = ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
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

/// Окно дашборда. `close()` для SwiftUI — это конец последней сцены, и приложение завершается.
/// Поэтому красная кнопка и ⌘W только прячут окно. Выход из процесса — пункт «Выйти» у иконки меню-бара.
enum DashboardWindow {
    static func showExisting() -> Bool {
        guard let window = WindowChrome.tracked.allObjects.first else { return false }
        window.makeKeyAndOrderFront(nil)
        WindowChrome.install(on: window)
        NSApp.activate()
        return true
    }
}

/// Скрытый заголовок кладёт содержимое поверх светофора, из-за этого кнопки есть, но их не видно.
private struct WindowChrome: NSViewRepresentable {
    static let tracked = NSHashTable<NSWindow>.weakObjects()

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { WindowChrome.install(on: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { WindowChrome.install(on: nsView.window) }
    }

    private static var monitor: Any?
    private static var proxyKey = 0

    static func install(on window: NSWindow?) {
        guard let window else { return }
        window.styleMask.insert([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        tracked.add(window)
        hideOnClose(window)
        raiseButtons(of: window)
        wire(window.standardWindowButton(.closeButton), #selector(DashboardClose.hide(_:)), DashboardClose.shared)
        wire(window.standardWindowButton(.miniaturizeButton), #selector(NSWindow.miniaturize(_:)), window)
        wire(window.standardWindowButton(.zoomButton), #selector(NSWindow.zoom(_:)), window)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
            guard let host = event.window, tracked.contains(host) else { return event }
            if event.type == .keyDown,
               event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers == "w" {
                host.orderOut(nil)
                return nil
            }
            let point = event.locationInWindow
            if let button = host.standardWindowButton(.closeButton), hit(button, point) {
                host.orderOut(nil)
                return nil
            }
            if let button = host.standardWindowButton(.miniaturizeButton), hit(button, point) {
                host.miniaturize(nil)
                return nil
            }
            if let button = host.standardWindowButton(.zoomButton), hit(button, point) {
                host.zoom(nil)
                return nil
            }
            return event
        }
    }

    /// Делегат SwiftUI остаётся следующим в цепочке: нам нужен только запрет настоящего `close()`.
    private static func hideOnClose(_ window: NSWindow) {
        if let proxy = objc_getAssociatedObject(window, &proxyKey) as? DashboardCloseProxy {
            if window.delegate !== proxy {
                proxy.next = window.delegate
                window.delegate = proxy
            }
            return
        }
        let proxy = DashboardCloseProxy()
        proxy.next = window.delegate
        objc_setAssociatedObject(window, &proxyKey, proxy, .OBJC_ASSOCIATION_RETAIN)
        window.delegate = proxy
    }

    /// Кнопки остаются системными, но их контейнер поднимается над непрозрачным сайдбаром.
    private static func raiseButtons(of window: NSWindow) {
        guard let buttons = window.standardWindowButton(.closeButton)?.superview,
              let frameView = window.contentView?.superview else { return }
        let height = frameView.bounds.height
        guard height > 40 else { return }
        let current = buttons.convert(buttons.bounds, to: frameView)
        let visible = current.width > 20 && current.minY > height - 40 && current.maxY <= height + 2
        let frame = visible
            ? current
            : NSRect(x: 12, y: height - 26, width: max(current.width, 58), height: max(current.height, 16))
        if buttons.superview !== frameView {
            buttons.removeFromSuperview()
            frameView.addSubview(buttons)
        }
        frameView.addSubview(buttons, positioned: .above, relativeTo: nil)
        buttons.frame = frame
        buttons.isHidden = false
        buttons.alphaValue = 1
    }

    private static func wire(_ button: NSButton?, _ action: Selector, _ target: AnyObject?) {
        guard let button else { return }
        button.isHidden = false
        button.isEnabled = true
        button.alphaValue = 1
        button.target = target
        button.action = action
    }

    private static func hit(_ button: NSButton, _ point: NSPoint) -> Bool {
        button.convert(button.bounds, to: nil).insetBy(dx: -4, dy: -4).contains(point)
    }
}

private final class DashboardClose: NSObject {
    static let shared = DashboardClose()

    @objc func hide(_ sender: Any?) {
        let window = (sender as? NSView)?.window ?? NSApp.keyWindow
        window?.orderOut(nil)
    }
}

private final class DashboardCloseProxy: NSObject, NSWindowDelegate {
    weak var next: NSWindowDelegate?

    func windowShouldClose(_ window: NSWindow) -> Bool {
        window.orderOut(nil)
        return false
    }

    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(windowShouldClose(_:)) { return true }
        return next?.responds(to: selector) ?? super.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if next?.responds(to: selector) == true { return next }
        return super.forwardingTarget(for: selector)
    }
}

private struct DashboardPage: View {
    @ObservedObject var model: CaptureModel
    var health: ServiceHealth?
    var stats: ServiceStats?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Дашборд")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(Palette.text)
                Text(todayCaption)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.secondary)
            }

            hero
            statRow

            HStack(alignment: .top, spacing: 15) {
                chart
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                checks
                    .frame(width: 292)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 30)
        .padding(.top, 28)
        .padding(.bottom, 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var hero: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(recording ? Palette.stop : Palette.tertiary)
                        .frame(width: 7, height: 7)
                    Text(statusTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.secondary)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(clock(context.date))
                        .font(.system(size: 40, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(Palette.text)
                }
                Text(heroCaption)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 16)
            HStack(spacing: 20) {
                meter
                Button {
                    Task {
                        if model.canStop {
                            await model.stop()
                        } else {
                            await model.start()
                        }
                    }
                } label: {
                    Text(recording ? "Остановить" : "Начать")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(recording ? Palette.stop : Palette.accent, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(model.phase == .stopping || (model.isBusy && !model.canStop))
            }
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
    }

    private var meter: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(model.meter.enumerated()), id: \.offset) { _, value in
                RoundedRectangle(cornerRadius: 2)
                    .fill(model.isLive ? Palette.accent : Palette.selected)
                    .frame(width: 3, height: model.isLive ? max(4, value * 24) : 2)
            }
        }
        .frame(width: 108, height: 24)
    }

    private var statRow: some View {
        HStack(spacing: 14) {
            StatTile(title: "Сегодня", value: formatDuration(stats?.today.durationS ?? 0), caption: deltaCaption)
            StatTile(title: "Фраз", value: grouped(stats?.today.phrases ?? 0), caption: sessionsCaption(stats?.today.sessions ?? 0))
            StatTile(title: "Слов", value: grouped(stats?.today.words ?? 0), caption: rateCaption)
            StatTile(title: "Задержка", value: formatDelay(stats?.latencyMs.p50), caption: p95Caption)
        }
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("Активность за 7 дней")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.text)
                Spacer()
                Text("минут в день")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.tertiary)
            }
            GeometryReader { geo in
                let days = chartDays
                let maxSeconds = max(days.map(\.seconds).max() ?? 0, 1)
                let barSpace = max(0, geo.size.height - 21)
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                        if index > 0 { Spacer(minLength: 4) }
                        VStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(day.isToday ? Palette.accent : Palette.bar)
                                .frame(width: 37, height: max(3, barSpace * Double(day.seconds) / Double(maxSeconds)))
                            Text(weekday(day.id))
                                .font(.system(size: 11, weight: day.isToday ? .bold : .regular))
                                .foregroundStyle(day.isToday ? Palette.text : Palette.tertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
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
        VStack(alignment: .leading, spacing: 12) {
            Text("Проверки")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.text)
                .padding(.bottom, 2)
            CheckRow(ok: screenAllowed, title: "Разрешение на запись звука", value: screenAllowed ? "ОК" : "Нет")
            CheckRow(ok: health?.audio == true, title: "Звук приходит", value: soundValue)
            CheckRow(ok: health?.modelLoaded == true, title: "Модель загружена", value: health?.modelId ?? "нет")
            CheckRow(ok: health != nil, title: "Место на диске", value: health.map { formatBytes($0.diskFreeBytes) } ?? "—")
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
    }

    private var recording: Bool { model.isRecording }

    private var statusTitle: String {
        switch model.phase {
        case .live: "Идёт запись"
        case .startingLive: "Запуск"
        case .restarting: "Перезапуск"
        case .stopping: "Остановка"
        default: "Остановлено"
        }
    }

    private var heroCaption: String {
        let id = health?.modelId ?? model.selectedID
        let known = model.models.first { $0.id == id }
        let modelName = id.isEmpty ? "модель не выбрана" : (known?.displayName ?? ModelInfo.title(id: id))
        return "Системный звук · \(modelName) · задержка \(formatDelay(stats?.latencyMs.p50))"
    }

    private var deltaCaption: String {
        let delta = ((stats?.today.durationS ?? 0) - (stats?.yesterday.durationS ?? 0)) / 60
        if delta == 0 { return "как вчера" }
        if delta > 0 { return "+\(delta) мин ко вчера" }
        return "−\(abs(delta)) мин ко вчера"
    }

    private var rateCaption: String {
        let seconds = stats?.today.durationS ?? 0
        guard seconds > 0 else { return "—" }
        let rate = Int((Double(stats?.today.words ?? 0) / (Double(seconds) / 60)).rounded())
        return "≈ \(rate) слов/мин"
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
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.tertiary)
            Text(value)
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CheckRow: View {
    var ok: Bool
    var title: String
    var value: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark" : "xmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(ok ? Palette.ok : Palette.stop)
                .frame(width: 14, height: 16)
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11.5))
                .foregroundStyle(ok ? Palette.secondary : Palette.stop)
                .lineLimit(1)
        }
    }
}

private func formatDuration(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) с" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes) м" }
    let hours = minutes / 60
    let rest = minutes % 60
    if rest == 0 { return "\(hours) ч" }
    return "\(hours) ч \(rest) м"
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
    let mod10 = count % 10
    let mod100 = count % 100
    let word: String
    if (11...14).contains(mod100) {
        word = "сессий"
    } else if mod10 == 1 {
        word = "сессию"
    } else if (2...4).contains(mod10) {
        word = "сессии"
    } else {
        word = "сессий"
    }
    return "за \(count) \(word)"
}
