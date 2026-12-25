import AppKit
import Carbon
import Foundation
import ServiceManagement
import SwiftUI

struct GlossaryRule: Codable, Equatable {
    var source: String
    var replacement: String

    enum CodingKeys: String, CodingKey {
        case source = "from"
        case replacement = "to"
    }
}

struct HotKeyCombo: Codable, Equatable {
    var keyCode: Int
    var modifiers: Int

    enum CodingKeys: String, CodingKey {
        case keyCode = "key_code"
        case modifiers
    }

    /// ⌥⌘S. `modifiers` — флаги Carbon (`cmdKey | optionKey` = 2304), их же ждёт сервис.
    static let startStop = HotKeyCombo(keyCode: Int(kVK_ANSI_S), modifiers: Int(cmdKey) | Int(optionKey))

    /// Порядок как на макете и в системных меню: ⌃⌥⇧⌘.
    var title: String {
        var text = ""
        if modifiers & Int(controlKey) != 0 { text += "⌃" }
        if modifiers & Int(optionKey) != 0 { text += "⌥" }
        if modifiers & Int(shiftKey) != 0 { text += "⇧" }
        if modifiers & Int(cmdKey) != 0 { text += "⌘" }
        text += Self.keyTitle(keyCode)
        return text
    }

    static func keyTitle(_ keyCode: Int) -> String {
        titles[keyCode] ?? "клавиша \(keyCode)"
    }

    private static let titles: [Int: String] = {
        var map: [Int: String] = [
            Int(kVK_ANSI_A): "A", Int(kVK_ANSI_S): "S", Int(kVK_ANSI_D): "D", Int(kVK_ANSI_F): "F",
            Int(kVK_ANSI_H): "H", Int(kVK_ANSI_G): "G", Int(kVK_ANSI_Z): "Z", Int(kVK_ANSI_X): "X",
            Int(kVK_ANSI_C): "C", Int(kVK_ANSI_V): "V", Int(kVK_ANSI_B): "B", Int(kVK_ANSI_Q): "Q",
            Int(kVK_ANSI_W): "W", Int(kVK_ANSI_E): "E", Int(kVK_ANSI_R): "R", Int(kVK_ANSI_Y): "Y",
            Int(kVK_ANSI_T): "T", Int(kVK_ANSI_O): "O", Int(kVK_ANSI_U): "U", Int(kVK_ANSI_I): "I",
            Int(kVK_ANSI_P): "P", Int(kVK_ANSI_L): "L", Int(kVK_ANSI_J): "J", Int(kVK_ANSI_K): "K",
            Int(kVK_ANSI_N): "N", Int(kVK_ANSI_M): "M",
            Int(kVK_ANSI_1): "1", Int(kVK_ANSI_2): "2", Int(kVK_ANSI_3): "3", Int(kVK_ANSI_4): "4",
            Int(kVK_ANSI_5): "5", Int(kVK_ANSI_6): "6", Int(kVK_ANSI_7): "7", Int(kVK_ANSI_8): "8",
            Int(kVK_ANSI_9): "9", Int(kVK_ANSI_0): "0",
            Int(kVK_Space): "Space", Int(kVK_Return): "↩", Int(kVK_Tab): "⇥",
            Int(kVK_LeftArrow): "←", Int(kVK_RightArrow): "→", Int(kVK_UpArrow): "↑", Int(kVK_DownArrow): "↓",
        ]
        return map
    }()
}

struct SettingsDocument: Codable, Equatable {
    var audioSource: String = "system"
    var applicationIds: [String] = []
    var preventSleep: Bool = true
    var pauseOnSilence: Bool = true
    /// Финалы короче 0,4 с или короче двух символов не пишутся в файл и базу.
    var dropShortPhrases: Bool = true
    var hotkey: HotKeyCombo? = .startStop
    var vadThreshold: Double = 0.5
    var glossary: [GlossaryRule] = []
    var folder: String = ""
    var format: String = "md"
    var retentionDays: Int?
    var subtitleFontSize: Double = 30
    var subtitleOpacity: Double = 0.78
    var subtitleLines: Int = 2
    /// Ширина окна субтитров в процентах ширины экрана.
    var subtitleWidth: Int = 50
    /// Уменьшать шрифт, если текст не умещается: не ниже 70 % выбранного и не ниже 12 пт.
    var subtitleFit: Bool = false
    var subtitleSysColor: String = "#FFFFFF"
    var subtitleMicColor: String = "#9FE8C7"
    var subtitleBackground: String = "#000000"
    var subtitleCollapseS: Int = 6
    var subtitleAutohide: Bool = false
    var subtitleAutohideS: Int = 4
    var subtitleTextOpacity: Double = 1
    var microphoneEnabled: Bool = false
    var offline: Bool = false
    var launchAtLogin: Bool = false

    enum CodingKeys: String, CodingKey, CaseIterable {
        case audioSource = "audio_source"
        case applicationIds = "application_ids"
        case preventSleep = "prevent_sleep"
        case pauseOnSilence = "pause_on_silence"
        case dropShortPhrases = "drop_short_phrases"
        case hotkey
        case vadThreshold = "vad_threshold"
        case glossary
        case folder
        case format
        case retentionDays = "retention_days"
        case subtitleFontSize = "subtitle_font_size"
        case subtitleOpacity = "subtitle_opacity"
        case subtitleLines = "subtitle_lines"
        case subtitleWidth = "subtitle_width"
        case subtitleFit = "subtitle_fit"
        case subtitleSysColor = "subtitle_sys_color"
        case subtitleMicColor = "subtitle_mic_color"
        case subtitleBackground = "subtitle_background"
        case subtitleCollapseS = "subtitle_collapse_s"
        case subtitleAutohide = "subtitle_autohide"
        case subtitleAutohideS = "subtitle_autohide_s"
        case subtitleTextOpacity = "subtitle_text_opacity"
        case microphoneEnabled = "microphone_enabled"
        case offline
        case launchAtLogin = "launch_at_login"
    }

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Subtitles/settings.json")
    }

    static func load() -> SettingsDocument {
        guard let data = try? Data(contentsOf: fileURL) else {
            var document = SettingsDocument()
            if UserDefaults.standard.bool(forKey: SettingsKey.offline) {
                document.offline = true
                document.writeDisk()
            }
            return document
        }
        return (try? decode(data)) ?? SettingsDocument()
    }

    func writeDisk() {
        let url = Self.fileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard var data = try? Self.encode(self) else { return }
        // В документе нет `pause_ms` и `partial_interval_ms`: их и прочие чужие ключи файла не стираем.
        if let existing = try? Data(contentsOf: url),
           var fields = (try? JSONSerialization.jsonObject(with: existing)) as? [String: Any],
           let encoded = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for key in CodingKeys.allCases {
                fields.removeValue(forKey: key.rawValue)
            }
            fields.merge(encoded) { _, new in new }
            if let merged = try? JSONSerialization.data(
                withJSONObject: fields,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                data = merged
            }
        }
        try? data.write(to: url, options: .atomic)
    }

    static func decode(_ data: Data) throws -> SettingsDocument {
        // Старый файл без ширины и подгонки не должен обнулять остальные поля.
        let object = try JSONSerialization.jsonObject(with: data)
        guard var fields = object as? [String: Any] else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Настройки должны быть объектом"))
        }
        var payload = data
        var filled = false
        if fields["subtitle_width"] == nil {
            fields["subtitle_width"] = 50
            filled = true
        }
        if fields["subtitle_fit"] == nil {
            fields["subtitle_fit"] = false
            filled = true
        }
        if fields["drop_short_phrases"] == nil {
            fields["drop_short_phrases"] = true
            filled = true
        }
        if fields["subtitle_sys_color"] == nil {
            fields["subtitle_sys_color"] = "#FFFFFF"
            filled = true
        }
        if fields["subtitle_mic_color"] == nil {
            fields["subtitle_mic_color"] = "#9FE8C7"
            filled = true
        }
        if fields["subtitle_background"] == nil {
            fields["subtitle_background"] = "#000000"
            filled = true
        }
        if fields["subtitle_collapse_s"] == nil {
            fields["subtitle_collapse_s"] = 6
            filled = true
        }
        if fields["subtitle_autohide"] == nil {
            fields["subtitle_autohide"] = false
            filled = true
        }
        if fields["subtitle_autohide_s"] == nil {
            fields["subtitle_autohide_s"] = 4
            filled = true
        }
        if fields["subtitle_text_opacity"] == nil {
            fields["subtitle_text_opacity"] = 1
            filled = true
        }
        if fields["microphone_enabled"] == nil {
            fields["microphone_enabled"] = false
            filled = true
        }
        if filled {
            payload = try JSONSerialization.data(withJSONObject: fields)
        }
        return try JSONDecoder().decode(SettingsDocument.self, from: payload)
    }

    static func encode(_ document: SettingsDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }
}

@MainActor
final class AppSettings: ObservableObject {
    @Published var value: SettingsDocument
    @Published var hotKeyError = ""
    @Published var loginNote = ""
    @Published var saveError = ""

    var endpoint: () -> ServiceEndpoint? = { nil }
    var onChange: (() -> Void)?
    var onOfflineSaved: (() -> Void)?

    private var saveGeneration = 0
    private var pendingRestart = false
    private var pulled = false
    private var registeredHotKey = false
    private var registered: HotKeyCombo?
    private var loginApplied: Bool?
    private var hotKeySuspended = false

    init() {
        value = SettingsDocument()
    }

    func loadFromDisk() {
        value = SettingsDocument.load()
        applyLocal()
    }

    /// Первый успешный GET подменяет диск. Правка пользователя во время запроса не затирается.
    func pull(from endpoint: ServiceEndpoint) async {
        guard !pulled else { return }
        pulled = true
        let generation = saveGeneration
        let api = endpoint.client()
        guard let remote = try? await api.settings() else {
            pulled = false
            return
        }
        guard generation == saveGeneration else { return }
        value = remote
        registeredHotKey = false
        loginApplied = nil
        applyLocal()
    }

    func edit<T>(_ keyPath: WritableKeyPath<SettingsDocument, T>, restartService: Bool = false) -> Binding<T> {
        Binding(
            get: { self.value[keyPath: keyPath] },
            set: { newValue in
                self.value[keyPath: keyPath] = newValue
                self.changed(restartService: restartService)
            }
        )
    }

    func update(_ body: (inout SettingsDocument) -> Void, restartService: Bool = false) {
        body(&value)
        changed(restartService: restartService)
    }

    func suspendHotKey(_ suspended: Bool) {
        hotKeySuspended = suspended
        if suspended {
            GlobalHotKey.shared.register(nil)
        } else {
            registeredHotKey = false
            applyLocal()
        }
    }

    var folderURL: URL {
        let raw = value.folder.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Documents/Subtitles", isDirectory: true)
        }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
    }

    var folderCaption: String {
        let path = folderURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func changed(restartService: Bool) {
        applyLocal()
        if restartService { pendingRestart = true }
        saveGeneration += 1
        let generation = saveGeneration
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard generation == self.saveGeneration else { return }
            await self.write()
            if self.pendingRestart {
                self.pendingRestart = false
                self.onOfflineSaved?()
            }
        }
    }

    private func write() async {
        let generation = saveGeneration
        let snapshot = value
        if let endpoint = endpoint() {
            let api = endpoint.client()
            do {
                let saved = try await api.saveSettings(snapshot)
                guard generation == saveGeneration else { return }
                value = saved
                saveError = ""
            } catch {
                guard generation == saveGeneration else { return }
                snapshot.writeDisk()
                saveError = error.localizedDescription
            }
        } else if generation == saveGeneration {
            snapshot.writeDisk()
            saveError = ""
        }
    }

    private func applyLocal() {
        normalizeOverlay()
        if !hotKeySuspended, !registeredHotKey || registered != value.hotkey {
            hotKeyError = GlobalHotKey.shared.register(value.hotkey)
            registered = value.hotkey
            registeredHotKey = true
        }
        if loginApplied != value.launchAtLogin {
            applyLogin(value.launchAtLogin)
            loginApplied = value.launchAtLogin
        }
        SubtitlesFolder.url = folderURL
        onChange?()
    }

    /// Шрифт 18–50, строки 1–6, интервалы 1–30. Старый файл зажимается в новые диапазоны.
    private func normalizeOverlay() {
        let font = min(50, max(18, value.subtitleFontSize.rounded()))
        if value.subtitleFontSize != font { value.subtitleFontSize = font }
        let lines = min(6, max(1, value.subtitleLines))
        if value.subtitleLines != lines { value.subtitleLines = lines }
        let width = min(80, max(30, value.subtitleWidth))
        if value.subtitleWidth != width { value.subtitleWidth = width }
        let opacity = min(1, max(0, value.subtitleOpacity))
        if value.subtitleOpacity != opacity { value.subtitleOpacity = opacity }
        let textOpacity = min(1, max(0, value.subtitleTextOpacity))
        if value.subtitleTextOpacity != textOpacity { value.subtitleTextOpacity = textOpacity }
        let collapse = min(30, max(1, value.subtitleCollapseS))
        if value.subtitleCollapseS != collapse { value.subtitleCollapseS = collapse }
        let autohide = min(30, max(1, value.subtitleAutohideS))
        if value.subtitleAutohideS != autohide { value.subtitleAutohideS = autohide }
    }

    private func applyLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
                loginNote = service.status == .requiresApproval
                    ? "Подтвердите запуск в Системных настройках → Основные → Объекты входа"
                    : ""
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
                loginNote = ""
            } else {
                loginNote = ""
            }
        } catch {
            loginNote = error.localizedDescription
        }
    }
}

/// Глобальное сочетание через Carbon `RegisterEventHotKey`: оно приходит из любого приложения
/// и не требует «Универсального доступа». Монитор `NSEvent` клавишу не съедает и без доступа молчит.
@MainActor
final class GlobalHotKey {
    static let shared = GlobalHotKey()

    var handler: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var installed = false

    private init() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            1,
            &spec,
            nil,
            nil)
        installed = status == noErr
    }

    @discardableResult
    func register(_ combo: HotKeyCombo?) -> String {
        if let ref {
            UnregisterEventHotKey(ref)
            self.ref = nil
        }
        guard installed else { return "Не удалось слушать горячие клавиши" }
        guard let combo, combo.modifiers != 0 else { return "" }
        let hotKeyID = EventHotKeyID(signature: OSType(0x41555342), id: 1)
        var created: EventHotKeyRef?
        var status = RegisterEventHotKey(
            UInt32(combo.keyCode),
            UInt32(combo.modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &created)
        if status == eventHotKeyExistsErr {
            status = RegisterEventHotKey(
                UInt32(combo.keyCode),
                UInt32(combo.modifiers),
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &created)
        }
        guard status == noErr, let created else {
            return "Сочетание не зарегистрировалось (\(status))"
        }
        ref = created
        return ""
    }

    fileprivate func fire() {
        handler?()
    }
}

private func hotKeyEventHandler(
    _ call: EventHandlerCallRef?,
    _ event: EventRef?,
    _ user: UnsafeMutableRawPointer?
) -> OSStatus {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            GlobalHotKey.shared.fire()
        }
    }
    return noErr
}
