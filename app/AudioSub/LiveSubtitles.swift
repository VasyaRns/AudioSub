import Darwin
import Foundation

struct ServicePorts: Equatable {
    var ws: Int
    var http: Int
}

struct Subtitle: Decodable, Equatable {
    var id: Int
    var start: Double
    var end: Double
    var text: String
    /// Промежуточная гипотеза ещё открытой фразы. В файле её нет, финал приходит с тем же `id` без флага.
    var partial: Bool

    enum CodingKeys: String, CodingKey {
        case id, start, end, text, partial
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        start = try container.decode(Double.self, forKey: .start)
        end = try container.decode(Double.self, forKey: .end)
        text = try container.decode(String.self, forKey: .text)
        partial = try container.decodeIfPresent(Bool.self, forKey: .partial) ?? false
    }
}

/// Долгоживущий `service.main serve`. Порт выбирает ОС (`--port 0`), сервис печатает его строкой JSON, когда модель загружена.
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
    private var onExit: ((String) -> Void)?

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
        onExit: @escaping (String) -> Void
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
            // Последние байты stdout/stderr могут прийти в обработчики чуть позже сигнала о завершении.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self?.finished(status: status, signaled: signaled)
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

/// WebSocket к сервису: звук уходит кадрами по 30 мс, ответы приходят JSON-строками.
final class SubtitleSocket: @unchecked Sendable {
    static let frameBytes = WAVWriter.sampleRate * 30 / 1000 * MemoryLayout<Int16>.size
    /// Около 3 с звука. Если сервис не успевает, старые кадры выбрасываются, а не копятся в памяти.
    private static let queuedFrames = 100
    /// Хвост после «Стоп»: последняя фраза до 12 с. Если сервис завис, сессия всё равно закрывается.
    private static let finishTimeout: UInt64 = 15_000_000_000
    /// Проверка здоровья: процесс может быть жив, но не отвечать, например если завис интерпретатор.
    /// При перегрузке сервис перестаёт читать сокет, и ping тоже ждёт; 10 с отделяют «медленно» от «завис».
    private static let pingInterval: UInt64 = 5_000_000_000
    private static let pingTimeout: TimeInterval = 10

    private enum State {
        case open
        /// Кадры больше не принимаются, ждём последние фразы и закрытие от сервиса.
        case finishing
        case closed
    }

    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let frames: AsyncStream<Data>
    private let framesContinuation: AsyncStream<Data>.Continuation
    private let onSubtitle: @MainActor (Subtitle) -> Void
    private let onDrop: @MainActor (TimeInterval) -> Void
    private let onFailure: @MainActor (String) -> Void
    private let lock = NSLock()
    private var pending = Data()
    private var state = State.open
    private var droppedFrames = 0
    private var reportedFrames = 0
    private var lastDropReport = Date.distantPast
    private var sendTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    /// `onDrop` получает, сколько секунд звука выброшено с прошлого вызова; не чаще раза в секунду.
    init(
        port: Int,
        token: String,
        onSubtitle: @escaping @MainActor (Subtitle) -> Void,
        onDrop: @escaping @MainActor (TimeInterval) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        task = session.webSocketTask(with: request)
        (frames, framesContinuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(Self.queuedFrames))
        self.onSubtitle = onSubtitle
        self.onDrop = onDrop
        self.onFailure = onFailure
    }

    func connect() {
        task.resume()
        let task = task
        let frames = frames
        sendTask = Task { [weak self] in
            do {
                for await frame in frames {
                    try await task.send(.data(frame))
                }
                // Поток кадров кончается в finish() или при закрытии; во втором случае задача уже отменена.
                guard !Task.isCancelled else { return }
                try await task.send(.string("end"))
            } catch {
                await self?.failed(error)
            }
        }
        receiveTask = Task { [weak self] in
            let decoder = JSONDecoder()
            do {
                while !Task.isCancelled {
                    let message = try await task.receive()
                    guard case .string(let text) = message,
                          let subtitle = try? decoder.decode(Subtitle.self, from: Data(text.utf8))
                    else {
                        throw ServiceFailure(message: "непонятный ответ сервиса")
                    }
                    guard let self else { return }
                    await self.onSubtitle(subtitle)
                }
            } catch {
                await self?.failed(error)
            }
        }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pingInterval)
                guard !Task.isCancelled, let self, self.isOpen() else { return }
                if await !self.ping() {
                    await self.failed(ServiceFailure(message: "сервис не отвечает"))
                    return
                }
            }
        }
    }

    /// Обработчик pong может не вызваться вовсе, если сервис завис, поэтому ответ ждётся не дольше `pingTimeout`.
    private func ping() async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = OnceAnswer(continuation)
            task.sendPing { error in answer.resume(error == nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.pingTimeout) { answer.resume(false) }
        }
    }

    private func isOpen() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .open
    }

    /// Вызывается с очереди захвата; режет произвольные куски на кадры ровно по 30 мс.
    func push(_ chunk: Data) {
        lock.lock()
        guard state == .open else {
            lock.unlock()
            return
        }
        pending.append(chunk)
        var offset = pending.startIndex
        var dropped = 0
        while pending.endIndex - offset >= Self.frameBytes {
            if case .dropped = framesContinuation.yield(pending.subdata(in: offset..<offset + Self.frameBytes)) {
                dropped += 1
            }
            offset += Self.frameBytes
        }
        if offset != pending.startIndex {
            pending = pending.subdata(in: offset..<pending.endIndex)
        }
        var report: TimeInterval?
        if dropped > 0 {
            droppedFrames += dropped
            let now = Date()
            if now.timeIntervalSince(lastDropReport) >= 1 {
                lastDropReport = now
                report = Double(droppedFrames - reportedFrames) * 0.03
                reportedFrames = droppedFrames
            }
        }
        lock.unlock()
        if let report {
            let onDrop = onDrop
            Task { @MainActor in onDrop(report) }
        }
    }

    /// Досылает очередь кадров, просит сервис дораспознать хвост и ждёт, пока он отдаст последние фразы и закроет соединение.
    func finish() async {
        guard beginFinishing() else { return }
        framesContinuation.finish()
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.finishTimeout)
            guard !Task.isCancelled else { return }
            self?.close()
        }
        await receiveTask?.value
        timeout.cancel()
        close()
    }

    func close() {
        guard markClosed() != .closed else { return }
        shutDown()
    }

    private func beginFinishing() -> Bool {
        lock.lock()
        guard state == .open else {
            lock.unlock()
            return false
        }
        state = .finishing
        let tail = pending
        pending = Data()
        lock.unlock()
        // Неполный кадр короче 30 мс тоже уходит: иначе последнее слово обрезается на остановке.
        if !tail.isEmpty {
            _ = framesContinuation.yield(tail)
        }
        return true
    }

    /// Возвращает прежнее состояние.
    private func markClosed() -> State {
        lock.lock()
        defer { lock.unlock() }
        let previous = state
        state = .closed
        pending = Data()
        return previous
    }

    private func shutDown() {
        framesContinuation.finish()
        sendTask?.cancel()
        receiveTask?.cancel()
        pingTask?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    /// Во время `finish()` закрытие соединения сервисом — нормальный конец, а не сбой.
    private func failed(_ error: Error) async {
        let previous = markClosed()
        guard previous != .closed else { return }
        shutDown()
        if previous == .open {
            await onFailure("Связь с сервисом прервалась: \(error.localizedDescription)")
        }
    }
}

/// Звук идёт с очереди захвата в текущий сокет. При перезапуске сервиса сокет меняется, а поток захвата остаётся тем же.
final class AudioRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var socket: SubtitleSocket?

    func attach(_ socket: SubtitleSocket?) {
        lock.lock()
        self.socket = socket
        lock.unlock()
    }

    /// Пик кадра 0…1. Дашборд рисует индикатор, не дожидаясь опроса /health.
    var onLevel: ((Float) -> Void)?

    func push(_ data: Data) {
        lock.lock()
        let socket = socket
        let onLevel = onLevel
        lock.unlock()
        socket?.push(data)
        onLevel?(Self.peak(data))
    }

    private static func peak(_ data: Data) -> Float {
        var maxAbs = 0
        data.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) {
                maxAbs = max(maxAbs, Int(sample.magnitude))
            }
        }
        return Float(maxAbs) / 32768
    }
}

private final class OnceAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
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
