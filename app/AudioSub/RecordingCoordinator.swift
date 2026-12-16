import AppKit

/// Сценарий записи: старт, стоп, выход и перезапуск сервиса посреди сессии.
/// Захват передаётся снаружи. Процесс `SubtitleServer` пока создаёт `CaptureModel`:
/// его сборка в отдельный тип — этап 3. «Стоп» этот процесс не гасит.
@MainActor
final class RecordingCoordinator {
    let capture: ScreenCaptureAudioSource
    private unowned let model: CaptureModel

    private static let maxRestarts = 3
    private static let restartWindow: TimeInterval = 60

    init(capture: ScreenCaptureAudioSource, model: CaptureModel) {
        self.capture = capture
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
        let prefs = AppSettings.shared.value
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
            try await capture.startStreaming(
                applicationIDs: applicationIDs,
                onChunk: { [relay] data in relay.push(data) },
                onStop: { [weak self] error in
                    Task { @MainActor in await self?.liveFailed(error.localizedDescription) }
                })
            if model.recordingSnapshot().startCancelled {
                throw CancellationError()
            }
            if let liveFailure = model.recordingSnapshot().liveFailure {
                throw ServiceFailure(message: liveFailure)
            }
            model.subtitlePanel.show()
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
        let step = model.stepRecording(.requestStop)
        await perform(step.effect)
    }

    func quit() async {
        let step = model.stepRecording(.requestQuit)
        await perform(step.effect)
        guard step.stopsServiceProcess else { return }
        model.server?.stop()
        model.server = nil
        model.endpoint = nil
        NSApp.terminate(nil)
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
        let service = model.serviceLocation()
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
        model.server?.stop()
        model.server = nil
        model.endpoint = nil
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
            try await connectService(service, id: id)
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
        case .stopLive(let graceful, let then):
            await stopLive(graceful: graceful)
            model.stepRecording(.finishStop(then))
        case .restartService(let reason):
            await restartService(after: reason)
        case .recycleService:
            model.server?.stop()
            model.server = nil
            model.endpoint = nil
        }
    }

    /// Поднимает сервис и сокет для подключения `id` и направляет в него звук.
    private func connectService(_ service: ServiceLocation, id: Int) async throws {
        _ = service
        let endpoint = try await model.ensureService()
        guard id == model.connection else { throw CancellationError() }
        let socket = SubtitleSocket(
            port: endpoint.wsPort,
            token: endpoint.token,
            onSubtitle: { [weak self] subtitle in
                self?.model.received(subtitle)
            },
            onDrop: { [weak self] seconds in
                self?.model.droppedSeconds += seconds
            },
            onFailure: { [weak self] message in
                Task { await self?.serviceFailed(message, connection: id) }
            })
        model.socket = socket
        model.relay.attach(socket)
        socket.connect()
    }

    /// Фаза меняется на `.stopping` до первого `await`, поэтому второй сбой или «Стоп» не запустят остановку повторно.
    private func liveFailed(_ message: String) async {
        let step = model.stepRecording(.rememberFailure(message))
        await perform(step.effect)
    }

    /// `graceful`: звук уже остановлен, но сервис ещё отдаёт последние фразы, и они попадают в файл до закрытия.
    private func stopLive(graceful: Bool) async {
        model.stepRecording(.beginStopping)
        model.connection += 1
        model.relay.attach(nil)
        await capture.stopStreaming()
        if graceful {
            await model.socket?.finish()
        }
        model.socket?.close()
        model.socket = nil
        model.subtitlePanel.hide()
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
