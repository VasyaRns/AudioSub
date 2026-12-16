import Foundation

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


/// WebSocket к сервису: звук уходит кадрами по 30 мс, ответы приходят JSON-строками.
/// `pending` и `state` держит `NSLock`: `push` зовут с очереди захвата, `finish` и ping — из `Task`.
/// `URLSessionWebSocketTask` остаётся на границе и сам по себе не `Sendable`, поэтому класс не проверяется компилятором.
final class SubtitleSocket: @unchecked Sendable {
    static let frameBytes = WAVWriter.sampleRate * 30 / 1000 * MemoryLayout<Int16>.size
    /// Около 3 с звука. Если сервис не успевает, старые кадры выбрасываются, а не копятся в памяти.
    static let queuedFrames = 100
    /// Хвост после «Стоп»: последняя фраза до 12 с. Если сервис завис, сессия всё равно закрывается.
    private static let finishTimeout: UInt64 = 15_000_000_000
    /// Проверка здоровья: процесс может быть жив, но не отвечать, например если завис интерпретатор.
    /// При перегрузке сервис перестаёт читать сокет, и ping тоже ждёт; 10 с отделяют «медленно» от «завис».
    static let pingInterval: UInt64 = 5_000_000_000
    static let pingTimeout: TimeInterval = 10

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
    ) throws {
        guard let url = URL(string: "ws://127.0.0.1:\(port)") else {
            throw ServiceFailure(message: "Некорректный порт сокета: \(port)")
        }
        session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: url)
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
/// Сокет и `onLevel` меняются под замком: кадр приходит не с главного актора. Компилятор этот замок не видит.
final class AudioRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var socket: SubtitleSocket?

    func attach(_ socket: SubtitleSocket?) {
        lock.lock()
        self.socket = socket
        lock.unlock()
    }

    /// Пик кадра 0…1. Дашборд рисует индикатор, не дожидаясь опроса /health.
    var onLevel: (@Sendable (Float) -> Void)?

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

/// Pong и таймаут зовут `resume` с разных очередей. Замок оставляет первый вызов, второй ничего не делает.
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
