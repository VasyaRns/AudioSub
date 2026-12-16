import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

struct ShareableApp: Identifiable, Equatable {
    var id: String
    var name: String
}

/// Кадр приходит с очереди `app.audiosub.sck`: её требует `addStreamOutput`, на кооперативный пул её не переносим.
/// Обработчики под `NSLock`. Старт и стоп зовёт координатор с главного актора. Компилятор это разделение не проверяет.
final class ScreenCaptureAudioSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Живой захват идёт через ScreenCaptureKit, а он умеет фильтр `includingApplications`.
    static let supportsApplicationFilter = true
    private let lock = NSLock()
    private var onChunk: (@Sendable (Data) -> Void)?
    private var onStop: (@Sendable (Error) -> Void)?
    private var liveStream: SCStream?

    /// Запущенные приложения для списка в настройках. Само приложение в список не входит.
    static func runningApplications() async throws -> [ShareableApp] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mine = Bundle.main.bundleIdentifier
        var seen: [String: String] = [:]
        for app in content.applications {
            let id = app.bundleIdentifier
            if id.isEmpty || id == mine || seen[id] != nil { continue }
            let name = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
            seen[id] = name.isEmpty ? id : name
        }
        return seen
            .map { ShareableApp(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Живой поток: `onChunk` получает PCM16 моно 16 кГц на очереди захвата, `onStop` — одна ошибка, после неё звук не идёт.
    func startStreaming(
        applicationIDs: [String] = [],
        onChunk: @escaping @Sendable (Data) -> Void,
        onStop: @escaping @Sendable (Error) -> Void
    ) async throws {
        let stream = try await makeStream(applicationIDs: applicationIDs)
        setHandlers(onChunk: onChunk, onStop: onStop)
        do {
            try await stream.startCapture()
        } catch {
            clearHandlers()
            throw Self.normalize(error)
        }
        liveStream = stream
    }

    func stopStreaming() async {
        clearHandlers()
        guard let stream = liveStream else { return }
        liveStream = nil
        try? await stream.stopCapture()
    }

    private func makeStream(applicationIDs: [String] = []) async throws -> SCStream {
        if !CGPreflightScreenCaptureAccess() {
            if !CGRequestScreenCaptureAccess() {
                throw AudioCaptureError.screenRecordingDenied
            }
        }

        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw AudioCaptureError.noDisplay
        }
        let filter: SCContentFilter
        if applicationIDs.isEmpty {
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        } else {
            let wanted = Set(applicationIDs)
            let apps = content.applications.filter { wanted.contains($0.bundleIdentifier) }
            if apps.isEmpty {
                throw AudioCaptureError.selectedApplicationsNotRunning
            }
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = WAVWriter.sampleRate
        configuration.channelCount = 1
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false
        configuration.queueDepth = 3

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        let queue = DispatchQueue(label: "app.audiosub.sck")
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        return stream
    }

    private func setHandlers(onChunk: (@Sendable (Data) -> Void)?, onStop: (@Sendable (Error) -> Void)?) {
        lock.lock()
        self.onChunk = onChunk
        self.onStop = onStop
        lock.unlock()
    }

    private func clearHandlers() {
        setHandlers(onChunk: nil, onStop: nil)
    }

    /// Возвращает обработчик остановки один раз и отключает живой поток.
    private func takeStopHandler() -> (@Sendable (Error) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let handler = onStop
        onChunk = nil
        onStop = nil
        return handler
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen {
            return
        }
        guard type == .audio else { return }
        do {
            let chunk = try Self.pcm16(from: sampleBuffer)
            lock.lock()
            let live = onChunk
            lock.unlock()
            live?(chunk.data)
        } catch {
            takeStopHandler()?(error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        takeStopHandler()?(Self.explainStop(error))
    }

    /// Сырые описания SCStreamError ничего не говорят пользователю, поэтому частые причины названы явно.
    private static func explainStop(_ error: Error) -> Error {
        let nsError = error as NSError
        guard nsError.domain == SCStreamErrorDomain else { return error }
        switch SCStreamError.Code(rawValue: nsError.code) {
        case .userDeclined:
            return AudioCaptureError.screenRecordingDenied
        case .systemStoppedStream:
            return ServiceFailure(message: "macOS остановила захват звука, например при блокировке экрана или сне. Нажмите «Начать запись» снова.")
        case .noCaptureSource, .noDisplayList:
            return ServiceFailure(message: "Дисплей для захвата звука пропал, например отключили монитор. Нажмите «Начать запись» снова.")
        default:
            return ServiceFailure(message: "Захват системного звука остановился: \(nsError.localizedDescription)")
        }
    }

    private static func normalize(_ error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue {
            return AudioCaptureError.screenRecordingDenied
        }
        return error
    }

    private static func pcm16(from sampleBuffer: CMSampleBuffer) throws -> (data: Data, peak: Float) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format) else {
            throw AudioCaptureError.unsupportedFormat("нет AudioStreamBasicDescription")
        }
        let asbd = asbdPointer.pointee
        guard asbd.mChannelsPerFrame == 1 else {
            throw AudioCaptureError.unsupportedFormat("каналов \(asbd.mChannelsPerFrame), нужен 1")
        }

        return try withAudioBufferList(sampleBuffer) { list in
            try pcm16(from: list, asbd: asbd)
        }
    }

    private static func pcm16(from list: UnsafeMutablePointer<AudioBufferList>, asbd: AudioStreamBasicDescription) throws -> (data: Data, peak: Float) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard let buffer = buffers.first, let bytes = buffer.mData, buffer.mDataByteSize > 0 else {
            return (Data(), 0)
        }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInteger = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        if isFloat {
            guard asbd.mBitsPerChannel == 32 else {
                throw AudioCaptureError.unsupportedFormat("float \(asbd.mBitsPerChannel) бит")
            }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = bytes.assumingMemoryBound(to: Float.self)
            var data = Data(capacity: count * MemoryLayout<Int16>.size)
            var peak: Float = 0
            for index in 0..<count {
                let sample = samples[index]
                peak = max(peak, abs(sample))
                var value = WAVWriter.int16(sample).littleEndian
                withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
            }
            return (data, peak)
        }
        if isSignedInteger && asbd.mBitsPerChannel == 16 {
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
            let samples = bytes.assumingMemoryBound(to: Int16.self)
            var data = Data(capacity: count * MemoryLayout<Int16>.size)
            var peak: Float = 0
            let bigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
            for index in 0..<count {
                let raw = bigEndian ? Int16(bigEndian: samples[index]) : samples[index]
                let magnitude = raw == Int16.min ? Float(Int16.max) : Float(abs(raw))
                peak = max(peak, magnitude / Float(Int16.max))
                var value = raw.littleEndian
                withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
            }
            return (data, peak)
        }
        throw AudioCaptureError.unsupportedFormat("flags \(asbd.mFormatFlags), \(asbd.mBitsPerChannel) бит")
    }
}

private func withAudioBufferList<T>(
    _ sampleBuffer: CMSampleBuffer,
    _ body: (UnsafeMutablePointer<AudioBufferList>) throws -> T
) throws -> T {
    var needed = 0
    var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        bufferListSizeNeededOut: &needed,
        bufferListOut: nil,
        bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        blockBufferOut: nil)
    try checkCoreAudio(status, "размер аудио буфера")
    guard needed > 0 else {
        throw AudioCaptureError.unsupportedFormat("пустой AudioBufferList")
    }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
    var block: CMBlockBuffer?
    status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        bufferListSizeNeededOut: nil,
        bufferListOut: list,
        bufferListSize: needed,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        blockBufferOut: &block)
    try checkCoreAudio(status, "аудио буфер")
    return try withExtendedLifetime(block) {
        try body(list)
    }
}
