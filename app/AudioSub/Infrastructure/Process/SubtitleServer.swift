import Darwin
import Foundation
import os

struct ServicePorts: Equatable {
    var ws: Int
    var http: Int
}


/// `Process` и `CheckedContinuation` не `Sendable`. Они живут внутри замка, сам сервер компилятор проверяет.
private struct ServerState {
    var process: Process?
    var input: Pipe?
    var stdoutBuffer = Data()
    var stderrBuffer = Data()
    var lastErrorLine = ""
    var ready: CheckedContinuation<ServicePorts, Error>?
    var onExit: (@Sendable (String) -> Void)?
}

/// Долгоживущий `service.main serve`. Порт выбирает ОС (`--port 0`), сервис печатает его строкой JSON, когда модель загружена.
/// Обработчики пайпа и завершения приходят с очереди Foundation, не из `Task`.
final class SubtitleServer: Sendable {
    /// Без токена к порту на 127.0.0.1 мог бы подключиться любой локальный процесс, в том числе другого пользователя.
    let token = UUID().uuidString
    private let box = OSAllocatedUnfairLock(uncheckedState: ServerState())

    var isRunning: Bool {
        box.withLockUnchecked { $0.process?.isRunning ?? false }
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
            box.withLockUnchecked { state in
                state.process = process
                state.input = input
                state.onExit = onExit
                state.ready = continuation
            }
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
        let (process, input) = box.withLockUnchecked { state -> (Process?, Pipe?) in
            let process = state.process
            let input = state.input
            state.onExit = nil
            state.process = nil
            state.input = nil
            return (process, input)
        }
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
        let continuation = box.withLockUnchecked { state -> CheckedContinuation<ServicePorts, Error>? in
            let continuation = state.ready
            state.ready = nil
            return continuation
        }
        guard let continuation else { return }
        stop()
        continuation.resume(throwing: error)
    }

    private func consumeOutput(_ data: Data) {
        let lines: [Data.SubSequence]? = box.withLockUnchecked { state in
            guard state.ready != nil else { return nil }
            state.stdoutBuffer.append(data)
            guard let newline = state.stdoutBuffer.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
            let lines = state.stdoutBuffer[..<newline].split(separator: UInt8(ascii: "\n"))
            state.stdoutBuffer.removeAll()
            return lines
        }
        guard let lines, let line = lines.last else { return }
        let decoded = try? JSONDecoder().decode(ReadyLine.self, from: Data(line))
        if let decoded, decoded.ok, let port = decoded.port, let http = decoded.httpPort {
            let continuation = box.withLockUnchecked { state -> CheckedContinuation<ServicePorts, Error>? in
                let continuation = state.ready
                state.ready = nil
                return continuation
            }
            continuation?.resume(returning: ServicePorts(ws: port, http: http))
        } else {
            fail(ServiceFailure.explained(code: decoded?.error?.code, message: decoded?.error?.message ?? "Непонятный ответ сервиса"))
        }
    }

    /// Кусок из пайпа может оборваться посреди строки и даже посреди символа UTF-8, поэтому разбираются только целые строки.
    private func consumeErrors(_ data: Data) {
        box.withLockUnchecked { state in
            state.stderrBuffer.append(data)
            if let newline = state.stderrBuffer.lastIndex(of: UInt8(ascii: "\n")) {
                if let line = Self.lastLine(state.stderrBuffer[..<newline]) {
                    state.lastErrorLine = line
                }
                state.stderrBuffer = Data(state.stderrBuffer[state.stderrBuffer.index(after: newline)...])
            }
            if state.stderrBuffer.count > 4096 {
                state.stderrBuffer = Data(state.stderrBuffer.suffix(4096))
            }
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
        let (detail, exit) = box.withLockUnchecked { state -> (String, (@Sendable (String) -> Void)?) in
            if let tail = Self.lastLine(state.stderrBuffer) {
                state.lastErrorLine = tail
            }
            state.stderrBuffer = Data()
            let detail = state.lastErrorLine
            let exit = state.onExit
            state.onExit = nil
            state.process = nil
            state.input = nil
            return (detail, exit)
        }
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
