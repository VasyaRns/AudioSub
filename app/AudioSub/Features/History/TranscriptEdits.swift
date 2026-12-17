import AppKit
import Foundation

@MainActor
enum TranscriptEdits {
    static func fileURL(id: String) -> URL {
        let folder = SubtitlesFolder.url
        for ext in ["md", "txt", "srt"] {
            let url = folder.appendingPathComponent("\(id).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder.appendingPathComponent("\(id).md")
    }

    /// Временный файл в той же папке: обрыв записи не оставляет обрезанный markdown на месте сессии.
    static func rename(id: String, to name: String) throws {
        let cleaned = name
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let file = fileURL(id: id)
        let original = try String(contentsOf: file, encoding: .utf8)
        let header = "# \(cleaned)\n"
        let updated: String
        if original.hasPrefix("#") {
            if let newline = original.firstIndex(of: "\n") {
                updated = header + original[original.index(after: newline)...]
            } else {
                updated = header
            }
        } else {
            updated = header + original
        }
        let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).tmp")
        do {
            try Data(updated.utf8).write(to: temp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    static func trash(id: String) throws {
        var destination: NSURL?
        try FileManager.default.trashItem(at: fileURL(id: id), resultingItemURL: &destination)
    }
}

@MainActor
final class TranscriptFocus {
    weak var textView: NSTextView?

    func selectedText() -> String? {
        guard let textView else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0, range.location != NSNotFound else { return nil }
        return (textView.string as NSString).substring(with: range)
    }
}
