import Combine
import Foundation

/// Собирает процесс, захват и координатор. Не контейнер и не `Any`.
@MainActor
final class AppCompositionRoot: ObservableObject {
    let settings: AppSettings
    let process: ServiceProcessManager
    let capture: ScreenCaptureAudioSource
    let microphone: MicrophoneAudioSource
    let recording: RecordingCoordinator
    let model: CaptureModel
    private var observation: AnyCancellable?

    init() {
        let settings = AppSettings()
        let process = ServiceProcessManager()
        let capture = ScreenCaptureAudioSource()
        let microphone = MicrophoneAudioSource()
        let model = CaptureModel(process: process, settings: settings)
        let recording = RecordingCoordinator(
            capture: capture,
            microphone: microphone,
            process: process,
            settings: settings,
            model: model)
        model.attach(recording)
        GlobalHotKey.shared.handler = { [weak recording] in
            Task { await recording?.toggleFromHotKey() }
        }
        self.settings = settings
        self.process = process
        self.capture = capture
        self.microphone = microphone
        self.recording = recording
        self.model = model
        // Иконка меню-бара читает фазу через корень. Сам `CaptureModel` окна наблюдают напрямую.
        observation = model.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}
