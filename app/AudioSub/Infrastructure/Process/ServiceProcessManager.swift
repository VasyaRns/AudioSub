import Foundation

/// Порты, `serve`, остановка процесса и сверка `build`. Фазу записи не ставит.
/// `SubtitleServer` остаётся низкоуровневым процессом: это не переименование.
@MainActor
final class ServiceProcessManager {
    private(set) var endpoint: ServiceEndpoint?
    private var server: SubtitleServer?
    private var launching: Task<ServiceEndpoint, Error>?
    /// Сколько раз подряд сборка в /health не совпала с файлом. Дальше не крутим перезапуск.
    private var buildRestarts = 0

    /// Процесс умер сам, не через `stop()`.
    var onProcessExit: (@Sendable (String) -> Void)?
    var onEndpointChange: ((ServiceEndpoint?) -> Void)?

    var isServing: Bool {
        server?.isRunning == true && endpoint != nil
    }

    func stop() {
        launching?.cancel()
        launching = nil
        server?.stop()
        server = nil
        updateEndpoint(nil)
    }

    /// Поднимает `serve`, если его ещё нет. Повторный вызов во время загрузки ждёт тот же запуск.
    func ensure(service: ServiceLocation, modelStatus: ModelStatus, offline: Bool) async throws -> ServiceEndpoint {
        if let server, server.isRunning, let endpoint {
            return endpoint
        }
        if let launching {
            return try await launching.value
        }
        let task = Task { @MainActor in
            try await self.launch(service: service, modelStatus: modelStatus, offline: offline)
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

    /// `nil` — совпало, файла сборки нет, или лимит перезапусков уже выбран.
    /// Строка — причина; счётчик уже увеличен, даже если фаза сейчас перезапуск игнорирует.
    func noteBuild(reported: String?, service: ServiceLocation) -> String? {
        guard let expected = ServiceBuild.expected(at: service) else { return nil }
        guard reported != expected else {
            buildRestarts = 0
            return nil
        }
        guard buildRestarts < 2 else { return nil }
        buildRestarts += 1
        return "Сборка сервиса устарела: нужна \(expected)"
    }

    private func launch(service: ServiceLocation, modelStatus: ModelStatus, offline: Bool) async throws -> ServiceEndpoint {
        server?.stop()
        server = nil
        updateEndpoint(nil)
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
        let ports = try await server.start(service: service, httpPort: httpPort, offline: offline) { @Sendable [weak self, weak server] message in
            Task { @MainActor in
                guard let self, let server, self.server === server else { return }
                self.updateEndpoint(nil)
                self.onProcessExit?(message)
            }
        }
        if Task.isCancelled {
            if self.server === server {
                server.stop()
                self.server = nil
                updateEndpoint(nil)
            }
            throw CancellationError()
        }
        let endpoint = ServiceEndpoint(
            wsPort: ports.ws,
            httpBase: URL(string: "http://127.0.0.1:\(ports.http)")!,
            token: server.token)
        updateEndpoint(endpoint)
        return endpoint
    }

    private func updateEndpoint(_ endpoint: ServiceEndpoint?) {
        self.endpoint = endpoint
        onEndpointChange?(endpoint)
    }
}
