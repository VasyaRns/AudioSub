import AVFoundation
import Darwin
import Foundation
import os

enum MicrophonePermission {
    /// Показ субтитров доступ не спрашивает. Запрос только при старте записи с включённым микрофоном.
    static func shouldRequest(showingCaptions: Bool, startingRecord: Bool, microphoneEnabled: Bool) -> Bool {
        startingRecord && microphoneEnabled && !showingCaptions
    }
}

/// Микрофон: `AVAudioEngine` + `AVAudioSinkNode`. Байты копируются в колбэке, конвертация — на `app.audiosub.mic`.
final class MicrophoneAudioSource: Sendable {
    private let box = OSAllocatedUnfairLock(uncheckedState: MicState())
    private let convertQueue = DispatchQueue(label: "app.audiosub.mic")

    func startStreaming(
        onChunk: @escaping @Sendable (Data) -> Void,
        onStop: @escaping @Sendable (Error) -> Void
    ) async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { throw AudioCaptureError.microphoneDenied }
        try startEngine(onChunk: onChunk, onStop: onStop)
    }

    func stopStreaming() async {
        let engine = box.withLockUnchecked { state -> AVAudioEngine? in
            let engine = state.engine
            state.engine = nil
            state.sink = nil
            state.converter = nil
            state.inputFormat = nil
            state.onChunk = nil
            state.onStop = nil
            state.running = false
            return engine
        }
        engine?.stop()
        engine?.reset()
    }

    private func startEngine(
        onChunk: @escaping @Sendable (Data) -> Void,
        onStop: @escaping @Sendable (Error) -> Void
    ) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.unsupportedFormat("микрофон без входного формата")
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true)
        else {
            throw AudioCaptureError.unsupportedFormat("16 кГц mono s16le")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw AudioCaptureError.unsupportedFormat("конвертер микрофона")
        }
        let queue = convertQueue
        let sink = AVAudioSinkNode { [weak self] _, frameCount, inputData -> OSStatus in
            guard let self else { return noErr }
            let copied = Self.copyBytes(inputData, frames: frameCount, format: format)
            queue.async {
                self.convert(copied, frames: frameCount)
            }
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        box.withLockUnchecked { state in
            state.engine = engine
            state.sink = sink
            state.converter = converter
            state.inputFormat = format
            state.targetFormat = target
            state.onChunk = onChunk
            state.onStop = onStop
            state.running = true
        }
        do {
            try engine.start()
        } catch {
            box.withLockUnchecked { state in
                state.engine = nil
                state.sink = nil
                state.converter = nil
                state.running = false
            }
            throw error
        }
    }

    private func convert(_ copied: [Data], frames: AVAudioFrameCount) {
        let snapshot = box.withLockUnchecked { state -> (AVAudioConverter, AVAudioFormat, AVAudioFormat, (@Sendable (Data) -> Void)?)? in
            guard state.running,
                  let converter = state.converter,
                  let inputFormat = state.inputFormat,
                  let target = state.targetFormat
            else { return nil }
            return (converter, inputFormat, target, state.onChunk)
        }
        guard let snapshot else { return }
        guard let input = Self.buffer(from: copied, format: snapshot.1, frames: frames) else { return }
        let ratio = snapshot.2.sampleRate / max(snapshot.1.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: snapshot.2, frameCapacity: max(capacity, 1)) else { return }
        var consumed = false
        var error: NSError?
        let status = snapshot.0.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, let channel = output.int16ChannelData else { return }
        let count = Int(output.frameLength)
        let data = Data(bytes: channel[0], count: count * MemoryLayout<Int16>.size)
        snapshot.3?(data)
    }

    private static func copyBytes(
        _ list: UnsafePointer<AudioBufferList>,
        frames: AVAudioFrameCount,
        format: AVAudioFormat
    ) -> [Data] {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        return buffers.map { buffer in
            let size = Int(buffer.mDataByteSize)
            guard let source = buffer.mData, size > 0 else { return Data() }
            return Data(bytes: source, count: size)
        }
    }

    private static func buffer(from copied: [Data], format: AVAudioFormat, frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 1)) else { return nil }
        buffer.frameLength = frames
        let destination = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for index in 0..<min(destination.count, copied.count) {
            let data = copied[index]
            guard let target = destination[index].mData else { continue }
            data.withUnsafeBytes { raw in
                guard let source = raw.baseAddress else { return }
                memcpy(target, source, min(data.count, Int(destination[index].mDataByteSize)))
            }
            destination[index].mDataByteSize = UInt32(min(data.count, Int(destination[index].mDataByteSize)))
        }
        return buffer
    }
}

private struct MicState {
    var engine: AVAudioEngine?
    var sink: AVAudioSinkNode?
    var converter: AVAudioConverter?
    var inputFormat: AVAudioFormat?
    var targetFormat: AVAudioFormat?
    var onChunk: (@Sendable (Data) -> Void)?
    var onStop: (@Sendable (Error) -> Void)?
    var running = false
}
