import Foundation

struct ServiceEndpoint: Equatable {
    var wsPort: Int
    var httpBase: URL
    var token: String

    /// Клиент этого процесса. Экраны не собирают адрес и токен сами.
    func client() -> ServiceAPI {
        ServiceAPI(base: httpBase, token: token)
    }
}

struct ServiceHealth: Decodable {
    var permission: Bool?
    var audio: Bool
    var levelDb: Double?
    var modelLoaded: Bool
    var modelId: String?
    var diskFreeBytes: Int
    var version: String
    /// Сборка сервиса из `service/build_id.py`. Нет поля — процесс старый, его надо перезапустить.
    var build: String?
    var cpuPercent: Double?
    var memoryBytes: Int?
}

struct ServiceStats: Decodable {
    struct Bucket: Decodable {
        var durationS: Int
        var phrases: Int
        var words: Int
        var sessions: Int
    }

    struct Day: Decodable {
        var date: String
        var durationS: Int
        var phrases: Int
        var words: Int
        var sessions: Int
    }

    struct Latency: Decodable {
        var p50: Int?
        var p95: Int?
    }

    var today: Bucket
    var yesterday: Bucket
    var days: [Day]
    var latencyMs: Latency
}

struct ServiceSession: Decodable, Identifiable, Equatable {
    var id: String
    var name: String
    var startedAt: String
    var durationS: Int
    var phrases: Int
    var words: Int
    var modelId: String?
    var active: Bool
}

struct ServicePhrase: Decodable, Equatable {
    var n: Int
    var ts: String
    var startMs: Int
    var endMs: Int
    var text: String
}

struct ServiceSessionDetail: Decodable, Equatable {
    var session: ServiceSession
    var phrases: [ServicePhrase]
}

struct SearchHit: Decodable, Equatable {
    var sessionId: String
    var phraseNs: [Int]
}

struct ModelInspection: Decodable, Equatable {
    var repo: String
    var revision: String
    var license: String
    var noncommercial: Bool
    var language: String
    var supported: Bool
    var format: String?
    var message: String
    var quantization: String?
    var sizeBytes: Int
    var fileCount: Int
}

private struct DownloadEvent: Decodable {
    var event: String
    var received: Int?
    var total: Int?
    var message: String?
}

private struct APIErrorBody: Decodable {
    struct Detail: Decodable {
        var message: String
    }

    var error: Detail?
}

struct ServiceAPI {
    var base: URL
    var token: String

    func health() async throws -> ServiceHealth {
        try await get("/health")
    }

    func settings() async throws -> SettingsDocument {
        try SettingsDocument.decode(try await bytes("/settings"))
    }

    func saveSettings(_ document: SettingsDocument) async throws -> SettingsDocument {
        var request = try makeRequest("/settings", timeout: 5)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try SettingsDocument.encode(document)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw failure(data, status: status)
        }
        return try SettingsDocument.decode(data)
    }

    func stats(days: Int) async throws -> ServiceStats {
        try await get("/stats", query: [URLQueryItem(name: "days", value: String(days))])
    }

    func sessions(from: String?, to: String?) async throws -> [ServiceSession] {
        var query: [URLQueryItem] = []
        if let from { query.append(URLQueryItem(name: "from", value: from)) }
        if let to { query.append(URLQueryItem(name: "to", value: to)) }
        return try await get("/sessions", query: query)
    }

    func session(_ id: String) async throws -> ServiceSessionDetail {
        try await get("/sessions/\(id)")
    }

    func search(_ query: String) async throws -> [SearchHit] {
        try await get("/search", query: [URLQueryItem(name: "q", value: query)])
    }

    func inspectModel(url: String, token: String) async throws -> ModelInspection {
        try decodeModel(try await post("/models/inspect", ["url": url, "token": token], timeout: 30))
    }

    func checkModelUpdates(token: String) async throws {
        _ = try await post("/models/check-updates", ["token": token], timeout: 60)
    }

    /// Поток SSE. Отмена задачи закрывает соединение, сервис бросает недокачанный файл.
    func downloadModel(
        url: String,
        revision: String,
        token: String,
        onProgress: @escaping @MainActor (Int, Int) -> Void
    ) async throws {
        var request = try makeRequest("/models/download", timeout: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "url": url,
            "revision": revision,
            "token": token,
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
            }
            throw failure(data, status: status)
        }
        var finished = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: ") else { continue }
            let payload = Data(line.dropFirst(6).utf8)
            let event = try JSONDecoder().decode(DownloadEvent.self, from: payload)
            switch event.event {
            case "progress":
                let received = event.received ?? 0
                let total = event.total ?? 0
                await onProgress(received, total)
            case "done":
                finished = true
            case "error":
                throw ServiceFailure(message: event.message ?? "Загрузка не удалась")
            default:
                break
            }
        }
        if !finished {
            throw ServiceFailure(message: "Загрузка прервалась")
        }
    }

    /// Тело — сам markdown, не JSON.
    func raw(_ id: String) async throws -> String {
        let data = try await bytes("/sessions/\(id)/raw")
        guard let text = String(data: data, encoding: .utf8) else {
            throw ServiceFailure(message: "Непонятный ответ сервиса")
        }
        return text
    }

    private func post(_ path: String, _ body: [String: String], timeout: TimeInterval) async throws -> Data {
        var request = try makeRequest(path, timeout: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw failure(data, status: status)
        }
        return data
    }

    private func makeRequest(_ path: String, timeout: TimeInterval) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw ServiceFailure(message: "Некорректный адрес сервиса")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func decodeModel<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw ServiceFailure(message: "Непонятный ответ сервиса")
        }
    }

    private func failure(_ data: Data, status: Int) -> ServiceFailure {
        if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data),
           let message = body.error?.message, !message.isEmpty {
            return ServiceFailure(message: message)
        }
        return ServiceFailure(message: "Сервис ответил \(status)")
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let data = try await bytes(path, query: query)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw ServiceFailure(message: "Непонятный ответ сервиса")
        }
    }

    private func bytes(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        guard let relative = URL(string: path, relativeTo: base)?.absoluteURL,
              var components = URLComponents(url: relative, resolvingAgainstBaseURL: false) else {
            throw ServiceFailure(message: "Некорректный адрес сервиса")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw ServiceFailure(message: "Некорректный адрес сервиса")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw failure(data, status: status)
        }
        return data
    }
}
