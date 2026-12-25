import AppKit
import Combine
import SwiftUI

enum SettingsKey {
    static let serviceDirectory = "serviceDirectory"
    static let offline = "offlineOnly"
}

@MainActor
final class CaptureModel: ObservableObject {
    @Published private(set) var phase: Phase = .idle {
        didSet {
            if restartAfterStop { restartServiceIfIdle() }
        }
    }
    /// Каталог и установка. Экраны читают их через свойства ниже, чтобы наблюдать одну модель.
    let library = ModelLibrary()
    /// Сколько секунд звука выброшено за сессию, потому что сервис не успевал.
    @Published var droppedSeconds: TimeInterval = 0

    let process: ServiceProcessManager
    let settings: AppSettings
    /// Координатор ставит корень сразу после `init`, до любых колбэков.
    private(set) var recording: RecordingCoordinator!
    let overlay = LiveOverlay()
    var socket: SubtitleSocket?
    let relay = AudioRelay()
    var micSocket: SubtitleSocket?
    let micRelay = AudioRelay()
    @Published var microphoneProblem: String?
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
    /// Команда «Найти» открывает историю и ставит фокус в поиск.
    @Published var searchFocusTick = 0
    /// Читалка истории кладёт сюда копирование текущей записи.
    var historyCopyHandler: (() -> Void)?
    /// HTTP живого сервиса. Процесс не гасится между сессиями: дашборд ходит сюда и в простое.
    @Published var endpoint: ServiceEndpoint?
    @Published private(set) var serviceProblem: String?

    func replaceServiceProblem(_ message: String?) {
        serviceProblem = message
    }
    @Published var recordingStarted: Date?
    @Published var meter = Array(repeating: CGFloat(0.15), count: 20)
    var levels = Array(repeating: CGFloat(0.15), count: 20)
    private var lastMeterUpdate = Date.distantPast
    var lastServiceAttempt = Date.distantPast
    /// Без этого после сна дисплея macOS перестаёт отдавать системный звук.
    var noSleep: NSObjectProtocol?
    /// Ошибка, пришедшая, пока субтитры запускались или останавливались.
    private var liveFailure: String?
    private var startCancelled = false
    /// Перезапуск сервиса попросили во время записи: он выполнится, когда фаза выйдет из записи.
    private var restartAfterStop = false

    var modelStatus: ModelStatus { library.modelStatus }
    var models: [ModelInfo] { library.models }
    var selectedID: String {
        get { library.selectedID }
        set { library.selectedID = newValue }
    }
    var isImporting: Bool { library.isImporting }
    var needsInstall: Bool { library.needsInstall }
    var canRepairModel: Bool { library.canRepairModel }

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
        library.session = self
        library.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &libraryWatch)
    }

    private var libraryWatch = Set<AnyCancellable>()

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
        overlay.onVisibilityChange = { [weak self] _ in
            self?.objectWillChange.send()
        }
        settings.onOfflineSaved = { [weak self] in self?.restartServiceIfIdle() }
        settings.loadFromDisk()
        StatusBarQuitMenu.shared.watch(self)
        recording.startBuildWatch()
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: SettingsKey.serviceDirectory) == nil else { return }
        let root = ProcessInfo.processInfo.environment["AUDIOSUB_ROOT"] ?? ""
        guard !root.isEmpty else { return }
        defaults.set(root, forKey: SettingsKey.serviceDirectory)
    }

    func refresh() async { await library.refresh() }

    func activate(_ id: String) async { await library.activate(id) }

    /// Кнопка «Установить» видна только при ошибке, которую чинит установщик: макет в покое её не показывает.
    var offersInstall: Bool {
        guard case .failed(let message, _) = phase else { return false }
        return needsInstall || canRepairModel || message.contains("«Установить»")
    }

    var isInstalling: Bool {
        if case .installing = phase { return true }
        return false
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
        overlay.apply(subtitle, session: connection)
        if subtitle.partial {
            livePartial = subtitle.text
            if !subtitle.text.isEmpty {
                liveLine = subtitle.text
            }
            return
        }
        livePartial = ""
        if !subtitle.text.isEmpty {
            liveLine = subtitle.text
            savedPhraseTick += 1
        }
    }

    /// Первая запись списка — самая новая: сервис сортирует по `started_at DESC`.
    func refreshLastSession() async {
        await prepareService()
        guard let endpoint else { return }
        let api = endpoint.client()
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
            let api = endpoint.client()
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
        overlay.apply(settings.value)
    }

    func openSettings() {
        NSWorkspace.shared.open(CapturePermission.settingsURL)
    }

    func install() async { await library.install() }

    /// Офлайн-флаг читается при следующем `serve`. Во время записи процесс не трогаем: гасим его после остановки.
    func restartServiceIfIdle() {
        let step = stepRecording(.deferServiceRestart)
        guard case .recycleService = step.effect else { return }
        process.stop()
    }

    func importModel(at url: URL) async throws {
        try await library.importModel(at: url)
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
        .commands {
            AudioSubCommands(model: root.model)
        }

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
