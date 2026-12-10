import CryptoKit
import Foundation

/// Всё, что ставит «Установить», лежит здесь, а не в бандле: бандл подписан и только для чтения.
struct Installation {
    let root: URL

    static let standard = Installation(
        root: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AudioSub", isDirectory: true))

    var uv: URL { root.appendingPathComponent("bin/uv") }
    var venv: URL { root.appendingPathComponent("venv", isDirectory: true) }
    var python: URL { venv.appendingPathComponent("bin/python") }
    /// venv/bin/python — симлинк сюда, каталог удалять нельзя.
    var pythonInstalls: URL { root.appendingPathComponent("python", isDirectory: true) }
    var cache: URL { root.appendingPathComponent("cache", isDirectory: true) }
    /// Путь по умолчанию, где его ищет `service.server.vad_path()`.
    var vad: URL { root.appendingPathComponent("silero_vad.onnx") }
    var model: URL { root.appendingPathComponent("models/\(Pinned.modelID)", isDirectory: true) }

    var isServiceInstalled: Bool { FileManager.default.isExecutableFile(atPath: python.path) }
}

struct RemoteFile {
    var name: String
    var url: URL
    var size: Int64
    var sha256: String
}

/// Версии и хеши закреплены: установка на любой машине даёт те же байты, что проверены здесь.
enum Pinned {
    static let uvVersion = "0.13.13"
    /// Совпадает с service/.python-version.
    static let pythonVersion = "3.12"
    static let modelID = "gigaam-v3-e2e-ctc"
    static let quantization = "int8"
    private static let modelRevision = "322c3b29492673eb7d0b434bfa9dfb8653e34d02"
    private static let vadRevision = "97001b57f56c1d04527594beeeafa6f5f21466dc"

    static var uvArchive: (file: RemoteFile, binaryPath: String) {
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        let sha = "9e859ab62a9ad9a37ad8f33bb6982fd1529f1d6cd166355b77eb30fec703a5e5"
        let size: Int64 = 14_775_736
        #else
        let triple = "x86_64-apple-darwin"
        let sha = "3d03adbdd9f943190a6cc21042396d084f5389a2f2fdeea947616ed8f39d90f5"
        let size: Int64 = 17_690_728
        #endif
        let file = RemoteFile(
            name: "uv \(uvVersion)",
            url: URL(string: "https://github.com/astral-sh/uv/releases/download/\(uvVersion)/uv-\(triple).tar.gz")!,
            size: size,
            sha256: sha)
        return (file, "uv-\(triple)/uv")
    }

    static let vad = RemoteFile(
        name: "Silero VAD",
        url: URL(string: "https://huggingface.co/istupakov/silero-vad-onnx/resolve/\(vadRevision)/silero_vad.onnx")!,
        size: 2_204_103,
        sha256: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")

    /// `config.json` обязателен: без него onnx-asr берёт препроцессор GigaAM v2, и признаки для v3 считаются неверно.
    static let modelFiles: [RemoteFile] = [
        ("v3_e2e_ctc.int8.onnx", 224_893_347, "2e3fcb7a7b66030336fd10c2fcfb033bd1dc7e1bf238fe5cfd83b1d0cfc9d28e"),
        ("v3_e2e_ctc_vocab.txt", 2_007, "142de7570b3de5b3035ce111a89c228e80e6085273731d944093ddf24fa539cd"),
        ("config.json", 135, "0641fcf73f4af791c73f05083e38a658ff5dcbee3534a0c61396c10f4b97f0fe"),
    ].map { name, size, sha in
        RemoteFile(
            name: name,
            url: URL(string: "https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/\(modelRevision)/\(name)")!,
            size: size,
            sha256: sha)
    }
}

struct InstallProgress: Equatable {
    var title: String
    var detail: String = ""
    /// `nil` — шаг без измеримого прогресса, например `uv sync`.
    var fraction: Double?
}

/// Шаги идемпотентны: файл с верным SHA256 не качается заново, поэтому «Установить» же и чинит установку.
enum Installer {
    private static let attempts = 3

    static func install(
        into installation: Installation,
        bundledService: URL,
        report: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: installation.root, withIntermediateDirectories: true)
        try await installUV(into: installation, report: report)
        try await syncService(into: installation, bundledService: bundledService, report: report)
        try await fetch(Pinned.vad, to: installation.vad, title: "Скачиваю Silero VAD", report: report)
        try FileManager.default.createDirectory(at: installation.model, withIntermediateDirectories: true)
        let total = Pinned.modelFiles.reduce(0) { $0 + $1.size }
        var done: Int64 = 0
        for file in Pinned.modelFiles {
            let offset = done
            try await fetch(file, to: installation.model.appendingPathComponent(file.name), title: "Скачиваю модель GigaAM v3") { progress in
                var overall = progress
                if let fraction = progress.fraction {
                    let bytes = offset + Int64(fraction * Double(file.size))
                    overall.fraction = Double(bytes) / Double(total)
                    overall.detail = "\(megabytes(bytes)) из \(megabytes(total)) МБ"
                }
                report(overall)
            }
            done += file.size
        }
    }

    private static func installUV(into installation: Installation, report: @escaping @Sendable (InstallProgress) -> Void) async throws {
        if FileManager.default.isExecutableFile(atPath: installation.uv.path),
           let version = try? await runTool(installation.uv, ["--version"], timeout: 30),
           version.status == 0, version.tail.last?.hasPrefix("uv \(Pinned.uvVersion) ") == true {
            return
        }
        let (archive, binaryPath) = Pinned.uvArchive
        let temporary = installation.root.appendingPathComponent("tmp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let tarball = temporary.appendingPathComponent("uv.tar.gz")
        try await fetch(archive, to: tarball, title: "Скачиваю uv", report: report)
        let untar = try await runTool(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", tarball.path, "-C", temporary.path], timeout: 60)
        guard untar.status == 0 else {
            throw ServiceFailure(message: "Не удалось распаковать uv: \(untar.tail.last ?? "код \(untar.status)")")
        }
        try FileManager.default.createDirectory(at: installation.uv.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: installation.uv.path) {
            try FileManager.default.removeItem(at: installation.uv)
        }
        try FileManager.default.moveItem(at: temporary.appendingPathComponent(binaryPath), to: installation.uv)
    }

    private static func syncService(
        into installation: Installation,
        bundledService: URL,
        report: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        let title = "Ставлю Python и библиотеки"
        report(InstallProgress(title: title, detail: "Первый раз — около 2 минут"))
        var environment = ProcessInfo.processInfo.environment
        environment["VIRTUAL_ENV"] = nil
        environment["UV_PROJECT_ENVIRONMENT"] = installation.venv.path
        environment["UV_CACHE_DIR"] = installation.cache.path
        environment["UV_PYTHON_INSTALL_DIR"] = installation.pythonInstalls.path
        environment["UV_PYTHON_DOWNLOADS"] = "automatic"
        // Чужие uv.toml пользователя не должны менять установку приложения.
        // Вместе с ними uv перестаёт читать .python-version, поэтому версия задана явно,
        // а --managed-python не даёт взять системный Python, под который у onnxruntime может не быть колеса.
        environment["UV_NO_CONFIG"] = "1"
        let result = try await runTool(
            installation.uv,
            [
                "sync", "--project", bundledService.path, "--frozen", "--no-dev", "--no-editable",
                "--python", Pinned.pythonVersion, "--managed-python",
            ],
            environment: environment,
            timeout: 20 * 60
        ) { line in
            report(InstallProgress(title: title, detail: line))
        }
        guard result.status == 0 else {
            let error = result.tail.last(where: { $0.hasPrefix("error:") }) ?? result.tail.last
            let reason = result.timedOut ? "не уложился в 20 минут" : (error ?? "код \(result.status)")
            throw ServiceFailure(message: "Не удалось поставить Python и библиотеки: \(reason)")
        }
    }

    private static func fetch(
        _ file: RemoteFile,
        to destination: URL,
        title: String,
        report: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        if (try? sha256(of: destination)) == file.sha256 {
            return
        }
        var lastError: Error?
        for attempt in 1...attempts {
            report(InstallProgress(title: title, detail: attempt > 1 ? "Попытка \(attempt) из \(attempts)" : "", fraction: 0))
            do {
                let partial = destination.appendingPathExtension("part")
                try await FileDownload(destination: partial) { written in
                    let fraction = min(1, Double(written) / Double(file.size))
                    report(InstallProgress(
                        title: title,
                        detail: "\(megabytes(written)) из \(megabytes(file.size)) МБ",
                        fraction: fraction))
                }.run(file.url)
                let actual = try sha256(of: partial)
                guard actual == file.sha256 else {
                    try? FileManager.default.removeItem(at: partial)
                    throw ServiceFailure(message: "контрольная сумма не совпала")
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: partial, to: destination)
                return
            } catch {
                lastError = error
            }
        }
        throw ServiceFailure(message: "Не удалось скачать \(file.name): \(lastError?.localizedDescription ?? "неизвестная ошибка")")
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func megabytes(_ bytes: Int64) -> String {
        String(format: "%.0f", Double(bytes) / 1_000_000)
    }

    struct ToolResult {
        var status: Int32
        var tail: [String]
        var timedOut: Bool
    }

    /// stdout и stderr идут в один пайп и читаются построчно, пока процесс работает.
    static func runTool(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval,
        onLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> ToolResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let (exited, exit) = AsyncStream.makeStream(of: Int32.self)
        process.terminationHandler = { process in
            exit.yield(process.terminationStatus)
            exit.finish()
        }
        try process.run()

        let watchdog = TimeoutFlag()
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, process.isRunning else { return }
            watchdog.set()
            process.terminate()
        }
        let reader = Task { () -> [String] in
            var tail: [String] = []
            for try await raw in pipe.fileHandleForReading.bytes.lines {
                let line = stripEscapes(raw)
                guard !line.isEmpty else { continue }
                tail.append(line)
                if tail.count > 20 {
                    tail.removeFirst()
                }
                onLine?(line)
            }
            return tail
        }
        var status: Int32 = -1
        for await value in exited {
            status = value
        }
        timer.cancel()
        let tail = (try? await reader.value) ?? []
        return ToolResult(status: status, tail: tail, timedOut: watchdog.isSet)
    }

    private static func stripEscapes(_ line: String) -> String {
        line.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// URLSession удаляет временный файл сразу после `didFinishDownloadingTo`, поэтому он переносится прямо там.
private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    init(destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func run(_ url: URL) async throws {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        // Сессия держит делегат, пока её не инвалидируют.
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw ServiceFailure(message: "сервер ответил \(http.statusCode)")
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.lock()
            moveError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        let failure = error ?? moveError
        lock.unlock()
        if let failure {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume()
        }
    }
}
