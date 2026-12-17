import Foundation

enum SubtitlesFolder {
    /// Папка из настроек. Пишет главный поток в `AppSettings.applyLocal`, читают запись и история.
    @MainActor
    static var url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/Subtitles", isDirectory: true)
}

/// Расшифровка одной сессии субтитров: `~/Documents/Subtitles/YYYY-MM-DD_HH-mm.md`.
/// Каждая фраза пишется сразу через `write(2)` без буфера в процессе и затем `fsync`:
/// если приложение убьют, в файле останутся все фразы до этого момента.
@MainActor
final class TranscriptFile {
    private static let fileName = formatter("yyyy-MM-dd_HH-mm")
    private static let time = formatter("HH:mm:ss")

    let url: URL
    private let handle: FileHandle

    /// Вторая сессия в ту же минуту дописывает тот же файл, а не затирает его.
    init(startedAt date: Date = Date()) throws {
        let directory = SubtitlesFolder.url
        url = directory.appendingPathComponent(Self.fileName.string(from: date) + ".md")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path),
               !FileManager.default.createFile(atPath: url.path, contents: nil) {
                throw CocoaError(.fileWriteNoPermission)
            }
            handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
        } catch let error as CocoaError where error.code == .fileWriteNoPermission || error.code == .fileReadNoPermission {
            throw ServiceFailure(message: "Нет доступа к \(directory.path). Разрешите AudioSub папку «Документы»: Системные настройки → Конфиденциальность и безопасность → Файлы и папки.")
        } catch {
            throw ServiceFailure(message: "Не удалось открыть \(url.path): \(error.localizedDescription)")
        }
    }

    func append(_ text: String, at date: Date = Date()) throws {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        try handle.write(contentsOf: Data("[\(Self.time.string(from: date))] \(line)\n".utf8))
        try handle.synchronize()
    }

    func close() {
        // Каждая строка уже на диске после synchronize(), ошибка закрытия ничего не теряет.
        try? handle.close()
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
}
