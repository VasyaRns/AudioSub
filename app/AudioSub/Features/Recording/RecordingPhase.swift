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

struct RecordingSnapshot: Equatable {
    var phase: Phase
    var startCancelled: Bool
    var liveFailure: String?
    var restartAfterStop: Bool
    var isImporting: Bool

    init(
        phase: Phase,
        startCancelled: Bool = false,
        liveFailure: String? = nil,
        restartAfterStop: Bool = false,
        isImporting: Bool = false
    ) {
        self.phase = phase
        self.startCancelled = startCancelled
        self.liveFailure = liveFailure
        self.restartAfterStop = restartAfterStop
        self.isImporting = isImporting
    }

    var isBusy: Bool {
        if isImporting { return true }
        switch phase {
        case .installing, .startingLive, .live, .restarting, .stopping:
            return true
        case .idle, .failed:
            return false
        }
    }
}

enum StartAbort: Equatable {
    case cancelled
    case denied(String)
    case failed(String)
}

enum StopFinish: Equatable {
    /// После хвоста: `.failed`, если за время остановки пришла ошибка, иначе `.idle`.
    case useLiveFailure
    case forceIdle
    case forceFailed(String)
    /// Фаза остаётся `.stopping`: так `quit` не делает вид, что сессия уже закрыта.
    case unchanged
}

enum RecordingEffect: Equatable {
    case none
    /// Сначала `stopLive`, потом `finishStop`. Процесс `serve` этим эффектом не гасится.
    case stopLive(graceful: Bool, then: StopFinish)
    /// Падение в `.live` не переводит фазу в `.idle` само: дальше решает перезапуск.
    case restartService(reason: String)
    /// Запись уже не идёт, отложенный перезапуск может остановить процесс.
    case recycleService
    /// `stopLive` уже ждёт хвост. Второй раз его не запускать: координатор дождётся того же flush.
    case joinStop
}

enum RecordingEvent: Equatable {
    case rejectStart(message: String, canOpenSettings: Bool)
    case beginStart
    case becameLive
    case abortStart(StartAbort)
    case requestStop
    case finishStop(StopFinish)
    case beginStopping
    case rememberFailure(String)
    case beginRestart(attempt: Int, reason: String)
    case requestQuit
    case deferServiceRestart
    case serviceFailed(message: String)
    case beginInstall(InstallProgress)
    case updateInstall(InstallProgress)
    case finishInstall
    case failInstall(message: String)
    case failFolder(message: String)
}

struct RecordingStep: Equatable {
    var snapshot: RecordingSnapshot
    var effect: RecordingEffect
    /// `true` только когда сценарий гасит `serve`: выход и отложенный перезапуск в простое.
    /// «Стоп» записи этого не делает — дашборд продолжает ходить в HTTP.
    var stopsServiceProcess: Bool
}

func recordingTransition(_ state: RecordingSnapshot, _ event: RecordingEvent) -> RecordingStep {
    switch event {
    case .rejectStart(let message, let canOpenSettings):
        guard !state.isBusy else { return unchanged(state) }
        var next = state
        next.phase = .failed(message: message, canOpenSettings: canOpenSettings)
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .beginStart:
        guard !state.isBusy else { return unchanged(state) }
        var next = state
        next.phase = .startingLive
        next.liveFailure = nil
        next.startCancelled = false
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .becameLive:
        switch state.phase {
        case .startingLive:
            guard !state.startCancelled, state.liveFailure == nil else { return unchanged(state) }
            var next = state
            next.phase = .live
            return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)
        case .restarting:
            var next = state
            next.phase = .live
            return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)
        case .idle, .failed, .installing, .live, .stopping:
            return unchanged(state)
        }

    case .abortStart(let reason):
        var next = state
        switch reason {
        case .cancelled:
            next.phase = .idle
        case .denied(let message):
            next.phase = .failed(message: message, canOpenSettings: true)
        case .failed(let message):
            next.phase = .failed(message: message, canOpenSettings: false)
        }
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .requestStop:
        switch state.phase {
        case .startingLive:
            var next = state
            next.startCancelled = true
            return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)
        case .live:
            var next = state
            next.liveFailure = nil
            return RecordingStep(
                snapshot: next,
                effect: .stopLive(graceful: true, then: .useLiveFailure),
                stopsServiceProcess: false)
        case .restarting:
            return RecordingStep(
                snapshot: state,
                effect: .stopLive(graceful: false, then: .forceIdle),
                stopsServiceProcess: false)
        case .idle, .failed, .installing, .stopping:
            return unchanged(state)
        }

    case .finishStop(let how):
        guard case .stopping = state.phase else { return unchanged(state) }
        var next = state
        switch how {
        case .unchanged:
            break
        case .useLiveFailure:
            if let failure = state.liveFailure {
                next.phase = .failed(message: failure, canOpenSettings: false)
            } else {
                next.phase = .idle
            }
        case .forceIdle:
            next.phase = .idle
        case .forceFailed(let message):
            next.phase = .failed(message: message, canOpenSettings: false)
        }
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .beginStopping:
        var next = state
        next.phase = .stopping
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .rememberFailure(let message):
        switch state.phase {
        case .startingLive, .stopping:
            var next = state
            if next.liveFailure == nil {
                next.liveFailure = message
            }
            return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)
        case .live:
            return RecordingStep(
                snapshot: state,
                effect: .stopLive(graceful: true, then: .forceFailed(message)),
                stopsServiceProcess: false)
        case .restarting:
            return RecordingStep(
                snapshot: state,
                effect: .stopLive(graceful: false, then: .forceFailed(message)),
                stopsServiceProcess: false)
        case .idle, .failed, .installing:
            return unchanged(state)
        }

    case .beginRestart(let attempt, let reason):
        var next = state
        next.phase = .restarting(attempt: attempt, reason: reason)
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .requestQuit:
        let effect: RecordingEffect
        switch state.phase {
        case .live:
            effect = .stopLive(graceful: true, then: .unchanged)
        case .startingLive, .restarting:
            effect = .stopLive(graceful: false, then: .unchanged)
        case .stopping:
            effect = .joinStop
        case .idle, .failed, .installing:
            effect = .none
        }
        return RecordingStep(snapshot: state, effect: effect, stopsServiceProcess: true)

    case .deferServiceRestart:
        switch state.phase {
        case .installing, .startingLive, .live, .restarting, .stopping:
            var next = state
            next.restartAfterStop = true
            return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)
        case .idle, .failed:
            var next = state
            next.restartAfterStop = false
            return RecordingStep(snapshot: next, effect: .recycleService, stopsServiceProcess: true)
        }

    case .serviceFailed(let message):
        switch state.phase {
        case .live:
            return RecordingStep(
                snapshot: state,
                effect: .restartService(reason: message),
                stopsServiceProcess: false)
        case .restarting:
            return unchanged(state)
        case .idle, .failed, .installing, .startingLive, .stopping:
            return recordingTransition(state, .rememberFailure(message))
        }

    case .beginInstall(let progress):
        guard !state.isBusy else { return unchanged(state) }
        var next = state
        next.phase = .installing(progress)
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .updateInstall(let progress):
        guard case .installing = state.phase else { return unchanged(state) }
        var next = state
        next.phase = .installing(progress)
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .finishInstall:
        var next = state
        next.phase = .idle
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .failInstall(let message):
        var next = state
        next.phase = .failed(message: message, canOpenSettings: false)
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)

    case .failFolder(let message):
        guard !state.isBusy else { return unchanged(state) }
        var next = state
        next.phase = .failed(message: message, canOpenSettings: false)
        return RecordingStep(snapshot: next, effect: .none, stopsServiceProcess: false)
    }
}

private func unchanged(_ state: RecordingSnapshot) -> RecordingStep {
    RecordingStep(snapshot: state, effect: .none, stopsServiceProcess: false)
}
