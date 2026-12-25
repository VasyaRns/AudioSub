import AppKit

/// Сценарий записи: старт, стоп, выход и перезапуск сервиса посреди сессии.
/// Захват и процесс передаются снаружи. «Стоп» процесс `serve` не гасит.
@MainActor
final class RecordingCoordinator {
    let capture: ScreenCaptureAudioSource
    let microphone: MicrophoneAudioSource
    let process: ServiceProcessManager
    let settings: AppSettings
    private unowned let model: CaptureModel

    private static let maxRestarts = 3
    private static let restartWindow: TimeInterval = 60
    /// Меняется только когда стартует или останавливается захват. Перезапуск сервиса его не трогает:
    /// тот же поток звука должен по-прежнему сообщать об ошибке.
    private var captureGeneration = 0
    /// Колбэки захвата и обрыва сервиса. «Стоп» и выход отменяют их, чтобы старый вызов не остановил новую сессию.
    private var sessionTasks: [Task<Void, Never>] = []
    /// Сверка `build` живёт, пока открыто приложение: в простое дашборд всё ещё должен заметить новую сборку.
    /// Поэтому её гасит только выход, не «Стоп» записи.
    private var buildWatch: Task<Void, Never>?
    /// Уже запущенный хвост `stopLive`. Ставится до первого `await`, «Выход» в `.stopping` ждёт её и не стартует вторую.
    private var tailFlush: Task<Void, Never>?
    private var liveEndpoint: ServiceEndpoint?

    init(
        capture: ScreenCaptureAudioSource,
        microphone: MicrophoneAudioSource = MicrophoneAudioSource(),
        process: ServiceProcessManager,
        settings: AppSettings,
        model: CaptureModel
    ) {
        self.capture = capture
        self.microphone = microphone
        self.process = process
        self.settings = settings
        self.model = model
    }

    /// Живые субтитры идут через ScreenCaptureKit: весь системный звук или выбранные приложения.
    func start() async {
        guard !model.isBusy else { return }
        let service = model.serviceLocation()
        switch model.modelStatus {
        case .ready:
            break
        case .failed(let message):
            model.stepRecording(.rejectStart(message: message, canOpenSettings: false))
            return
        case .unknown:
            model.stepRecording(.rejectStart(message: "Нет модели. Нажмите «Установить».", canOpenSettings: false))
            return
        }
        let prefs = settings.value
        if prefs.audioSource == "applications" {
            if !ScreenCaptureAudioSource.supportsApplicationFilter {
                model.stepRecording(.rejectStart(message: "Этот захват не умеет выбирать приложения.", canOpenSettings: false))
                return
            }
            if prefs.applicationIds.isEmpty {
                model.stepRecording(.rejectStart(message: "Выберите приложения в настройках.", canOpenSettings: false))
                return
            }
        }
        if prefs.preventSleep {
            model.noSleep = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: "Запись живых субтитров")
        }
        model.stepRecording(.beginStart)
        model.recordingStarted = model.recordingStarted ?? Date()
        model.liveLine = ""
        model.livePartial = ""
        model.droppedSeconds = 0
        model.restarts = []
        model.connection += 1
        do {
            try await connectService(service, id: model.connection)
            if model.recordingSnapshot().startCancelled {
                throw CancellationError()
            }
            let applicationIDs = prefs.audioSource == "applications" ? prefs.applicationIds : []
            let relay = model.relay
            captureGeneration += 1
            let generation = captureGeneration
            try await capture.startStreaming(
                applicationIDs: applicationIDs,
                onChunk: { @Sendable [relay] data in relay.push(data) },
                onStop: { @Sendable [weak self] error in
                    let message = error.localizedDescription
                    Task { @MainActor in
                        self?.noteCaptureStopped(message, generation: generation)
                    }
                })
            if model.recordingSnapshot().startCancelled {
                throw CancellationError()
            }
            if let liveFailure = model.recordingSnapshot().liveFailure {
                throw ServiceFailure(message: liveFailure)
            }
            model.microphoneProblem = nil
            model.overlay.notice = nil
            model.overlay.begin(session: model.connection)
            model.overlay.show()
            await startMicrophoneIfNeeded(id: model.connection)
            model.stepRecording(.becameLive)
        } catch {
            await stopLive(graceful: false)
            let reason: StartAbort
            if model.recordingSnapshot().startCancelled {
                reason = .cancelled
            } else if let captureError = error as? AudioCaptureError, case .screenRecordingDenied = captureError {
                reason = .denied(CapturePermission.screenDenied)
            } else {
                reason = .failed(error.localizedDescription)
            }
            model.stepRecording(.abortStart(reason))
        }
    }

    /// Во время запуска «Стоп» только ставит флаг: процесс сервиса остаётся для дашборда.
    func stop() async {
        cancelSessionTasks()
        let step = model.stepRecording(.requestStop)
        await perform(step.effect)
    }

    func quit() async {
        cancelSessionTasks()
        buildWatch?.cancel()
        buildWatch = nil
        let step = model.stepRecording(.requestQuit)
        await perform(step.effect)
        guard step.stopsServiceProcess else { return }
        process.stop()
        NSApp.terminate(nil)
    }

    /// Наблюдение за `build` в /health. Повторный вызов ничего не делает: задача уже крутится.
    func startBuildWatch() {
        guard buildWatch == nil else { return }
        buildWatch = Task { [weak self] in
            await self?.model.watchServiceBuild()
        }
    }

    func toggleFromHotKey() async {
        if model.canStop {
            await stop()
        } else if !model.isBusy {
            await start()
        }
    }

    /// Сбой сервиса или связи. Во время записи сервис перезапускается, в `.restarting` ошибку старта разберёт сам `restartService`.
    func serviceFailed(_ message: String, connection id: Int) async {
        guard id == model.connection else { return }
        let step = model.stepRecording(.serviceFailed(message: message))
        await perform(step.effect)
    }

    /// Захват звука, файл и запрет сна не трогаются; пока сервис поднимается, звук не распознаётся.
    func restartService(after message: String) async {
        let now = Date()
        model.restarts = model.restarts.filter { now.timeIntervalSince($0) < Self.restartWindow } + [now]
        guard model.restarts.count <= Self.maxRestarts else {
            await stopLive(graceful: false)
            model.stepRecording(.finishStop(.forceFailed(
                "Сервис распознавания падает снова и снова, запись остановлена. Последняя ошибка: \(message)")))
            return
        }
        model.stepRecording(.beginRestart(attempt: model.restarts.count, reason: message))
        model.connection += 1
        let id = model.connection
        model.relay.attach(nil)
        model.socket?.close()
        model.socket = nil
        model.micRelay.attach(nil)
        model.micSocket?.close()
        model.micSocket = nil
        process.stop()
        // 1, 2, 4 с: если сервис падает сразу при старте, он не крутится в цикле на полной скорости.
        // Отмена сна не обрывает этот перезапуск: чужой колбэк отсекает номер `connection` ниже.
        do {
            try await Task.sleep(nanoseconds: UInt64(1 << (model.restarts.count - 1)) * 1_000_000_000)
        } catch is CancellationError {
            // Номер connection ниже решает, продолжать ли этот перезапуск.
        } catch {
            return
        }
        guard id == model.connection else { return }
        do {
            try await connectService(model.serviceLocation(), id: id)
            await startMicrophoneIfNeeded(id: id)
            model.overlay.begin(session: id)
            model.stepRecording(.becameLive)
        } catch {
            guard id == model.connection else { return }
            await restartService(after: error.localizedDescription)
        }
    }

    private func perform(_ effect: RecordingEffect) async {
        switch effect {
        case .none:
            break
        case .joinStop:
            await tailFlush?.value
        case .stopLive(let graceful, let then):
            await stopLive(graceful: graceful)
            model.stepRecording(.finishStop(then))
        case .restartService(let reason):
            await restartService(after: reason)
        case .recycleService:
            process.stop()
        }
    }

    /// Поднимает сервис и сокет для подключения `id` и направляет в него звук.
    private func connectService(_ service: ServiceLocation, id: Int) async throws {
        let endpoint = try await process.ensure(
            service: service,
            modelStatus: model.modelStatus,
            offline: settings.value.offline)
        guard id == model.connection else { throw CancellationError() }
        liveEndpoint = endpoint
        let socket = try SubtitleSocket(
            port: endpoint.wsPort,
            token: endpoint.token,
            source: .sys,
            onSubtitle: { [weak self] subtitle in
                self?.model.received(subtitle)
            },
            onDrop: { [weak self] seconds in
                self?.model.droppedSeconds += seconds
            },
            onFailure: { [weak self] message in
                self?.noteServiceFailed(message, connection: id)
            })
        model.socket = socket
        model.relay.attach(socket)
        socket.connect()
    }

    /// Микрофон не валит системный захват: отказ пишется в модель, sys продолжает.
    private func startMicrophoneIfNeeded(id: Int) async {
        await stopMicrophone()
        guard settings.value.microphoneEnabled else { return }
        guard MicrophonePermission.shouldRequest(
            showingCaptions: false,
            startingRecord: true,
            microphoneEnabled: true)
        else { return }
        guard let endpoint = liveEndpoint ?? model.endpoint else { return }
        do {
            let socket = try SubtitleSocket(
                port: endpoint.wsPort,
                token: endpoint.token,
                source: .mic,
                onSubtitle: { [weak self] subtitle in
                    self?.model.received(subtitle)
                },
                onDrop: { _ in },
                onFailure: { [weak self] message in
                    self?.noteMicrophoneFailed(message, connection: id)
                })
            let relay = model.micRelay
            try await microphone.startStreaming(
                onChunk: { @Sendable [relay] data in relay.push(data) },
                onStop: { @Sendable [weak self] error in
                    let message = error.localizedDescription
                    Task { @MainActor in
                        self?.noteMicrophoneFailed(message, connection: id)
                    }
                })
            guard id == model.connection else {
                await microphone.stopStreaming()
                socket.close()
                return
            }
            model.micSocket = socket
            model.micRelay.attach(socket)
            socket.connect()
            model.microphoneProblem = nil
            model.overlay.notice = nil
        } catch {
            model.microphoneProblem = error.localizedDescription
            model.overlay.notice = error.localizedDescription
        }
    }

    private func stopMicrophone() async {
        model.micRelay.attach(nil)
        await microphone.stopStreaming()
        model.micSocket?.close()
        model.micSocket = nil
    }

    private func noteMicrophoneFailed(_ message: String, connection id: Int) {
        guard id == model.connection else { return }
        model.microphoneProblem = message
        model.overlay.notice = message
        model.micRelay.attach(nil)
        model.micSocket?.close()
        model.micSocket = nil
    }

    /// Фаза меняется на `.stopping` до первого `await`, поэтому второй сбой или «Стоп» не запустят остановку повторно.
    private func liveFailed(_ message: String) async {
        let step = model.stepRecording(.rememberFailure(message))
        await perform(step.effect)
    }

    /// Ошибка захвата. Чужое поколение молчит: «Стоп» уже сменил его, и этот колбэк относится к прошлому потоку.
    private func noteCaptureStopped(_ message: String, generation: Int) {
        guard captureGeneration == generation else { return }
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled, self.captureGeneration == generation else { return }
            await self.liveFailed(message)
        }
        track(task)
    }

    /// Процесс умер сам. Колбэк приходит с главного актора из менеджера процесса.
    func noteProcessExit(_ message: String, connection id: Int) {
        noteServiceFailed(message, connection: id)
    }

    /// Обрыв сервиса или сокета. Задачу можно отменить из «Стоп», пока она не начала новый перезапуск.
    private func noteServiceFailed(_ message: String, connection id: Int) {
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.serviceFailed(message, connection: id)
        }
        track(task)
    }

    private func track(_ task: Task<Void, Never>) {
        sessionTasks.removeAll { $0.isCancelled }
        sessionTasks.append(task)
    }

    private func cancelSessionTasks() {
        let tasks = sessionTasks
        sessionTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    /// `graceful`: звук уже остановлен, но сервис ещё отдаёт последние фразы, и они попадают в файл до закрытия.
    /// Задача хвоста пишется до `await`: пока она идёт, фаза уже `.stopping`, и «Выход» ждёт её, а не гасит процесс.
    private func stopLive(graceful: Bool) async {
        captureGeneration += 1
        model.stepRecording(.beginStopping)
        model.connection += 1
        model.relay.attach(nil)
        let flush = Task { @MainActor in
            await self.capture.stopStreaming()
            await self.microphone.stopStreaming()
            if graceful {
                await self.model.socket?.finish()
                await self.model.micSocket?.finish()
            }
        }
        tailFlush = flush
        await flush.value
        if tailFlush == flush {
            tailFlush = nil
        }
        model.socket?.close()
        model.socket = nil
        model.micRelay.attach(nil)
        model.micSocket?.close()
        model.micSocket = nil
        model.overlay.hide()
        model.overlay.notice = nil
        model.microphoneProblem = nil
        model.recordingStarted = nil
        model.liveLine = ""
        model.livePartial = ""
        model.meter = Array(repeating: CGFloat(0.15), count: 20)
        model.levels = model.meter
        if let noSleep = model.noSleep {
            ProcessInfo.processInfo.endActivity(noSleep)
        }
        model.noSleep = nil
    }
}
