import Foundation

enum CapturePermission {
    static let screenDenied = "Нет разрешения «Запись экрана и системного звука». Включите AudioSub в Системные настройки → Конфиденциальность и безопасность → Запись экрана и системного звука и перезапустите приложение."
    static let microphoneDenied = "Нет разрешения на микрофон. Системный звук записывается дальше. Включите AudioSub в Системные настройки → Конфиденциальность и безопасность → Микрофон."
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")!
}

enum AudioCaptureError: LocalizedError {
    case screenRecordingDenied
    case microphoneDenied
    case noDisplay
    case selectedApplicationsNotRunning
    case unsupportedFormat(String)
    case coreAudio(OSStatus, String)

    var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            return CapturePermission.screenDenied
        case .microphoneDenied:
            return CapturePermission.microphoneDenied
        case .noDisplay:
            return "Нет доступного дисплея для захвата."
        case .selectedApplicationsNotRunning:
            return "Выбранные приложения сейчас не запущены."
        case .unsupportedFormat(let detail):
            return "Неподдерживаемый формат аудио: \(detail)."
        case .coreAudio(let status, let step):
            return "Core Audio (\(step)): \(status)."
        }
    }
}

func checkCoreAudio(_ status: OSStatus, _ step: String) throws {
    if status != noErr {
        throw AudioCaptureError.coreAudio(status, step)
    }
}
