import AppKit
import Carbon
import ScreenCaptureKit
import SwiftUI

struct SettingsPage: View {
    @ObservedObject var model: CaptureModel
    @ObservedObject private var settings = AppSettings.shared
    @State private var glossaryOpen = false
    @State private var appsOpen = false
    @State private var recordingHotKey = false
    @State private var hotKeyHover = false
    @State private var token = HuggingFaceToken.read()
    @State private var tokenNote = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Настройки")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(Palette.text)
                if !settings.saveError.isEmpty {
                    Text(settings.saveError)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.stop)
                }

                group("Запись") { recording }
                group("Распознавание") { recognition }
                group("Файлы") { files }
                group("Субтитры на экране") { overlay }
                group("Приватность и запуск") { privacy }
            }
            .padding(.horizontal, 28)
            .padding(.top, 28)
            .padding(.bottom, 32)
            .frame(maxWidth: 860, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if !ScreenCaptureAudioSource.supportsApplicationFilter, settings.value.audioSource != "system" {
                settings.update { $0.audioSource = "system" }
            }
        }
        .onChange(of: recordingHotKey) { _, recording in
            settings.suspendHotKey(recording)
        }
        .onDisappear {
            if recordingHotKey {
                recordingHotKey = false
            }
        }
        .sheet(isPresented: $glossaryOpen) {
            GlossarySheet(rules: settings.value.glossary) { rules in
                settings.update { $0.glossary = rules }
            }
        }
        .sheet(isPresented: $appsOpen) {
            ApplicationSheet(ids: settings.value.applicationIds) { ids in
                settings.update { $0.applicationIds = ids }
            }
        }
    }

    private var recording: some View {
        VStack(spacing: 0) {
            row("Источник звука", caption: nil) {
                Picker("Источник звука", selection: settings.edit(\.audioSource)) {
                    Text("Системный звук").tag("system")
                    if ScreenCaptureAudioSource.supportsApplicationFilter {
                        Text("Выбранные приложения").tag("applications")
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .tint(segmentSelected)
            }
            if settings.value.audioSource == "applications" {
                divider
                row("Приложения", caption: appCaption) {
                    Button("Выбрать…") { appsOpen = true }
                        .buttonStyle(.bordered)
                }
            }
            divider
            row("Не давать экрану засыпать", caption: "Иначе macOS перестаёт отдавать системный звук") {
                Toggle("Не давать экрану засыпать", isOn: settings.edit(\.preventSleep))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Palette.ok)
            }
            divider
            row("Автопауза в тишине", caption: "Не создаёт пустых сессий") {
                Toggle("Автопауза в тишине", isOn: settings.edit(\.pauseOnSilence))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Palette.ok)
            }
            divider
            row("Горячая клавиша", caption: hotKeyCaption) {
                hotKeyField
            }
        }
    }

    private var recognition: some View {
        VStack(spacing: 0) {
            row("Модель", caption: "Управление моделями — в разделе «Модели»") {
                if model.models.isEmpty {
                    Text("Нет модели")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.secondary)
                } else {
                    Picker("Модель", selection: modelSelection) {
                        ForEach(model.models) { item in
                            Text(modelTitle(item)).tag(item.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(model.isBusy)
                }
            }
            divider
            row("Чувствительность к паузам", caption: nil) {
                Slider(value: sensitivity, in: 0...1)
                    .tint(Palette.accent)
                    .frame(width: 180)
            }
            divider
            row("Глоссарий замен", caption: glossaryCaption) {
                Button("Изменить…") { glossaryOpen = true }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var files: some View {
        VStack(spacing: 0) {
            row("Папка для текстов", caption: settings.folderCaption) {
                Button("Выбрать…") { chooseFolder() }
                    .buttonStyle(.bordered)
            }
            divider
            row("Формат", caption: nil) {
                Picker("Формат", selection: settings.edit(\.format)) {
                    Text("MD").tag("md")
                    Text("TXT").tag("txt")
                    Text("SRT").tag("srt")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .tint(segmentSelected)
            }
            divider
            row("Автоудаление записей", caption: "Старые сессии удаляются вместе с текстом") {
                Picker("Автоудаление записей", selection: retention) {
                    Text("Никогда").tag(0)
                    Text("7 дней").tag(7)
                    Text("30 дней").tag(30)
                    Text("90 дней").tag(90)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var overlay: some View {
        VStack(spacing: 0) {
            row("Размер текста", caption: nil) {
                Slider(value: settings.edit(\.subtitleFontSize), in: 12...48)
                    .tint(Palette.accent)
                    .frame(width: 180)
            }
            divider
            row("Прозрачность фона", caption: nil) {
                Slider(value: settings.edit(\.subtitleOpacity), in: 0.35...1)
                    .tint(Palette.accent)
                    .frame(width: 180)
            }
            divider
            row("Строк одновременно", caption: nil) {
                Picker("Строк одновременно", selection: settings.edit(\.subtitleLines)) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .tint(segmentSelected)
            }
        }
    }

    private var privacy: some View {
        VStack(spacing: 0) {
            row("Только офлайн", caption: offlineCaption) {
                Toggle("Только офлайн", isOn: settings.edit(\.offline, restartService: true))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Palette.ok)
            }
            divider
            row("Запускать при входе в систему", caption: settings.loginNote.isEmpty ? nil : settings.loginNote) {
                Toggle("Запускать при входе в систему", isOn: settings.edit(\.launchAtLogin))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Palette.ok)
            }
            divider
            VStack(alignment: .leading, spacing: 8) {
                Text("Токен Hugging Face")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.text)
                Text("Для закрытых репозиториев. Хранится в Связке ключей, не в файле настроек.")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.tertiary)
                HStack(spacing: 10) {
                    SecureField("hf_…", text: $token)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.text)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(Palette.field, in: RoundedRectangle(cornerRadius: 8))
                    Button("Сохранить") { saveToken() }
                        .buttonStyle(.bordered)
                }
                if !tokenNote.isEmpty {
                    Text(tokenNote)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.secondary)
                }
            }
            .padding(14)
        }
    }

    private var hotKeyField: some View {
        HStack(spacing: 6) {
            Button(recordingHotKey ? "Клавиша…" : (settings.value.hotkey?.title ?? "Нет")) {
                recordingHotKey.toggle()
            }
            .buttonStyle(.bordered)
            .help("Нажмите и введите новое сочетание")
            .overlay {
                if recordingHotKey {
                    KeyCapture { event in
                        takeHotKey(event)
                    }
                    .frame(width: 0, height: 0)
                }
            }
            if settings.value.hotkey != nil {
                Button {
                    settings.update { $0.hotkey = nil }
                    recordingHotKey = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Palette.secondary)
                .help("Убрать сочетание")
                .opacity(hotKeyHover ? 1 : 0)
                .allowsHitTesting(hotKeyHover)
            }
        }
        .onHover { hotKeyHover = $0 }
    }

    private var sensitivity: Binding<Double> {
        Binding(
            get: { (0.85 - settings.value.vadThreshold) / 0.7 },
            set: { newValue in
                let clamped = min(1, max(0, newValue))
                settings.update { $0.vadThreshold = 0.85 - clamped * 0.7 }
            }
        )
    }

    private var retention: Binding<Int> {
        Binding(
            get: { settings.value.retentionDays ?? 0 },
            set: { newValue in
                settings.update { $0.retentionDays = newValue == 0 ? nil : newValue }
            }
        )
    }

    private var modelSelection: Binding<String> {
        Binding(
            get: { model.selectedID },
            set: { newValue in
                guard !newValue.isEmpty, newValue != model.selectedID else { return }
                Task { await model.activate(newValue) }
            }
        )
    }

    private var hotKeyCaption: String {
        if !settings.hotKeyError.isEmpty { return settings.hotKeyError }
        return "Старт и остановка записи"
    }

    private var glossaryCaption: String {
        if settings.value.glossary.isEmpty { return "Исправляет имена и термины" }
        let count = settings.value.glossary.count
        return "\(count) \(rulesWord(count))"
    }

    private var appCaption: String {
        if settings.value.applicationIds.isEmpty { return "Ничего не выбрано" }
        return settings.value.applicationIds.joined(separator: ", ")
    }

    private var offlineCaption: String {
        if model.isLive { return "Запись идёт: режим применится после остановки." }
        return "Запрещает любые сетевые запросы"
    }

    // NSSegmentedControl paints the selected segment with the system accent; a neutral bezel matches the mockup.
    private let segmentSelected = Color(red: 0x63 / 255, green: 0x63 / 255, blue: 0x66 / 255)

    private var divider: some View {
        Divider().overlay(Palette.border)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.tertiary)
                .padding(.leading, 1)
            content()
                .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func row<Control: View>(_ title: String, caption: String?, @ViewBuilder control: () -> Control) -> some View {
        let hasCaption = !(caption ?? "").isEmpty
        return HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.text)
                if let caption, hasCaption {
                    Text(caption)
                        .font(.system(size: 11))
                        .foregroundStyle(caption == settings.hotKeyError || caption == settings.loginNote ? Palette.stop : Palette.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, hasCaption ? 9 : 8)
        .frame(minHeight: hasCaption ? 50 : 40)
    }

    private func takeHotKey(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            recordingHotKey = false
            return
        }
        if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            settings.update { $0.hotkey = nil }
            recordingHotKey = false
            return
        }
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        guard !flags.isEmpty else { return }
        var modifiers = 0
        if flags.contains(.command) { modifiers |= Int(cmdKey) }
        if flags.contains(.option) { modifiers |= Int(optionKey) }
        if flags.contains(.shift) { modifiers |= Int(shiftKey) }
        if flags.contains(.control) { modifiers |= Int(controlKey) }
        settings.update {
            $0.hotkey = HotKeyCombo(keyCode: Int(event.keyCode), modifiers: modifiers)
        }
        recordingHotKey = false
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Выбрать"
        panel.message = "Папка для текстов"
        panel.directoryURL = settings.folderURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.update { $0.folder = url.path }
    }

    private func saveToken() {
        do {
            try HuggingFaceToken.write(token)
            tokenNote = token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Токен удалён"
                : "Токен сохранён в Связке ключей"
        } catch {
            tokenNote = error.localizedDescription
        }
    }

    private func modelTitle(_ item: ModelInfo) -> String {
        item.displayName
    }

    private func rulesWord(_ count: Int) -> String {
        let mod10 = count % 10
        let mod100 = count % 100
        if (11...14).contains(mod100) { return "замен" }
        if mod10 == 1 { return "замена" }
        if (2...4).contains(mod10) { return "замены" }
        return "замен"
    }
}

private struct GlossarySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rules: [GlossaryRule]

    var onSave: ([GlossaryRule]) -> Void

    init(rules: [GlossaryRule], onSave: @escaping ([GlossaryRule]) -> Void) {
        _rules = State(initialValue: rules.isEmpty ? [GlossaryRule(source: "", replacement: "")] : rules)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Глоссарий замен")
                .font(.system(size: 18, weight: .semibold))
            Text("Что распозналось → чем заменить. Пустое «на что» убирает слово. «ну» не трогает «нужен».")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(rules.indices, id: \.self) { index in
                        HStack(spacing: 8) {
                            TextField("ну", text: $rules[index].source)
                                .textFieldStyle(.roundedBorder)
                            Text("→")
                                .foregroundStyle(.secondary)
                            TextField("на что", text: $rules[index].replacement)
                                .textFieldStyle(.roundedBorder)
                            Button {
                                rules.remove(at: index)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
            HStack {
                Button("Добавить") {
                    rules.append(GlossaryRule(source: "", replacement: ""))
                }
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Готово") {
                    let cleaned = rules
                        .map { rule in
                            GlossaryRule(
                                source: rule.source.trimmingCharacters(in: .whitespacesAndNewlines),
                                replacement: rule.replacement)
                        }
                        .filter { !$0.source.isEmpty }
                    onSave(cleaned)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 360)
    }
}

private struct RunningApp: Identifiable {
    var id: String
    var name: String
}

private struct ApplicationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [RunningApp] = []
    @State private var selected: Set<String>
    @State private var error = ""

    var onSave: ([String]) -> Void

    init(ids: [String], onSave: @escaping ([String]) -> Void) {
        _selected = State(initialValue: Set(ids))
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Выбранные приложения")
                .font(.system(size: 18, weight: .semibold))
            Text("Звук только этих запущенных приложений. Остальные в запись не попадают.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            if !error.isEmpty {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
            List(apps) { app in
                Toggle(isOn: binding(app.id)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                        Text(app.id)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Готово") {
                    onSave(apps.map(\.id).filter { selected.contains($0) } + selected.filter { id in
                        !apps.contains { $0.id == id }
                    })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460, height: 420)
        .task { await load() }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(id) },
            set: { on in
                if on { selected.insert(id) } else { selected.remove(id) }
            }
        )
    }

    private func load() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mine = Bundle.main.bundleIdentifier
            var seen: [String: String] = [:]
            for app in content.applications {
                let id = app.bundleIdentifier
                if id.isEmpty || id == mine || seen[id] != nil { continue }
                let name = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
                seen[id] = name.isEmpty ? id : name
            }
            apps = seen
                .map { RunningApp(id: $0.key, name: $0.value) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct KeyCapture: NSViewRepresentable {
    var onKey: (NSEvent) -> Void

    func makeNSView(context: Context) -> KeyCaptureView {
        let view = KeyCaptureView()
        view.onKey = onKey
        return view
    }

    func updateNSView(_ nsView: KeyCaptureView, context: Context) {
        nsView.onKey = onKey
        DispatchQueue.main.async {
            nsView.window?.makeFirstResponder(nsView)
        }
    }
}

private final class KeyCaptureView: NSView {
    var onKey: ((NSEvent) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        onKey?(event)
    }
}
