import AppKit
import SwiftUI

enum SettingsKey {
    static let serviceDirectory = "serviceDirectory"
    static let offline = "offlineOnly"
}

enum ModelStatus: Equatable {
    case unknown
    case ready
    case failed(String)
}

@MainActor
final class CaptureModel: ObservableObject {
    @Published private(set) var phase: Phase = .idle {
        didSet {
            if restartAfterStop { restartServiceIfIdle() }
        }
    }
    @Published private(set) var modelStatus: ModelStatus = .unknown
    @Published private(set) var models: [ModelInfo] = []
    @Published var selectedID = ""
    @Published private(set) var isImporting = false
    /// Сколько секунд звука выброшено за сессию, потому что сервис не успевал.
    @Published var droppedSeconds: TimeInterval = 0
    /// Нет Python сервиса или VAD в установке приложения.
    @Published private(set) var needsInstall = false
    /// «python|id» модели, которая уже загрузилась хотя бы раз.
    private var loadedModel: String?

    let process: ServiceProcessManager
    let settings: AppSettings
    /// Координатор ставит корень сразу после `init`, до любых колбэков.
    private(set) var recording: RecordingCoordinator!
    lazy var subtitlePanel = SubtitlePanel()
    var socket: SubtitleSocket?
    let relay = AudioRelay()
    /// Номер текущего подключения к сервису. Колбэки старого сервиса после перезапуска или остановки сравнивают его и молчат.
    var connection = 0
    /// Время перезапусков за последнюю минуту.
    var restarts: [Date] = []
    /// Последняя распознанная фраза этой сессии. Панель показывает её в карточке «Сейчас».
    @Published var liveLine = ""
    /// Ещё не закрытая гипотеза. История рисует её серым, в файл она не попадает.
    @Published var livePartial = ""
    /// Финал уже в базе: история перечитывает сессию, не дожидаясь опроса раз в 2 с.
    @Published private(set) var savedPhraseTick = 0
    /// Последняя завершённая сессия для карточки панели в покое.
    @Published private(set) var lastSession: ServiceSession?
    /// Панель просит открыть окно на этом разделе. Окно применяет значение и сбрасывает его.
    @Published var requestedSection: String?
    /// HTTP живого сервиса. Процесс не гасится между сессиями: дашборд ходит сюда и в простое.
    @Published var endpoint: ServiceEndpoint?
    @Published private(set) var serviceProblem: String?
    @Published var recordingStarted: Date?
    @Published var meter = Array(repeating: CGFloat(0.15), count: 20)
    var levels = Array(repeating: CGFloat(0.15), count: 20)
    private var lastMeterUpdate = Date.distantPast
    private var lastServiceAttempt = Date.distantPast
    /// Без этого после сна дисплея macOS перестаёт отдавать системный звук.
    var noSleep: NSObjectProtocol?
    /// Ошибка, пришедшая, пока субтитры запускались или останавливались.
    private var liveFailure: String?
    private var startCancelled = false
    /// Ответ `refresh()` применяется, только если после него не начался другой запрос состояния модели.
    private var statusRequest = 0
    /// Перезапуск сервиса попросили во время записи: он выполнится, когда фаза выйдет из записи.
    private var restartAfterStop = false
    /// Идущая проверка с загрузкой весов. Не отменяется вместе с окном: её же ждут панель и повторное открытие.
    private var modelLoad: (key: String, task: Task<Void, Error>)?

    var isBusy: Bool {
        if isImporting { return true }
        switch phase {
        case .installing, .startingLive, .live, .restarting, .stopping:
            return true
        default:
            return false
        }
    }

    /// Запись, запуск, перезапуск и дописывание хвоста для шапки и кнопки панели.
    var isRecording: Bool {
        switch phase {
        case .startingLive, .live, .restarting, .stopping:
            return true
        default:
            return false
        }
    }

    var isLive: Bool { phase == .live }

    var canStop: Bool {
        switch phase {
        case .live, .startingLive, .restarting:
            return true
        default:
            return false
        }
    }

    var symbolName: String {
        if case .restarting = phase { return "arrow.triangle.2.circlepath" }
        if isLive { return "captions.bubble" }
        return "waveform"
    }

    init(process: ServiceProcessManager, settings: AppSettings) {
        self.process = process
        self.settings = settings
    }

    /// Связывает процесс с фасадом. Вызывает только корень, синхронно, до показа окон.
    func attach(_ recording: RecordingCoordinator) {
        self.recording = recording
        process.onProcessExit = { @Sendable [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.recording.noteProcessExit(message, connection: self.connection)
            }
        }
        process.onEndpointChange = { [weak self] endpoint in
            guard let self else { return }
            self.endpoint = endpoint
            if endpoint != nil {
                self.serviceProblem = nil
            }
        }
        relay.onLevel = { @Sendable [weak self] peak in
            Task { @MainActor in self?.noteLevel(peak) }
        }
        settings.endpoint = { [weak self] in self?.endpoint }
        settings.onChange = { [weak self] in self?.applyOverlay() }
        settings.onOfflineSaved = { [weak self] in self?.restartServiceIfIdle() }
        GlobalHotKey.shared.handler = { [weak self] in
            Task { await self?.recording.toggleFromHotKey() }
        }
        settings.loadFromDisk()
        StatusBarQuitMenu.shared.watch(self)
        recording.startBuildWatch()
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: SettingsKey.serviceDirectory) == nil else { return }
        let root = ProcessInfo.processInfo.environment["AUDIOSUB_ROOT"] ?? ""
        guard !root.isEmpty else { return }
        defaults.set(root, forKey: SettingsKey.serviceDirectory)
    }

    func refresh() async {
        statusRequest += 1
        let request = statusRequest
        let service = serviceLocation()
        needsInstall = !Installation.standard.isServiceInstalled
            || !FileManager.default.fileExists(atPath: Installation.standard.vad.path)
        guard FileManager.default.isExecutableFile(atPath: service.python.path) else {
            models = []
            selectedID = ""
            modelStatus = .failed(service.missingHint)
            return
        }
        do {
            let list = try await ServiceRunner.list(service: service)
            guard request == statusRequest else { return }
            models = list.models
            selectedID = list.active
        } catch {
            guard request == statusRequest else { return }
            models = []
            selectedID = ""
            modelStatus = .failed(error.localizedDescription)
            return
        }
        guard !selectedID.isEmpty else {
            modelStatus = .unknown
            return
        }
        do {
            try await verify(selectedID, service: service)
            guard request == statusRequest else { return }
            modelStatus = .ready
            lastServiceAttempt = .distantPast
        } catch {
            guard request == statusRequest else { return }
            modelStatus = .failed(error.localizedDescription)
        }
    }

    /// Наличие файлов ещё не значит, что модель грузится: битые веса падают только при загрузке.
    /// Загрузка — секунда и сотни мегабайт, поэтому один раз на модель, дальше хватает проверки файлов.
    private func verify(_ id: String, service: ServiceLocation) async throws {
        let key = "\(service.python.path)|\(id)"
        while let load = modelLoad, load.key != key {
            _ = try? await load.task.value
        }
        if let load = modelLoad {
            try await load.task.value
            return
        }
        guard loadedModel != key else {
            do {
                try await ServiceRunner.check(service: service)
            } catch {
                if loadedModel == key {
                    loadedModel = nil
                }
                throw error
            }
            return
        }
        let task = Task { @MainActor in
            defer { self.modelLoad = nil }
            try await ServiceRunner.check(load: true, service: service)
            self.loadedModel = key
        }
        modelLoad = (key, task)
        try await task.value
    }

    /// Встроенную модель «Установить» перекачивает по SHA256; для своей модели кнопка не поможет.
    var canRepairModel: Bool {
        if case .failed = modelStatus, selectedID == Pinned.modelID {
            return true
        }
        return false
    }

    /// Кнопка «Установить» видна только при ошибке, которую чинит установщик: макет в покое её не показывает.
    var offersInstall: Bool {
        guard case .failed(let message, _) = phase else { return false }
        return needsInstall || canRepairModel || message.contains("«Установить»")
    }

    var isInstalling: Bool {
        if case .installing = phase { return true }
        return false
    }

    func activate(_ id: String) async {
        guard !id.isEmpty else { return }
        let service = serviceLocation()
        let previousModels = models
        let previousID = selectedID
        statusRequest += 1
        selectedID = id
        // Список на экране смотрит `ModelInfo.active`, а не `selectedID`. Без этого чек ждёт следующий `refresh`.
        models = models.map { item in
            var next = item
            next.active = item.id == id
            return next
        }
        do {
            try await ServiceRunner.use(id: id, service: service)
        } catch {
            models = previousModels
            selectedID = previousID
            modelStatus = .failed(error.localizedDescription)
            return
        }
        do {
            try await verify(id, service: service)
            modelStatus = .ready
            if !isLive {
                process.stop()
                lastServiceAttempt = .distantPast
                do {
                    _ = try await ensureService()
                    serviceProblem = nil
                } catch {
                    serviceProblem = error.localizedDescription
                }
            }
        } catch {
            modelStatus = .failed(error.localizedDescription)
        }
    }

    func recordingSnapshot() -> RecordingSnapshot {
        RecordingSnapshot(
            phase: phase,
            startCancelled: startCancelled,
            liveFailure: liveFailure,
            restartAfterStop: restartAfterStop,
            isImporting: isImporting)
    }

    /// Флаги пишутся до фазы: `didSet` видит `restartAfterStop` уже обновлённым.
    /// Повторная запись той же фазы не зовёт `didSet`, иначе отложенный перезапуск зациклится.
    func applyRecording(_ step: RecordingStep) {
        startCancelled = step.snapshot.startCancelled
        liveFailure = step.snapshot.liveFailure
        restartAfterStop = step.snapshot.restartAfterStop
        if phase != step.snapshot.phase {
            phase = step.snapshot.phase
        }
    }

    @discardableResult
    func stepRecording(_ event: RecordingEvent) -> RecordingStep {
        let step = recordingTransition(recordingSnapshot(), event)
        applyRecording(step)
        return step
    }

    func openFolder() {
        let folder = SubtitlesFolder.url
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            stepRecording(.failFolder(message: "Не удалось создать \(folder.path): \(error.localizedDescription)"))
            return
        }
        NSWorkspace.shared.open(folder)
    }

    func received(_ subtitle: Subtitle) {
        if subtitle.partial {
            livePartial = subtitle.text
            if !subtitle.text.isEmpty {
                liveLine = subtitle.text
            }
            subtitlePanel.showPartial(subtitle.text)
            return
        }
        livePartial = ""
        if !subtitle.text.isEmpty {
            liveLine = subtitle.text
            savedPhraseTick += 1
        }
        subtitlePanel.append(subtitle.text)
    }

    /// Первая запись списка — самая новая: сервис сортирует по `started_at DESC`.
    func refreshLastSession() async {
        await prepareService()
        guard let endpoint else { return }
        let api = ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
        if let sessions = try? await api.sessions(from: nil, to: nil) {
            lastSession = sessions.first
        }
    }

    /// Раз в две секунды сверяет `build` из /health с `build_id.py` на диске. Чужой процесс перезапускается.
    func watchServiceBuild() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            guard let endpoint else { continue }
            let api = ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
            guard let health = try? await api.health() else { continue }
            await adoptBuild(health.build)
        }
    }

    private func adoptBuild(_ reported: String?) async {
        guard let reason = process.noteBuild(reported: reported, service: serviceLocation()) else { return }
        switch phase {
        case .live:
            await recording.restartService(after: reason)
        case .startingLive, .restarting, .stopping, .installing:
            break
        default:
            restartServiceIfIdle()
            await prepareService()
        }
    }

    /// Поднимает `serve`, если его ещё нет. Повторный вызов во время загрузки ждёт тот же запуск.
    func prepareService() async {
        if process.isServing { return }
        if serviceProblem != nil, Date().timeIntervalSince(lastServiceAttempt) < 15 { return }
        lastServiceAttempt = Date()
        do {
            let endpoint = try await ensureService()
            await settings.pull(from: endpoint)
            serviceProblem = nil
        } catch {
            serviceProblem = error.localizedDescription
        }
    }

    func ensureService() async throws -> ServiceEndpoint {
        try await process.ensure(
            service: serviceLocation(),
            modelStatus: modelStatus,
            offline: settings.value.offline)
    }

    private func noteLevel(_ peak: Float) {
        guard isLive else { return }
        levels.removeFirst()
        levels.append(CGFloat(min(1, peak)))
        let now = Date()
        guard now.timeIntervalSince(lastMeterUpdate) > 0.05 else { return }
        lastMeterUpdate = now
        meter = levels
    }

    func applyOverlay() {
        let value = settings.value
        subtitlePanel.apply(
            fontSize: value.subtitleFontSize,
            opacity: value.subtitleOpacity,
            lines: value.subtitleLines,
            widthPercent: value.subtitleWidth,
            fit: value.subtitleFit)
    }

    func openSettings() {
        NSWorkspace.shared.open(CapturePermission.settingsURL)
    }

    /// Скачивает и ставит всё нужное, затем регистрирует модель. Повторный запуск докачивает только недостающее.
    func install() async {
        guard !isBusy else { return }
        guard let bundled = Bundle.main.url(forResource: "service", withExtension: nil) else {
            stepRecording(.failInstall(message: "В приложении нет исходников сервиса: пересоберите его."))
            return
        }
        let installation = Installation.standard
        stepRecording(.beginInstall(InstallProgress(title: "Готовлю установку")))
        do {
            try await Installer.install(into: installation, bundledService: bundled) { [weak self] progress in
                Task { @MainActor in
                    self?.stepRecording(.updateInstall(progress))
                }
            }
            stepRecording(.updateInstall(InstallProgress(title: "Проверяю модель")))
            try await ServiceRunner.add(
                directory: installation.model,
                model: Pinned.modelID,
                quantization: Pinned.quantization,
                service: .installed(installation))
            stepRecording(.finishInstall)
            await refresh()
        } catch {
            stepRecording(.failInstall(message: error.localizedDescription))
            await refresh()
        }
    }

    /// Офлайн-флаг читается при следующем `serve`. Во время записи процесс не трогаем: гасим его после остановки.
    func restartServiceIfIdle() {
        let step = stepRecording(.deferServiceRestart)
        guard case .recycleService = step.effect else { return }
        process.stop()
    }

    func importModel(at url: URL) async throws {
        isImporting = true
        defer { isImporting = false }
        try await ServiceRunner.importModel(directory: url, service: serviceLocation())
        await refresh()
        restartServiceIfIdle()
    }

    /// Папка `service` из настроек или `AUDIOSUB_ROOT` — для разработки; без неё работает установка.

    func serviceLocation() -> ServiceLocation {
        let path = defaultsString(SettingsKey.serviceDirectory)
        guard !path.isEmpty else { return .installed(.standard) }
        return .development(URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
    }

    private func defaultsString(_ key: String) -> String {
        UserDefaults.standard.string(forKey: key) ?? ""
    }
}

/// Правый клик по иконке меню-бара. Левый клик по-прежнему открывает панель SwiftUI.
/// Свой status item не заводим: иконка уже создана `MenuBarExtra`, второй значок в строке был бы лишним.
@MainActor
final class StatusBarQuitMenu: NSObject {
    static let shared = StatusBarQuitMenu()

    private var model: CaptureModel?
    /// Делегат панели, который поставил SwiftUI. Держим сильно: у status item ссылка слабая, и после подмены его может освободить.
    private var wrapped: AnyObject?
    private var item: NSStatusItem?
    private var legacyTarget: AnyObject?
    private var legacyAction: Selector?
    private var showingMenu = false
    private var menuScheduled = false
    private var watcher: Task<Void, Never>?
    private var rightClickMonitor: Any?

    func watch(_ model: CaptureModel) {
        self.model = model
        guard watcher == nil else { return }
        watcher = Task { @MainActor in
            while !Task.isCancelled {
                self.attach()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// SwiftUI пересоздаёт status item, когда меняется иконка (запись, простой). Поэтому подмена делегата повторяется.
    private func attach() {
        guard let item = Self.statusItem() else { return }
        self.item = item
        installRightClickMonitor()
        if #available(macOS 27, *) {
            wrapExpandedInterface(of: item)
        } else {
            wrapLegacyClick(of: item)
        }
    }

    /// `NSStatusBarWindow.statusItem` не входит в публичный AppKit. Это тот же приём, которым панель меню-бара находят без второй иконки.
    private static func statusItem() -> NSStatusItem? {
        for window in NSApp.windows where window.className.contains("NSStatusBarWindow") {
            guard let item = window.value(forKey: "statusItem") as? NSStatusItem else { continue }
            if item.className.contains("Replicant") { continue }
            return item
        }
        return nil
    }

    @available(macOS 27, *)
    private func wrapExpandedInterface(of item: NSStatusItem) {
        guard let delegate = item.expandedInterfaceDelegate else { return }
        if delegate === self { return }
        wrapped = delegate
        item.expandedInterfaceDelegate = self
    }

    private func wrapLegacyClick(of item: NSStatusItem) {
        guard let button = item.button, button.target !== self else { return }
        legacyTarget = button.target
        legacyAction = button.action
        button.target = self
        button.action = #selector(legacyClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func legacyClick(_ sender: NSStatusBarButton) {
        if Self.isSecondaryClick {
            scheduleMenu()
            return
        }
        guard let legacyTarget, let legacyAction else { return }
        _ = legacyTarget.perform(legacyAction, with: sender)
    }

    private func installRightClickMonitor() {
        guard rightClickMonitor == nil else { return }
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] event in
            guard let self, let button = self.item?.button, event.window === button.window else { return event }
            // Меню внутри монитора событий открывает вложенный цикл и роняет клик.
            self.scheduleMenu()
            return nil
        }
    }

    /// Пока правая кнопка зажата, пункт оказывается под курсором и отпускание жмёт «Выйти».
    private func scheduleMenu() {
        guard !menuScheduled else { return }
        menuScheduled = true
        revealMenuAfterRelease()
    }

    private func revealMenuAfterRelease() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if Self.mouseHeld {
                self.revealMenuAfterRelease()
                return
            }
            self.menuScheduled = false
            self.showMenu()
        }
    }

    private func showMenu() {
        guard !showingMenu, let button = item?.button, let window = button.window else { return }
        showingMenu = true
        defer { showingMenu = false }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let quit = NSMenuItem(title: "Выйти", action: #selector(quit(_:)), keyEquivalent: "q")
        quit.target = self
        quit.isEnabled = true
        menu.addItem(quit)
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        // Верх меню — нижний край иконки, сама кнопка остаётся на месте.
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: frame.minY), in: nil)
    }

    @objc private func quit(_ sender: Any?) {
        guard let model else {
            NSApp.terminate(nil)
            return
        }
        Task { await model.recording.quit() }
    }

    private static var isSecondaryClick: Bool {
        // Правая кнопка — бит 1. На macOS 27 клик по меню-бару приходит как сессия, и `currentEvent` может быть пуст.
        if NSEvent.pressedMouseButtons & (1 << 1) != 0 { return true }
        guard let event = NSApp.currentEvent else { return false }
        switch event.type {
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged:
            return true
        case .leftMouseDown, .leftMouseUp:
            return event.modifierFlags.contains(.control) || event.buttonNumber != 0
        default:
            return false
        }
    }

    private static var mouseHeld: Bool {
        NSEvent.pressedMouseButtons & ((1 << 0) | (1 << 1)) != 0
    }
}

@available(macOS 27, *)
extension StatusBarQuitMenu: @preconcurrency NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        if Self.isSecondaryClick {
            session.cancel()
            scheduleMenu()
            return
        }
        (wrapped as? NSStatusItemExpandedInterfaceDelegate)?
            .statusItem(statusItem, didBegin: session)
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        (wrapped as? NSStatusItemExpandedInterfaceDelegate)?
            .statusItemDidEndExpandedInterfaceSession(statusItem, animated: animated)
    }
}

/// Закрытие окна не завершает приложение: оно живёт в меню-баре, выход только из меню иконки.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct AudioSubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var root = AppCompositionRoot()

    var body: some Scene {
        MenuBarExtra("AudioSub", systemImage: root.model.symbolName) {
            PanelView(model: root.model, settings: root.settings)
        }
        .menuBarExtraStyle(.window)

        Window("Субтитры", id: MainWindow.windowID) {
            MainWindow(model: root.model, settings: root.settings)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        // Скрытый заголовок на macOS 26+ убирает светофор вместе со стеклом title bar.
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowBackgroundDragBehavior(.enabled)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .sidebar) { }
        }
    }
}

private struct PanelView: View {
    @ObservedObject var model: CaptureModel
    @ObservedObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            recordButton
            meter
            card
            modelRow
            Rectangle()
                .fill(ColorToken.border)
                .frame(height: 1)
            actions
            if let hotkey = settings.value.hotkey?.title {
                Text("\(hotkey) — старт и остановка с клавиатуры")
                    .font(.system(size: 11))
                    .foregroundStyle(ColorToken.tertiary)
            }
        }
        .padding(17)
        .frame(width: 320, alignment: .leading)
        .background(ColorToken.card)
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(ColorToken.border, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .tint(ColorToken.accent)
        .preferredColorScheme(.dark)
        .onAppear {
            Task {
                if !model.isBusy {
                    await model.refresh()
                }
                await model.refreshLastSession()
            }
        }
        .onChange(of: model.isRecording) { _, recording in
            guard !recording else { return }
            Task { await model.refreshLastSession() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.isRecording ? ColorToken.stop : ColorToken.tertiary)
                .frame(width: 9, height: 9)
            Text(model.isRecording ? "Идёт запись" : "Остановлено")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ColorToken.text)
            Spacer(minLength: 8)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(clock(context.date))
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ColorToken.secondary)
            }
        }
        .frame(height: 18)
    }

    private var recordButton: some View {
        Button {
            Task {
                if model.canStop {
                    await model.recording.stop()
                } else {
                    await model.recording.start()
                }
            }
        } label: {
            Text(model.isRecording ? "Остановить запись" : "Начать запись")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .contentShape(Rectangle())
                .background(model.isRecording ? ColorToken.stop : ColorToken.accent, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(model.phase == .stopping || (model.isBusy && !model.canStop))
    }

    private var meter: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(model.meter.enumerated()), id: \.offset) { _, value in
                Capsule()
                    .fill(model.isRecording ? ColorToken.accent : Self.meterIdle)
                    .frame(width: 3, height: model.isRecording ? max(3, value * 28) : 3)
            }
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(cardTitle)
                .font(.system(size: 11))
                .foregroundStyle(ColorToken.tertiary)
            Text(cardBody)
                .font(.system(size: 13))
                .foregroundStyle(ColorToken.text)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if model.isRecording, model.droppedSeconds >= 0.05 {
                Text("Пропущено \(formatDropped(model.droppedSeconds)) с звука: распознавание не успевает")
                    .font(.system(size: 11))
                    .foregroundStyle(ColorToken.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .failed(_, true) = model.phase, !model.isRecording {
                Button {
                    model.openSettings()
                } label: {
                    Text("Открыть настройки")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ColorToken.accent)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
            }
            if case .installing(let progress) = model.phase {
                ProgressView(value: progress.fraction)
                    .progressViewStyle(.linear)
                    .tint(ColorToken.accent)
                if !progress.detail.isEmpty {
                    Text(progress.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(ColorToken.tertiary)
                        .lineLimit(1)
                }
            }
            if model.offersInstall || model.isInstalling {
                Button {
                    Task { await model.install() }
                } label: {
                    Text("Установить")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ColorToken.accent)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(model.isInstalling)
                .opacity(model.isInstalling ? 0.45 : 1)
            }
        }
        .padding([.horizontal, .top], 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 10))
    }

    private var modelRow: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                Text("Модель")
                    .font(.system(size: 13.5))
                    .foregroundStyle(ColorToken.secondary)
                Spacer(minLength: 8)
                modelMenu
            }
            if model.isRecording {
                Text("Запись идёт: модель сменится после остановки")
                    .font(.system(size: 11))
                    .foregroundStyle(ColorToken.tertiary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    @ViewBuilder
    private var modelMenu: some View {
        if model.models.isEmpty {
            modelMenuLabel("Нет модели")
        } else {
            Menu {
                ForEach(model.models) { item in
                    Button(item.displayName) {
                        Task { await model.activate(item.id) }
                    }
                }
            } label: {
                modelMenuLabel(selectedModelName)
            }
            // `.borderlessButton` отдаёт метку AppKit: тот рисует только текст и иконку, без фона и в своём порядке.
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(!model.isBusy)
            .opacity(model.isBusy && !model.isRecording ? 0.45 : 1)
        }
    }

    private func modelMenuLabel(_ title: String) -> some View {
        HStack(spacing: 11) {
            Text(title)
                .font(.system(size: 13.5))
                .foregroundStyle(ColorToken.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ColorToken.secondary)
        }
        .padding(.leading, 10)
        .padding(.trailing, 11)
        .frame(height: 30)
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 8))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                open(AppSection.dashboard)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 15, weight: .medium))
                    Text("Открыть окно")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ColorToken.text)
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
                .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(PressableButtonStyle())
            iconButton("folder", label: "Открыть папку") {
                model.openFolder()
            }
            iconButton("slider.horizontal.3", label: "Настройки") {
                open(AppSection.settings)
            }
        }
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(ColorToken.text)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }

    private func open(_ section: AppSection) {
        model.requestedSection = section.rawValue
        // Окно одно: закрытое openWindow создаёт заново, открытое — выводит вперёд.
        // Процесс не завершается: см. applicationShouldTerminateAfterLastWindowClosed.
        openWindow(id: MainWindow.windowID)
        // У меню-бар приложения нет Dock-иконки: без активации окно откроется под чужими.
        NSApp.activate()
    }

    private var selectedModelName: String {
        if let item = model.models.first(where: { $0.id == model.selectedID }) {
            return item.displayName
        }
        if model.selectedID.isEmpty { return "Нет модели" }
        return ModelInfo.title(id: model.selectedID)
    }

    private var cardTitle: String {
        if model.isRecording { return "Сейчас" }
        if case .failed = model.phase { return "Ошибка" }
        if model.isInstalling { return "Установка" }
        return "Последняя сессия"
    }

    private var cardBody: String {
        if model.isRecording {
            return model.liveLine.isEmpty ? "Слушаю…" : model.liveLine
        }
        if case .failed(let message, _) = model.phase {
            return message
        }
        if case .installing(let progress) = model.phase {
            return progress.title
        }
        guard let session = model.lastSession else { return "Записей пока нет" }
        let time = HistoryFormat.clock(session.startedAt, seconds: false)
        let duration = HistoryFormat.duration(session.durationS)
        let words = HistoryFormat.wordCount(session.words)
        return "\(time) · \(duration) · \(words)"
    }

    private static let meterIdle = Color(red: 0x4A / 255, green: 0x4A / 255, blue: 0x52 / 255)

    private func formatDropped(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds).replacingOccurrences(of: ".", with: ",")
    }

    private func clock(_ now: Date) -> String {
        guard model.isRecording, let started = model.recordingStarted else { return "—" }
        let total = max(0, Int(now.timeIntervalSince(started)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
}

