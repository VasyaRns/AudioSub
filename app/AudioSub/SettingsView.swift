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
    @FocusState private var hotKeyFieldFocused: Bool
    @FocusState private var hotKeyClearFocused: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var token = HuggingFaceToken.read()
    @State private var tokenNote = ""

    var body: some View {
        GeometryReader { proxy in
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
                // Ровно ширина панели, не .infinity: иначе документ шире окна и после прокрутки пусто.
                .frame(width: proxy.size.width, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
        }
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
                .frame(minHeight: 28)
            }
            if settings.value.audioSource == "applications" {
                divider
                row("Приложения", caption: appCaption) {
                    Button("Выбрать…") { appsOpen = true }
                        .buttonStyle(FieldButtonStyle())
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
            row("Модель", caption: modelCaption) {
                if model.models.isEmpty {
                    Text("Нет модели")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.secondary)
                } else {
                    MenuField(
                        selection: modelSelection,
                        options: model.models.map { ($0.id, modelTitle($0)) })
                        .allowsHitTesting(modelLockedReason == nil)
                }
            }
            divider
            row("Чувствительность к паузам", caption: nil) {
                valueSlider(sensitivity, in: 0...1, number: sensitivityPercent, numberRange: 0...100, suffix: "%")
            }
            divider
            row("Отбрасывать очень короткие фразы", caption: "Короче 0,4 с или двух символов не пишутся") {
                Toggle("Отбрасывать очень короткие фразы", isOn: settings.edit(\.dropShortPhrases))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Palette.ok)
            }
            divider
            row("Глоссарий замен", caption: glossaryCaption) {
                Button("Изменить…") { glossaryOpen = true }
                    .buttonStyle(FieldButtonStyle())
            }
        }
    }

    private var files: some View {
        VStack(spacing: 0) {
            row("Папка для текстов", caption: settings.folderCaption) {
                Button("Выбрать…") { chooseFolder() }
                    .buttonStyle(FieldButtonStyle())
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
                .frame(minHeight: 28)
            }
            divider
            row("Автоудаление записей", caption: "Старые сессии удаляются вместе с текстом") {
                MenuField(
                    selection: retention,
                    options: [(0, "Никогда"), (7, "7 дней"), (30, "30 дней"), (90, "90 дней")])
            }
        }
    }

    private var overlay: some View {
        VStack(spacing: 0) {
            SubtitlePreview(style: previewStyle)
                .frame(height: 236)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(10)
            divider
            row("Размер текста", caption: nil) {
                valueSlider(fontSlider, in: 14...40, number: fontPoints, numberRange: 14...40, suffix: "пт")
            }
            divider
            row("Непрозрачность фона", caption: nil) {
                valueSlider(opacitySlider, in: 0...1, number: opacityPoints, numberRange: 0...100, suffix: "%")
            }
            divider
            row(
                "Максимум строк",
                caption: "Сколько строк текста видно на экране. Старые строки исчезают."
            ) {
                Picker("Максимум строк", selection: settings.edit(\.subtitleLines)) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(minHeight: 28)
            }
            divider
            row("Ширина окна", caption: nil) {
                valueSlider(widthSlider, in: 30...80, number: widthPoints, numberRange: 30...80, suffix: "%")
            }
            divider
            row(
                "Подгонять размер под лимит строк",
                caption: "Если текст не влезает, шрифт уменьшается (не меньше 70 % от выбранного)"
            ) {
                Toggle("Подгонять размер под лимит строк", isOn: settings.edit(\.subtitleFit))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Palette.ok)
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
                        .buttonStyle(FieldButtonStyle())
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
            .buttonStyle(FieldButtonStyle())
            .help("Нажмите и введите новое сочетание")
            .focused($hotKeyFieldFocused)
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
                }                 label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.secondary)
                .help("Убрать сочетание")
                .accessibilityLabel("Сбросить горячую клавишу")
                .focused($hotKeyClearFocused)
                .opacity(showsHotKeyClear ? 1 : 0)
                .allowsHitTesting(showsHotKeyClear)
            }
        }
        .onHover { hotKeyHover = $0 }
    }

    // Курсор VoiceOver не наводит мышь и может не переносить фокус, поэтому при VoiceOver крестик виден всегда.
    private var showsHotKeyClear: Bool {
        hotKeyHover || hotKeyFieldFocused || hotKeyClearFocused || voiceOver
    }

    private var sensitivity: Binding<Double> {
        Binding(
            get: {
                let raw = (0.85 - settings.value.vadThreshold) / 0.7
                return min(1, max(0, (raw * 100).rounded() / 100))
            },
            set: { newValue in
                let clamped = min(1, max(0, (newValue * 100).rounded() / 100))
                let threshold = 0.85 - clamped * 0.7
                guard abs(settings.value.vadThreshold - threshold) > 0.0001 else { return }
                settings.update { $0.vadThreshold = threshold }
            }
        )
    }

    private var sensitivityPercent: Binding<Int> {
        Binding(
            get: { Int((sensitivity.wrappedValue * 100).rounded()) },
            set: { sensitivity.wrappedValue = Double($0) / 100 }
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

    private var previewStyle: SubtitleStyle {
        SubtitleStyle(
            fontSize: settings.value.subtitleFontSize,
            opacity: settings.value.subtitleOpacity,
            lineLimit: settings.value.subtitleLines,
            widthPercent: settings.value.subtitleWidth,
            fit: settings.value.subtitleFit)
    }

    private var fontSlider: Binding<Double> {
        Binding(
            get: { min(40, max(14, settings.value.subtitleFontSize.rounded())) },
            set: { newValue in
                let rounded = min(40, max(14, newValue.rounded()))
                guard settings.value.subtitleFontSize != rounded else { return }
                settings.update { $0.subtitleFontSize = rounded }
            }
        )
    }

    private var fontPoints: Binding<Int> {
        Binding(
            get: { Int(fontSlider.wrappedValue.rounded()) },
            set: { fontSlider.wrappedValue = Double($0) }
        )
    }

    private var opacitySlider: Binding<Double> {
        Binding(
            get: { min(1, max(0, (settings.value.subtitleOpacity * 100).rounded() / 100)) },
            set: { newValue in
                let stored = min(100, max(0, (newValue * 100).rounded())) / 100
                guard abs(settings.value.subtitleOpacity - stored) > 0.0001 else { return }
                settings.update { $0.subtitleOpacity = stored }
            }
        )
    }

    private var opacityPoints: Binding<Int> {
        Binding(
            get: { Int((opacitySlider.wrappedValue * 100).rounded()) },
            set: { opacitySlider.wrappedValue = Double($0) / 100 }
        )
    }

    private var widthSlider: Binding<Double> {
        Binding(
            get: { Double(min(80, max(30, settings.value.subtitleWidth))) },
            set: { newValue in
                let rounded = min(80, max(30, Int(newValue.rounded())))
                guard settings.value.subtitleWidth != rounded else { return }
                settings.update { $0.subtitleWidth = rounded }
            }
        )
    }

    private var widthPoints: Binding<Int> {
        Binding(
            get: { Int(widthSlider.wrappedValue.rounded()) },
            set: { widthSlider.wrappedValue = Double($0) }
        )
    }

    /// Дорожка 180 и колонка значения 64. Без `step`: иначе macOS рисует метки под ползунком.
    private func valueSlider(
        _ value: Binding<Double>,
        in range: ClosedRange<Double>,
        number: Binding<Int>,
        numberRange: ClosedRange<Int>,
        suffix: String
    ) -> some View {
        HStack(spacing: 10) {
            Slider(value: value, in: range)
                .tint(Palette.accent)
                .frame(width: 180)
            NumberField(value: number, range: numberRange, suffix: suffix)
                .frame(width: 64)
        }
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

    private var modelLockedReason: String? {
        if model.isRecording { return "Запись идёт: модель сменится после остановки." }
        if model.isBusy { return "Сейчас модель нельзя сменить." }
        return nil
    }

    private var modelCaption: String {
        modelLockedReason ?? "Управление моделями — в разделе «Модели»"
    }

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
        HistoryFormat.plural(count, one: "замена", few: "замены", many: "замен")
    }
}

private struct MenuField<T: Hashable>: View {
    var selection: Binding<T>
    var options: [(T, String)]

    var body: some View {
        let current = options.first { $0.0 == selection.wrappedValue }?.1 ?? ""
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button(option.1) { selection.wrappedValue = option.0 }
            }
        } label: {
            HStack(spacing: 6) {
                Text(current)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FieldButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 6))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

private struct NumberField: View {
    var value: Binding<Int>
    var range: ClosedRange<Int>
    var suffix: String

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: $text)
                .focused($focused)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity)
                .onSubmit { commit() }
            Text(suffix)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.text)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing)
        .contentShape(Rectangle())
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 6))
        .onAppear { sync() }
        .onChange(of: value.wrappedValue) { _, _ in
            if !focused { sync() }
        }
        .onChange(of: focused) { _, on in
            if !on { commit() }
        }
    }

    private func sync() {
        text = String(value.wrappedValue)
    }

    private func commit() {
        let digits = text.filter(\.isNumber)
        guard let number = Int(digits) else {
            sync()
            return
        }
        let clamped = min(range.upperBound, max(range.lowerBound, number))
        if clamped != value.wrappedValue {
            value.wrappedValue = clamped
        }
        text = String(clamped)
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
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel("Удалить правило")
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
