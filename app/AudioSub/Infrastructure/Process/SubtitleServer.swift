import Darwin
import Foundation

struct ServicePorts: Equatable {
    var ws: Int
    var http: Int
}


/// Долгоживущий `service.main serve`. Порт выбирает ОС (`--port 0`), сервис печатает его строкой JSON, когда модель загружена.
/// `Process` и продолжение старта живут под `NSLock`. Обработчики пайпа и завершения приходят с очереди Foundation, не из `Task`.
final class SubtitleServer: @unchecked Sendable {
    /// Без токена к порту на 127.0.0.1 мог бы подключиться любой локальный процесс, в том числе другого пользователя.
    let token = UUID().uuidString
    private let lock = NSLock()
    private var process: Process?
    private var input: Pipe?
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var lastErrorLine = ""
    private var ready: CheckedContinuation<ServicePorts, Error>?
    private var onExit: (@Sendable (String) -> Void)?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    /// `onExit` вызывается, если процесс умер после запуска сам, а не через `stop()`.
    func start(
        service: ServiceLocation,
        httpPort: Int,
        offline: Bool = false,
        onExit: @escaping @Sendable (String) -> Void
    ) async throws -> ServicePorts {
        var arguments = ["serve", "--port", "0", "--http-port", String(httpPort), "--exit-with-stdin"]
        if offline {
            arguments.append("--offline")
        }
        #if DEBUG
        arguments.append("--debug")
        #endif
        let process = try ServiceRunner.makeProcess(service: service, arguments: arguments)
        process.environment?["AUDIOSUB_TOKEN"] = token
        #if DEBUG
        process.environment?["AUDIOSUB_DEBUG_WAV"] = "/tmp/audiosub-live.wav"
        #endif
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        // Оба пайпа читаются всё время работы: заполненный буфер (~64 КБ) остановил бы Python на записи.
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeOutput(data)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeErrors(data)
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            let signaled = process.terminationReason == .uncaughtSignal
            let server = self
            // Последние байты stdout/stderr могут прийти в обработчики чуть позже сигнала о завершении.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                server?.finished(status: status, signaled: signaled)
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.process = process
            self.input = input
            self.onExit = onExit
            ready = continuation
            lock.unlock()
            do {
                try process.run()
            } catch {
                fail(ServiceFailure(message: error.localizedDescription))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) { [weak self] in
                self?.fail(ServiceFailure(message: "Сервис не запустился за 120 с"))
            }
        }
    }

    func stop() {
        lock.lock()
        let process = process
        let input = input
        onExit = nil
        self.process = nil
        self.input = nil
        lock.unlock()
        if let process, process.isRunning {
            process.terminate()
            // После перезапуска старый процесс не должен висеть рядом с новым, даже если SIGTERM не помог.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        try? input?.fileHandleForWriting.close()
    }

    private func fail(_ error: Error) {
        lock.lock()
        let continuation = ready
        ready = nil
        lock.unlock()
        guard let continuation else { return }
        stop()
        continuation.resume(throwing: error)
    }

    private func consumeOutput(_ data: Data) {
        lock.lock()
        guard ready != nil else {
            lock.unlock()
            return
        }
        stdoutBuffer.append(data)
        guard let newline = stdoutBuffer.lastIndex(of: UInt8(ascii: "\n")) else {
            lock.unlock()
            return
        }
        let lines = stdoutBuffer[..<newline].split(separator: UInt8(ascii: "\n"))
        stdoutBuffer.removeAll()
        lock.unlock()

        guard let line = lines.last else { return }
        let decoded = try? JSONDecoder().decode(ReadyLine.self, from: Data(line))
        if let decoded, decoded.ok, let port = decoded.port, let http = decoded.httpPort {
            lock.lock()
            let continuation = ready
            ready = nil
            lock.unlock()
            continuation?.resume(returning: ServicePorts(ws: port, http: http))
        } else {
            fail(ServiceFailure.explained(code: decoded?.error?.code, message: decoded?.error?.message ?? "Непонятный ответ сервиса"))
        }
    }

    /// Кусок из пайпа может оборваться посреди строки и даже посреди символа UTF-8, поэтому разбираются только целые строки.
    private func consumeErrors(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        stderrBuffer.append(data)
        if let newline = stderrBuffer.lastIndex(of: UInt8(ascii: "\n")) {
            if let line = Self.lastLine(stderrBuffer[..<newline]) {
                lastErrorLine = line
            }
            stderrBuffer = Data(stderrBuffer[stderrBuffer.index(after: newline)...])
        }
        if stderrBuffer.count > 4096 {
            stderrBuffer = Data(stderrBuffer.suffix(4096))
        }
    }

    private static func lastLine(_ data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        guard let line = text.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) }) else {
            return nil
        }
        return String(line.trimmingCharacters(in: .whitespaces).prefix(500))
    }

    private func finished(status: Int32, signaled: Bool) {
        lock.lock()
        if let tail = Self.lastLine(stderrBuffer) {
            lastErrorLine = tail
        }
        stderrBuffer = Data()
        let detail = lastErrorLine
        let exit = onExit
        onExit = nil
        process = nil
        input = nil
        lock.unlock()
        let message: String
        if signaled {
            message = "Сервис распознавания упал (сигнал \(status))" + (detail.isEmpty ? "" : ": \(detail)")
        } else if detail.isEmpty {
            message = "Сервис распознавания завершился с кодом \(status)"
        } else {
            message = "Сервис распознавания упал: \(detail)"
        }
        fail(ServiceFailure(message: message))
        exit?(message)
    }
}


private struct ReadyLine: Decodable {
    var ok: Bool
    var port: Int?
    var httpPort: Int?
    var error: ReadyError?

    enum CodingKeys: String, CodingKey {
        case ok, port, error
        case httpPort = "http_port"
    }
}

/// Короткий bind на 127.0.0.1:0. Порт отдаётся сервису как `--http-port`.
func freeLocalPort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw ServiceFailure(message: "Не удалось выбрать порт для HTTP")
    }
    defer { close(fd) }
    var reuse: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
            Darwin.bind(fd, pointer, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else {
        throw ServiceFailure(message: "Не удалось выбрать порт для HTTP")
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    var boundAddress = sockaddr_in()
    let named = withUnsafeMutablePointer(to: &boundAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
            getsockname(fd, pointer, &length)
        }
    }
    guard named == 0 else {
        throw ServiceFailure(message: "Не удалось выбрать порт для HTTP")
    }
    return Int(UInt16(bigEndian: boundAddress.sin_port))
}

private struct ReadyError: Decodable {
    var code: String?
    var message: String
}
