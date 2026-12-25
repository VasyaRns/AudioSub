import Foundation
import os

struct Subtitle: Decodable, Equatable {
    var id: Int
    var start: Double
    var end: Double
    var text: String
    /// Промежуточная гипотеза ещё открытой фразы. В файле её нет, финал приходит с тем же `id` без флага.
    var partial: Bool
    var source: CaptionSource

    enum CodingKeys: String, CodingKey {
        case id, start, end, text, partial, source
    }

    init(id: Int, start: Double, end: Double, text: String, partial: Bool, source: CaptionSource) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.partial = partial
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        start = try container.decode(Double.self, forKey: .start)
        end = try container.decode(Double.self, forKey: .end)
        text = try container.decode(String.self, forKey: .text)
        partial = try container.decodeIfPresent(Bool.self, forKey: .partial) ?? false
        let raw = try container.decodeIfPresent(String.self, forKey: .source)
        source = raw == "mic" ? .mic : .sys
    }
}

private enum SocketLink {
    case open
    /// Кадры больше не принимаются, ждём последние фразы и закрытие от сервиса.
    case finishing
    case closed
}

/// `URLSessionWebSocketTask` не `Sendable`. Он лежит внутри замка, сам класс компилятор проверяет.
private struct SocketState {
    var session: URLSession
    var task: URLSessionWebSocketTask
    var frames: AsyncStream<Data>
    var framesContinuation: AsyncStream<Data>.Continuation
    var onSubtitle: @MainActor (Subtitle) -> Void
    var onDrop: @MainActor (TimeInterval) -> Void
    var onFailure: @MainActor (String) -> Void
    var pending = Data()
    var link = SocketLink.open
    var droppedFrames = 0
    var reportedFrames = 0
    var lastDropReport = Date.distantPast
    var sendTask: Task<Void, Never>?
    var receiveTask: Task<Void, Never>?
    var pingTask: Task<Void, Never>?
}

/// WebSocket к сервису: звук уходит кадрами по 30 мс, ответы приходят JSON-строками.
/// `push` зовут с очереди захвата, `finish` и ping — из `Task`. Общее состояние в `OSAllocatedUnfairLock`.
final class SubtitleSocket: Sendable {
    static let frameBytes = WAVWriter.sampleRate * 30 / 1000 * MemoryLayout<Int16>.size
    /// Около 3 с звука. Если сервис не успевает, старые кадры выбрасываются, а не копятся в памяти.
    static let queuedFrames = 100
    /// Хвост после «Стоп»: последняя фраза до 12 с. Если сервис завис, сессия всё равно закрывается.
    private static let finishTimeout: UInt64 = 15_000_000_000
    /// Проверка здоровья: процесс может быть жив, но не отвечать, например если завис интерпретатор.
    /// При перегрузке сервис перестаёт читать сокет, и ping тоже ждёт; 10 с отделяют «медленно» от «завис».
    static let pingInterval: UInt64 = 5_000_000_000
    static let pingTimeout: TimeInterval = 10

    private let box: OSAllocatedUnfairLock<SocketState>

    /// `onDrop` получает, сколько секунд звука выброшено с прошлого вызова; не чаще раза в секунду.
    init(
        port: Int,
        token: String,
        source: CaptionSource,
        onSubtitle: @escaping @MainActor (Subtitle) -> Void,
        onDrop: @escaping @MainActor (TimeInterval) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) throws {
        let urlText = source == .mic
            ? "ws://127.0.0.1:\(port)?source=mic"
            : "ws://127.0.0.1:\(port)"
        guard let url = URL(string: urlText) else {
            throw ServiceFailure(message: "Некорректный порт сокета: \(port)")
        }
        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        let (frames, framesContinuation) = AsyncStream.makeStream(
            of: Data.self,
            bufferingPolicy: .bufferingNewest(Self.queuedFrames))
        box = OSAllocatedUnfairLock(
            uncheckedState: SocketState(
                session: session,
                task: task,
                frames: frames,
                framesContinuation: framesContinuation,
                onSubtitle: onSubtitle,
                onDrop: onDrop,
                onFailure: onFailure))
    }

    func connect() {
        let task = box.withLockUnchecked { $0.task }
        let frames = box.withLockUnchecked { $0.frames }
        task.resume()
        let sendTask = Task { [weak self] in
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
        let receiveTask = Task { [weak self] in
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
                    await self.deliver(subtitle)
                }
            } catch {
                await self?.failed(error)
            }
        }
        let pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pingInterval)
                guard !Task.isCancelled, let self, self.isOpen() else { return }
                if await !self.ping() {
                    await self.failed(ServiceFailure(message: "сервис не отвечает"))
                    return
                }
            }
        }
        box.withLockUnchecked { state in
            state.sendTask = sendTask
            state.receiveTask = receiveTask
            state.pingTask = pingTask
        }
    }

    private func deliver(_ subtitle: Subtitle) async {
        let onSubtitle = box.withLockUnchecked { $0.onSubtitle }
        await onSubtitle(subtitle)
    }

    /// Обработчик pong может не вызваться вовсе, если сервис завис, поэтому ответ ждётся не дольше `pingTimeout`.
    private func ping() async -> Bool {
        let task = box.withLockUnchecked { $0.task }
        return await withCheckedContinuation { continuation in
            let answer = OnceAnswer(continuation)
            task.sendPing { error in answer.resume(error == nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.pingTimeout) { answer.resume(false) }
        }
    }

    private func isOpen() -> Bool {
        box.withLockUnchecked { $0.link == .open }
    }

    /// Вызывается с очереди захвата; режет произвольные куски на кадры ровно по 30 мс.
    func push(_ chunk: Data) {
        let report: TimeInterval? = box.withLockUnchecked { state in
            guard state.link == .open else { return nil }
            state.pending.append(chunk)
            var offset = state.pending.startIndex
            var dropped = 0
            while state.pending.endIndex - offset >= Self.frameBytes {
                if case .dropped = state.framesContinuation.yield(state.pending.subdata(in: offset..<offset + Self.frameBytes)) {
                    dropped += 1
                }
                offset += Self.frameBytes
            }
            if offset != state.pending.startIndex {
                state.pending = state.pending.subdata(in: offset..<state.pending.endIndex)
            }
            guard dropped > 0 else { return nil }
            state.droppedFrames += dropped
            let now = Date()
            guard now.timeIntervalSince(state.lastDropReport) >= 1 else { return nil }
            state.lastDropReport = now
            let seconds = Double(state.droppedFrames - state.reportedFrames) * 0.03
            state.reportedFrames = state.droppedFrames
            return seconds
        }
        guard let report else { return }
        let onDrop = box.withLockUnchecked { $0.onDrop }
        Task { @MainActor in onDrop(report) }
    }

    /// Досылает очередь кадров, просит сервис дораспознать хвост и ждёт, пока он отдаст последние фразы и закроет соединение.
    func finish() async {
        guard beginFinishing() else { return }
        let continuation = box.withLockUnchecked { $0.framesContinuation }
        continuation.finish()
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.finishTimeout)
            guard !Task.isCancelled else { return }
            self?.close()
        }
        let receive = box.withLockUnchecked { $0.receiveTask }
        await receive?.value
        timeout.cancel()
        close()
    }

    func close() {
        guard markClosed() != .closed else { return }
        shutDown()
    }

    private func beginFinishing() -> Bool {
        let tail = box.withLockUnchecked { state -> (AsyncStream<Data>.Continuation, Data)? in
            guard state.link == .open else { return nil }
            state.link = .finishing
            let pending = state.pending
            state.pending = Data()
            return (state.framesContinuation, pending)
        }
        guard let tail else { return false }
        // Неполный кадр короче 30 мс тоже уходит: иначе последнее слово обрезается на остановке.
        if !tail.1.isEmpty {
            _ = tail.0.yield(tail.1)
        }
        return true
    }

    /// Возвращает прежнее состояние.
    private func markClosed() -> SocketLink {
        box.withLockUnchecked { state in
            let previous = state.link
            state.link = .closed
            state.pending = Data()
            return previous
        }
    }

    private func shutDown() {
        let handles = box.withLockUnchecked { state in
            (
                state.framesContinuation,
                state.sendTask,
                state.receiveTask,
                state.pingTask,
                state.task,
                state.session
            )
        }
        handles.0.finish()
        handles.1?.cancel()
        handles.2?.cancel()
        handles.3?.cancel()
        handles.4.cancel(with: .normalClosure, reason: nil)
        handles.5.invalidateAndCancel()
    }

    /// Во время `finish()` закрытие соединения сервисом — нормальный конец, а не сбой.
    private func failed(_ error: Error) async {
        let previous = markClosed()
        guard previous != .closed else { return }
        shutDown()
        if previous == .open {
            let onFailure = box.withLockUnchecked { $0.onFailure }
            await onFailure("Связь с сервисом прервалась: \(error.localizedDescription)")
        }
    }
}

/// Звук идёт с очереди захвата в текущий сокет. При перезапуске сервиса сокет меняется, а поток захвата остаётся тем же.
private struct RelayState: Sendable {
    var socket: SubtitleSocket?
    var onLevel: (@Sendable (Float) -> Void)?
}

final class AudioRelay: Sendable {
    private let box = OSAllocatedUnfairLock(initialState: RelayState())

    func attach(_ socket: SubtitleSocket?) {
        box.withLock { $0.socket = socket }
    }

    /// Пик кадра 0…1. Дашборд рисует индикатор, не дожидаясь опроса /health.
    var onLevel: (@Sendable (Float) -> Void)? {
        get { box.withLock { $0.onLevel } }
        set { box.withLock { $0.onLevel = newValue } }
    }

    func push(_ data: Data) {
        let (socket, onLevel) = box.withLock { ($0.socket, $0.onLevel) }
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
/// `CheckedContinuation` не `Sendable`, поэтому состояние замка непроверяемое, а сам объект — да.
private final class OnceAnswer: Sendable {
    private let box: OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        box = OSAllocatedUnfairLock(uncheckedState: continuation)
    }

    func resume(_ value: Bool) {
        let continuation = box.withLockUnchecked { state -> CheckedContinuation<Bool, Never>? in
            let current = state
            state = nil
            return current
        }
        continuation?.resume(returning: value)
    }
}
