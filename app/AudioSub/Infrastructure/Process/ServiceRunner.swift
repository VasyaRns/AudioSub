import Foundation
import os

struct ServiceFailure: LocalizedError {
    var message: String

    var errorDescription: String? { message }

    /// Текст сервиса точно называет причину, но не говорит, что делать; подсказка зависит от кода.
    static func explained(code: String?, message: String) -> ServiceFailure {
        switch code {
        case "no_active_model", "unknown_model":
            return ServiceFailure(message: "Нет модели. Нажмите «Установить».")
        case "model_dir_missing":
            return ServiceFailure(message: "\(message). Нажмите «Установить», чтобы скачать модель заново.")
        case "model_load_failed":
            return ServiceFailure(message: "Модель не загрузилась: \(message)")
        case "vad_missing":
            return ServiceFailure(message: "\(message). Нажмите «Установить».")
        default:
            return ServiceFailure(message: message)
        }
    }
}

/// Откуда запускается Python сервиса: установка из «Установить» или папка `service` для разработки.
struct ServiceLocation {
    var python: URL
    var workingDirectory: URL
    /// Что сказать, если Python на месте нет.
    var missingHint: String

    static func installed(_ installation: Installation) -> ServiceLocation {
        ServiceLocation(
            python: installation.python,
            workingDirectory: installation.root,
            missingHint: "Сервис не установлен. Нажмите «Установить».")
    }

    static func development(_ directory: URL) -> ServiceLocation {
        ServiceLocation(
            python: directory.appendingPathComponent(".venv/bin/python"),
            workingDirectory: directory,
            missingHint: "В папке service выполните `uv sync`")
    }
}

struct ModelInfo: Decodable, Identifiable, Equatable {
    var id: String
    var path: String
    var active: Bool
    var exists: Bool
    var kind: String?
    var language: String?
    var name: String?
    var quantization: String?
    var sizeBytes: Int?
    var speed: Int?
    var update: Bool?
    var license: String?

    enum CodingKeys: String, CodingKey {
        case id, path, active, exists, kind, language, name, quantization, speed, update, license
        case sizeBytes = "size_bytes"
    }
}

struct ModelList: Equatable {
    var active: String
    var models: [ModelInfo]
}

extension ModelInfo {
    /// Имя на панели, в настройках и в строке дашборда. Встроенная модель называется как на макете.
    var displayName: String {
        Self.title(id: id, name: name)
    }

    static func title(id: String, name: String? = nil) -> String {
        if let name, !name.isEmpty { return name }
        if id == Pinned.modelID { return "GigaAM v3 e2e CTC" }
        return id
    }
}

/// Строка `BUILD` из исходников, которые подхватит следующий запуск. Уже живой процесс её не перечитывает.
enum ServiceBuild {
    static func expected(at service: ServiceLocation) -> String? {
        guard let text = buildSource(at: service) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("BUILD") else { continue }
            guard let open = trimmed.firstIndex(of: "\"") else { continue }
            let rest = trimmed[trimmed.index(after: open)...]
            guard let close = rest.firstIndex(of: "\"") else { continue }
            let value = String(rest[..<close])
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// В разработке файл лежит в `src/`. Установленный пакет скопирован в site-packages, исходников рядом нет.
    private static func buildSource(at service: ServiceLocation) -> String? {
        let dev = service.workingDirectory.appendingPathComponent("src/service/build_id.py")
        if let text = try? String(contentsOf: dev, encoding: .utf8) {
            return text
        }
        // bin/python — симлинк наружу venv. Каталог берём по пути ссылки, не по её цели.
        let lib = service.python
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("lib", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: lib.path) else {
            return nil
        }
        for name in names where name.hasPrefix("python3.") {
            let file = lib
                .appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("site-packages/service/build_id.py")
            if let text = try? String(contentsOf: file, encoding: .utf8) {
                return text
            }
        }
        return nil
    }
}

enum ServiceRunner {
    static func list(service: ServiceLocation) async throws -> ModelList {
        let data = try await execute(service: service, arguments: ["models", "list"])
        let body = try decode(ListBody.self, from: data)
        return ModelList(active: body.active, models: body.models)
    }

    static func use(id: String, service: ServiceLocation) async throws {
        _ = try await execute(service: service, arguments: ["models", "use", id])
    }

    static func add(directory: URL, model: String, quantization: String?, service: ServiceLocation) async throws {
        var arguments = ["models", "add", "--path", directory.path, "--model", model]
        if let quantization {
            arguments += ["--quantization", quantization]
        }
        _ = try await execute(service: service, arguments: arguments)
    }

    static func importModel(directory: URL, service: ServiceLocation) async throws {
        _ = try await execute(service: service, arguments: ["models", "import", "--path", directory.path])
    }

    /// Без `load` проверяется только наличие файлов, с `load` модель реально загружается.
    static func check(load: Bool = false, service: ServiceLocation) async throws {
        _ = try await execute(service: service, arguments: ["models", "check"] + (load ? ["--load"] : []))
    }

    private static func execute(service: ServiceLocation, arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            Thread {
                do {
                    continuation.resume(returning: try run(service: service, arguments: arguments))
                } catch {
                    continuation.resume(throwing: error)
                }
            }.start()
        }
    }

    static func makeProcess(service: ServiceLocation, arguments: [String]) throws -> Process {
        guard FileManager.default.isExecutableFile(atPath: service.python.path) else {
            throw ServiceFailure(message: service.missingHint)
        }

        let process = Process()
        process.executableURL = service.python
        process.arguments = ["-m", "service.main"] + arguments + ["--json"]
        process.currentDirectoryURL = service.workingDirectory
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_OFFLINE"] = "1"
        process.environment = environment
        return process
    }

    /// stdout и stderr читаются, пока процесс ещё идёт: иначе запись больше буфера пайпа блокирует обе стороны.
    private static func run(service: ServiceLocation, arguments: [String]) throws -> Data {
        let process = try makeProcess(service: service, arguments: arguments)
        // stdin открыт, пока жив AudioSub: если приложение убьют, сервис увидит EOF и выйдет, а не доработает сиротой.
        let input = Pipe()
        process.standardInput = input
        process.environment?["AUDIOSUB_EXIT_WITH_STDIN"] = "1"
        defer { try? input.fileHandleForWriting.close() }

        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        let outputBuffer = OSAllocatedUnfairLock(initialState: Data())
        let errorBuffer = OSAllocatedUnfairLock(initialState: Data())
        let outputHandle = output.fileHandleForReading
        let errorHandle = error.fileHandleForReading
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let data = outputHandle.readDataToEndOfFile()
            outputBuffer.withLock { $0 = data }
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            let data = errorHandle.readDataToEndOfFile()
            errorBuffer.withLock { $0 = data }
            group.leave()
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            outputHandle.closeFile()
            errorHandle.closeFile()
            group.wait()
            throw ServiceFailure(message: error.localizedDescription)
        }

        // Пайп может держать открытым внук процесса; тогда чтение не кончится, и ждать его вечно нельзя.
        let pipesTimeout = DispatchTimeInterval.seconds(5)
        if finished.wait(timeout: .now() + 120) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                finished.wait()
            }
            _ = group.wait(timeout: .now() + pipesTimeout)
            throw ServiceFailure(message: "Сервис не ответил")
        }
        if group.wait(timeout: .now() + pipesTimeout) == .timedOut {
            throw ServiceFailure(message: "Сервис завершился, но не закрыл вывод")
        }
        return try payload(stdout: outputBuffer.withLock { $0 }, stderr: errorBuffer.withLock { $0 })
    }

    private static func payload(stdout: Data, stderr: Data) throws -> Data {
        let text = String(data: stdout, encoding: .utf8) ?? ""
        guard let line = text.split(whereSeparator: \.isNewline).last.map(String.init),
              let data = line.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        else {
            let stderrText = String(data: stderr, encoding: .utf8) ?? ""
            let line = stderrText.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            throw ServiceFailure(message: line.isEmpty ? "Сервис завершился с ошибкой" : line)
        }
        if !envelope.ok {
            throw ServiceFailure.explained(code: envelope.error?.code, message: envelope.error?.message ?? "Ошибка сервиса")
        }
        return data
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ServiceFailure(message: "Непонятный ответ сервиса")
        }
    }
}

private struct Envelope: Decodable {
    var ok: Bool
    var error: APIError?
}

private struct APIError: Decodable {
    var code: String
    var message: String
}

private struct ListBody: Decodable {
    var active: String
    var models: [ModelInfo]
}
