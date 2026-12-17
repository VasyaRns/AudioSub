import Foundation

enum ModelStatus: Equatable {
    case unknown
    case ready
    case failed(String)
}

/// Каталог моделей и установка. Фазу записи не меняет сам: просит сессию, которую наблюдают экраны.
@MainActor
final class ModelLibrary: ObservableObject {
    @Published private(set) var modelStatus: ModelStatus = .unknown
    @Published private(set) var models: [ModelInfo] = []
    @Published var selectedID = ""
    @Published private(set) var isImporting = false
    /// Нет Python сервиса или VAD в установке приложения.
    @Published private(set) var needsInstall = false
    /// «python|id» модели, которая уже загрузилась хотя бы раз.
    private var loadedModel: String?
    /// Ответ `refresh()` применяется, только если после него не начался другой запрос состояния модели.
    private var statusRequest = 0
    /// Идущая проверка с загрузкой весов. Не отменяется вместе с окном: её же ждут панель и повторное открытие.
    private var modelLoad: (key: String, task: Task<Void, Error>)?
    /// Сессия держит библиотеку. Ссылка слабая, чтобы не замкнуть пару.
    weak var session: CaptureModel?

    /// Встроенную модель «Установить» перекачивает по SHA256; для своей модели кнопка не поможет.
    var canRepairModel: Bool {
        if case .failed = modelStatus, selectedID == Pinned.modelID {
            return true
        }
        return false
    }

    func refresh() async {
        guard let session else { return }
        statusRequest += 1
        let request = statusRequest
        let service = session.serviceLocation()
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
            session.lastServiceAttempt = .distantPast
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

    func activate(_ id: String) async {
        guard let session, !id.isEmpty else { return }
        let service = session.serviceLocation()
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
            if !session.isLive {
                session.process.stop()
                session.lastServiceAttempt = .distantPast
                do {
                    _ = try await session.ensureService()
                    session.replaceServiceProblem(nil)
                } catch {
                    session.replaceServiceProblem(error.localizedDescription)
                }
            }
        } catch {
            modelStatus = .failed(error.localizedDescription)
        }
    }

    /// Скачивает и ставит всё нужное, затем регистрирует модель. Повторный запуск докачивает только недостающее.
    func install() async {
        guard let session, !session.isBusy else { return }
        guard let bundled = Bundle.main.url(forResource: "service", withExtension: nil) else {
            session.stepRecording(.failInstall(message: "В приложении нет исходников сервиса: пересоберите его."))
            return
        }
        let installation = Installation.standard
        session.stepRecording(.beginInstall(InstallProgress(title: "Готовлю установку")))
        do {
            try await Installer.install(into: installation, bundledService: bundled) { [weak session] progress in
                Task { @MainActor in
                    session?.stepRecording(.updateInstall(progress))
                }
            }
            session.stepRecording(.updateInstall(InstallProgress(title: "Проверяю модель")))
            try await ServiceRunner.add(
                directory: installation.model,
                model: Pinned.modelID,
                quantization: Pinned.quantization,
                service: .installed(installation))
            session.stepRecording(.finishInstall)
            await refresh()
        } catch {
            session.stepRecording(.failInstall(message: error.localizedDescription))
            await refresh()
        }
    }

    func importModel(at url: URL) async throws {
        guard let session else { return }
        isImporting = true
        defer { isImporting = false }
        try await ServiceRunner.importModel(directory: url, service: session.serviceLocation())
        await refresh()
        session.restartServiceIfIdle()
    }
}
