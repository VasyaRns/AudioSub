import Combine
import Foundation

/// Собирает процесс, захват и координатор. Не контейнер и не `Any`.
@MainActor
final class AppCompositionRoot: ObservableObject {
    let process: ServiceProcessManager
    let capture: ScreenCaptureAudioSource
    let recording: RecordingCoordinator
    let model: CaptureModel
    private var observation: AnyCancellable?

    init() {
        let process = ServiceProcessManager()
        let capture = ScreenCaptureAudioSource()
        let model = CaptureModel(process: process)
        let recording = RecordingCoordinator(capture: capture, process: process, model: model)
        model.attach(recording)
        self.process = process
        self.capture = capture
        self.recording = recording
        self.model = model
        // Иконка меню-бара читает фазу через корень. Сам `CaptureModel` окна наблюдают напрямую.
        observation = model.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}
