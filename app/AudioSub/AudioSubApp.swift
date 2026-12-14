import AppKit
import SwiftUI

enum SettingsKey {
    static let serviceDirectory = "serviceDirectory"
    static let offline = "offlineOnly"
}

enum Phase: Equatable {
    case idle
    case failed(message: String, canOpenSettings: Bool)
    case installing(InstallProgress)
    case startingLive
    case live
    /// Сервис упал или завис; захват звука и файл живы, сервис поднимается заново.
    case restarting(attempt: Int, reason: String)
    /// Сервис дораспознаёт хвост; фразы ещё пишутся в файл.
    case stopping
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
    @Published private(set) var droppedSeconds: TimeInterval = 0
    /// Нет Python сервиса или VAD в установке приложения.
    @Published private(set) var needsInstall = false
    /// «python|id» модели, которая уже загрузилась хотя бы раз.
    private var loadedModel: String?

    private let screenSource = ScreenCaptureAudioSource()
    private lazy var subtitlePanel = SubtitlePanel()
    private var server: SubtitleServer?
    private var socket: SubtitleSocket?
    private let relay = AudioRelay()
    /// Номер текущего подключения к сервису. Колбэки старого сервиса после перезапуска или остановки сравнивают его и молчат.
    private var connection = 0
    /// Время перезапусков за последнюю минуту.
    private var restarts: [Date] = []
    /// Сколько раз подряд сборка в /health не совпала с файлом. Дальше не крутим перезапуск.
    private var buildRestarts = 0
    /// Последняя распознанная фраза этой сессии. Панель показывает её в карточке «Сейчас».
    @Published private(set) var liveLine = ""
    /// Ещё не закрытая гипотеза. История рисует её серым, в файл она не попадает.
    @Published private(set) var livePartial = ""
    /// Финал уже в базе: история перечитывает сессию, не дожидаясь опроса раз в 2 с.
    @Published private(set) var savedPhraseTick = 0
    /// Последняя завершённая сессия для карточки панели в покое.
    @Published private(set) var lastSession: ServiceSession?
    /// Панель просит открыть окно на этом разделе. Окно применяет значение и сбрасывает его.
    @Published var requestedSection: String?
    /// HTTP живого сервиса. Процесс не гасится между сессиями: дашборд ходит сюда и в простое.
    @Published private(set) var endpoint: ServiceEndpoint?
    @Published private(set) var serviceProblem: String?
    @Published private(set) var recordingStarted: Date?
    @Published private(set) var meter = Array(repeating: CGFloat(0.15), count: 20)
    private var levels = Array(repeating: CGFloat(0.15), count: 20)
    private var lastMeterUpdate = Date.distantPast
    private var lastServiceAttempt = Date.distantPast
    private var launching: Task<ServiceEndpoint, Error>?
    /// Без этого после сна дисплея macOS перестаёт отдавать системный звук.
    private var noSleep: NSObjectProtocol?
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

    init() {
        relay.onLevel = { [weak self] peak in
            Task { @MainActor in self?.noteLevel(peak) }
        }
        let settings = AppSettings.shared
        settings.endpoint = { [weak self] in self?.endpoint }
        settings.onChange = { [weak self] in self?.applyOverlay() }
        settings.onOfflineSaved = { [weak self] in self?.restartServiceIfIdle() }
        GlobalHotKey.shared.handler = { [weak self] in
            Task { await self?.toggleFromHotKey() }
        }
        settings.loadFromDisk()
        StatusBarQuitMenu.shared.watch(self)
        Task { await self.watchServiceBuild() }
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
        statusRequest += 1
        selectedID = id
        do {
            try await ServiceRunner.use(id: id, service: service)
            try await verify(id, service: service)
            modelStatus = .ready
            if !isLive {
                server?.stop()
                server = nil
                endpoint = nil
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

    /// Живые субтитры идут через ScreenCaptureKit: весь системный звук или выбранные приложения.
    func start() async {
        guard !isBusy else { return }
        let service = serviceLocation()
        switch modelStatus {
        case .ready:
            break
        case .failed(let message):
            phase = .failed(message: message, canOpenSettings: false)
            return
        case .unknown:
            phase = .failed(message: "Нет модели. Нажмите «Установить».", canOpenSettings: false)
            return
        }
        let prefs = AppSettings.shared.value
        if prefs.audioSource == "applications" {
            if !ScreenCaptureAudioSource.supportsApplicationFilter {
                phase = .failed(message: "Этот захват не умеет выбирать приложения.", canOpenSettings: false)
                return
            }
            if prefs.applicationIds.isEmpty {
                phase = .failed(message: "Выберите приложения в настройках.", canOpenSettings: false)
                return
            }
        }
        if prefs.preventSleep {
            noSleep = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: "Запись живых субтитров")
        }
        phase = .startingLive
        recordingStarted = recordingStarted ?? Date()
        liveLine = ""
        livePartial = ""
        liveFailure = nil
        startCancelled = false
        droppedSeconds = 0
        restarts = []
        connection += 1
        do {
            try await connectService(service, id: connection)
            if startCancelled {
                throw CancellationError()
            }
            let applicationIDs = prefs.audioSource == "applications" ? prefs.applicationIds : []
            try await screenSource.startStreaming(
                applicationIDs: applicationIDs,
                onChunk: { [relay] data in relay.push(data) },
                onStop: { [weak self] error in
                    Task { @MainActor in await self?.liveFailed(error.localizedDescription) }
                })
            if startCancelled {
                throw CancellationError()
            }
            if let liveFailure {
                throw ServiceFailure(message: liveFailure)
            }
            subtitlePanel.show()
            phase = .live
        } catch {
            await stopLive(graceful: false)
            if startCancelled {
                phase = .idle
            } else if let capture = error as? AudioCaptureError, case .screenRecordingDenied = capture {
                phase = .failed(message: CapturePermission.screenDenied, canOpenSettings: true)
            } else {
                phase = .failed(message: error.localizedDescription, canOpenSettings: false)
            }
        }
    }

    /// Во время запуска «Стоп» только ставит флаг: процесс сервиса остаётся для дашборда.
    func stop() async {
        switch phase {
        case .startingLive:
            startCancelled = true
        case .live:
            liveFailure = nil
            await stopLive(graceful: true)
            phase = liveFailure.map { .failed(message: $0, canOpenSettings: false) } ?? .idle
        case .restarting:
            await stopLive(graceful: false)
            phase = .idle
        default:
            break
        }
    }

    func quit() async {
        switch phase {
        case .live:
            await stopLive(graceful: true)
        case .startingLive, .restarting:
            await stopLive(graceful: false)
        default:
            break
        }
        server?.stop()
        server = nil
        endpoint = nil
        NSApp.terminate(nil)
    }

    func openFolder() {
        let folder = SubtitlesFolder.url
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            if !isBusy {
                phase = .failed(message: "Не удалось создать \(folder.path): \(error.localizedDescription)", canOpenSettings: false)
            }
            return
        }
        NSWorkspace.shared.open(folder)
    }

    private func received(_ subtitle: Subtitle) {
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
    private func watchServiceBuild() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let endpoint else { continue }
            let api = ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
            guard let health = try? await api.health() else { continue }
            await adoptBuild(health.build)
        }
    }

    private func adoptBuild(_ reported: String?) async {
        guard let expected = ServiceBuild.expected(at: serviceLocation()) else { return }
        guard reported != expected else {
            buildRestarts = 0
            return
        }
        guard buildRestarts < 2 else { return }
        buildRestarts += 1
        switch phase {
        case .live:
            await restartService(after: "Сборка сервиса устарела: нужна \(expected)")
        case .startingLive, .restarting, .stopping, .installing:
            break
        default:
            restartServiceIfIdle()
            await prepareService()
        }
    }

    /// Поднимает `serve`, если его ещё нет. Повторный вызов во время загрузки ждёт тот же запуск.
    func prepareService() async {
        if server?.isRunning == true, endpoint != nil { return }
        if serviceProblem != nil, Date().timeIntervalSince(lastServiceAttempt) < 15 { return }
        lastServiceAttempt = Date()
        do {
            let endpoint = try await ensureService()
            await AppSettings.shared.pull(from: endpoint)
            serviceProblem = nil
        } catch {
            serviceProblem = error.localizedDescription
        }
    }

    private func ensureService() async throws -> ServiceEndpoint {
        if let server, server.isRunning, let endpoint {
            return endpoint
        }
        if let launching {
            return try await launching.value
        }
        let task = Task { @MainActor in
            try await self.launchService()
        }
        launching = task
        do {
            let value = try await task.value
            launching = nil
            return value
        } catch {
            launching = nil
            throw error
        }
    }

    private func launchService() async throws -> ServiceEndpoint {
        server?.stop()
        server = nil
        endpoint = nil
        switch modelStatus {
        case .ready:
            break
        case .failed(let message):
            throw ServiceFailure(message: message)
        case .unknown:
            throw ServiceFailure(message: "Нет модели. Нажмите «Установить».")
        }
        let httpPort = try freeLocalPort()
        let server = SubtitleServer()
        self.server = server
        let offline = AppSettings.shared.value.offline
        let ports = try await server.start(service: serviceLocation(), httpPort: httpPort, offline: offline) { [weak self, weak server] message in
            Task { @MainActor in
                guard let self, let server, self.server === server else { return }
                self.endpoint = nil
                await self.serviceFailed(message, connection: self.connection)
            }
        }
        let endpoint = ServiceEndpoint(
            wsPort: ports.ws,
            httpBase: URL(string: "http://127.0.0.1:\(ports.http)")!,
            token: server.token)
        self.endpoint = endpoint
        serviceProblem = nil
        return endpoint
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

    /// Поднимает сервис и сокет для подключения `id` и направляет в него звук.
    private func connectService(_ service: ServiceLocation, id: Int) async throws {
        _ = service
        let endpoint = try await ensureService()
        guard id == connection else { throw CancellationError() }
        let socket = SubtitleSocket(
            port: endpoint.wsPort,
            token: endpoint.token,
            onSubtitle: { [weak self] subtitle in
                self?.received(subtitle)
            },
            onDrop: { [weak self] seconds in
                self?.droppedSeconds += seconds
            },
            onFailure: { [weak self] message in
                Task { await self?.serviceFailed(message, connection: id) }
            })
        self.socket = socket
        relay.attach(socket)
        socket.connect()
    }

    /// Сбой сервиса или связи. Во время записи сервис перезапускается, в остальных фазах это обычный сбой сессии.
    private func serviceFailed(_ message: String, connection id: Int) async {
        guard id == connection else { return }
        switch phase {
        case .live:
            await restartService(after: message)
        case .restarting:
            // Сбой нового сервиса на старте `restartService` получит ошибкой из `connectService` и решит сам.
            break
        default:
            await liveFailed(message)
        }
    }

    static let maxRestarts = 3
    private static let restartWindow: TimeInterval = 60

    /// Захват звука, файл и запрет сна не трогаются; пока сервис поднимается, звук не распознаётся.
    private func restartService(after message: String) async {
        let now = Date()
        restarts = restarts.filter { now.timeIntervalSince($0) < Self.restartWindow } + [now]
        let service = serviceLocation()
        guard restarts.count <= Self.maxRestarts else {
            await stopLive(graceful: false)
            phase = .failed(
                message: "Сервис распознавания падает снова и снова, запись остановлена. Последняя ошибка: \(message)",
                canOpenSettings: false)
            return
        }
        phase = .restarting(attempt: restarts.count, reason: message)
        connection += 1
        let id = connection
        relay.attach(nil)
        socket?.close()
        socket = nil
        server?.stop()
        server = nil
        endpoint = nil
        // 1, 2, 4 с: если сервис падает сразу при старте, он не крутится в цикле на полной скорости.
        try? await Task.sleep(nanoseconds: UInt64(1 << (restarts.count - 1)) * 1_000_000_000)
        guard id == connection else { return }
        do {
            try await connectService(service, id: id)
            phase = .live
        } catch {
            guard id == connection else { return }
            await restartService(after: error.localizedDescription)
        }
    }

    /// Фаза меняется на `.stopping` до первого `await`, поэтому второй сбой или «Стоп» не запустят остановку повторно.
    private func liveFailed(_ message: String) async {
        switch phase {
        case .startingLive, .stopping:
            liveFailure = liveFailure ?? message
        case .live, .restarting:
            await stopLive(graceful: phase == .live)
            phase = .failed(message: message, canOpenSettings: false)
        default:
            break
        }
    }

    /// `graceful`: звук уже остановлен, но сервис ещё отдаёт последние фразы, и они попадают в файл до закрытия.
    private func stopLive(graceful: Bool) async {
        phase = .stopping
        connection += 1
        relay.attach(nil)
        await screenSource.stopStreaming()
        if graceful {
            await socket?.finish()
        }
        socket?.close()
        socket = nil
        subtitlePanel.hide()
        recordingStarted = nil
        liveLine = ""
        livePartial = ""
        meter = Array(repeating: CGFloat(0.15), count: 20)
        levels = meter
        if let noSleep {
            ProcessInfo.processInfo.endActivity(noSleep)
        }
        noSleep = nil
    }

    func applyOverlay() {
        let value = AppSettings.shared.value
        subtitlePanel.apply(
            fontSize: value.subtitleFontSize,
            opacity: value.subtitleOpacity,
            lines: value.subtitleLines,
            widthPercent: value.subtitleWidth,
            fit: value.subtitleFit)
    }

    func toggleFromHotKey() async {
        if canStop {
            await stop()
        } else if !isBusy {
            await start()
        }
    }

    func openSettings() {
        NSWorkspace.shared.open(CapturePermission.settingsURL)
    }

    /// Скачивает и ставит всё нужное, затем регистрирует модель. Повторный запуск докачивает только недостающее.
    func install() async {
        guard !isBusy else { return }
        guard let bundled = Bundle.main.url(forResource: "service", withExtension: nil) else {
            phase = .failed(message: "В приложении нет исходников сервиса: пересоберите его.", canOpenSettings: false)
            return
        }
        let installation = Installation.standard
        phase = .installing(InstallProgress(title: "Готовлю установку"))
        do {
            try await Installer.install(into: installation, bundledService: bundled) { [weak self] progress in
                Task { @MainActor in
                    guard let self, case .installing = self.phase else { return }
                    self.phase = .installing(progress)
                }
            }
            phase = .installing(InstallProgress(title: "Проверяю модель"))
            try await ServiceRunner.add(
                directory: installation.model,
                model: Pinned.modelID,
                quantization: Pinned.quantization,
                service: .installed(installation))
            phase = .idle
            await refresh()
        } catch {
            phase = .failed(message: error.localizedDescription, canOpenSettings: false)
            await refresh()
        }
    }

    /// Офлайн-флаг читается при следующем `serve`. Во время записи процесс не трогаем: гасим его после остановки.
    func restartServiceIfIdle() {
        switch phase {
        case .installing, .startingLive, .live, .restarting, .stopping:
            restartAfterStop = true
            return
        default:
            break
        }
        restartAfterStop = false
        server?.stop()
        server = nil
        endpoint = nil
    }

    func importModel(at url: URL) async throws {
        isImporting = true
        defer { isImporting = false }
        try await ServiceRunner.importModel(directory: url, service: serviceLocation())
        await refresh()
        restartServiceIfIdle()
    }

    /// Папка `service` из настроек или `AUDIOSUB_ROOT` — для разработки; без неё работает установка.

    private func serviceLocation() -> ServiceLocation {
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
            showMenu()
            return
        }
        guard let legacyTarget, let legacyAction else { return }
        _ = legacyTarget.perform(legacyAction, with: sender)
    }

    private func installRightClickMonitor() {
        guard rightClickMonitor == nil else { return }
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] event in
            guard let self, let button = self.item?.button, event.window === button.window else { return event }
            // Меню внутри монитора событий открывает вложенный цикл и роняет клик. Показ — на следующем проходе.
            DispatchQueue.main.async { self.showMenu() }
            return nil
        }
    }

    private func showMenu() {
        guard !showingMenu, let button = item?.button else { return }
        showingMenu = true
        defer { showingMenu = false }
        let menu = NSMenu()
        let quit = NSMenuItem(title: "Выйти", action: #selector(quit(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button)
    }

    @objc private func quit(_ sender: Any?) {
        guard let model else {
            NSApp.terminate(nil)
            return
        }
        Task { await model.quit() }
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
}

@available(macOS 27, *)
extension StatusBarQuitMenu: NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        if Self.isSecondaryClick {
            session.cancel()
            showMenu()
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
    @StateObject private var model = CaptureModel()

    var body: some Scene {
        MenuBarExtra("AudioSub", systemImage: model.symbolName) {
            PanelView(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Субтитры", id: MainWindow.windowID) {
            MainWindow(model: model)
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
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            recordButton
            meter
            card
            modelRow
            Rectangle()
                .fill(Palette.border)
                .frame(height: 1)
            actions
            if let hotkey = settings.value.hotkey?.title {
                Text("\(hotkey) — старт и остановка с клавиатуры")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.tertiary)
            }
        }
        .padding(17)
        .frame(width: 320, alignment: .leading)
        .background(Palette.card)
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Palette.border, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .tint(Palette.accent)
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
                .fill(model.isRecording ? Palette.stop : Palette.tertiary)
                .frame(width: 9, height: 9)
            Text(model.isRecording ? "Идёт запись" : "Остановлено")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.text)
            Spacer(minLength: 8)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(clock(context.date))
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondary)
            }
        }
        .frame(height: 18)
    }

    private var recordButton: some View {
        Button {
            Task {
                if model.canStop {
                    await model.stop()
                } else {
                    await model.start()
                }
            }
        } label: {
            Text(model.isRecording ? "Остановить запись" : "Начать запись")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .contentShape(Rectangle())
                .background(model.isRecording ? Palette.stop : Palette.accent, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(model.phase == .stopping || (model.isBusy && !model.canStop))
    }

    private var meter: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(model.meter.enumerated()), id: \.offset) { _, value in
                Capsule()
                    .fill(model.isRecording ? Palette.accent : Self.meterIdle)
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
                .foregroundStyle(Palette.tertiary)
            Text(cardBody)
                .font(.system(size: 13))
                .foregroundStyle(Palette.text)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if model.isRecording, model.droppedSeconds >= 0.05 {
                Text("Пропущено \(formatDropped(model.droppedSeconds)) с звука: распознавание не успевает")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .failed(_, true) = model.phase, !model.isRecording {
                Button {
                    model.openSettings()
                } label: {
                    Text("Открыть настройки")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.accent)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
            }
            if case .installing(let progress) = model.phase {
                ProgressView(value: progress.fraction)
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
                if !progress.detail.isEmpty {
                    Text(progress.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.tertiary)
                        .lineLimit(1)
                }
            }
            if model.offersInstall || model.isInstalling {
                Button {
                    Task { await model.install() }
                } label: {
                    Text("Установить")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.accent)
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
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 10))
    }

    private var modelRow: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                Text("Модель")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Palette.secondary)
                Spacer(minLength: 8)
                modelMenu
            }
            if model.isRecording {
                Text("Запись идёт: модель сменится после остановки")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.tertiary)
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
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.secondary)
        }
        .padding(.leading, 10)
        .padding(.trailing, 11)
        .frame(height: 30)
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 8))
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
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 8))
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
                .foregroundStyle(Palette.text)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 8))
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

