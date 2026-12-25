import AppKit
import Carbon
import SwiftUI

struct SettingsPage: View {
    @ObservedObject var model: CaptureModel
    @ObservedObject var settings: AppSettings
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
                VStack(alignment: .leading, spacing: SpaceToken.page) {
                    Text("Настройки")
                        .font(TypeToken.font(TypeToken.pageTitle, weight: .bold))
                        .foregroundStyle(ColorToken.text)
                        .accessibilityAddTraits(.isHeader)
                    if !settings.saveError.isEmpty {
                        Text(settings.saveError)
                            .font(TypeToken.font(TypeToken.footnote))
                            .foregroundStyle(ColorToken.stop)
                    }

                    group("Запись") { recording }
                    group("Распознавание") { recognition }
                    group("Файлы") { files }
                    group("Субтитры на экране") { overlay }
                    group("Приватность и запуск") { privacy }
                }
                .padding(.horizontal, SpaceToken.settingsPage)
                .padding(.top, SpaceToken.settingsPage)
                .padding(.bottom, SpaceToken.modelsPage)
                .frame(maxWidth: 860, alignment: .leading)
                // Ровно ширина панели, не .infinity: иначе документ шире окна и после прокрутки пусто.
                .frame(width: proxy.size.width, alignment: .center)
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
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Настройки")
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
                .accessibilityLabel("Источник звука")
            }
            if settings.value.audioSource == "applications" {
                divider
                row("Приложения", caption: appCaption) {
                    Button("Выбрать…") { appsOpen = true }
                        .buttonStyle(FieldButtonStyle())
                        .accessibilityLabel("Выбрать приложения")
                }
            }
            divider
            row("Не давать экрану засыпать", caption: "Иначе macOS перестаёт отдавать системный звук") {
                Toggle("Не давать экрану засыпать", isOn: settings.edit(\.preventSleep))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Не давать экрану засыпать")
            }
            divider
            row("Автопауза в тишине", caption: "Не создаёт пустых сессий") {
                Toggle("Автопауза в тишине", isOn: settings.edit(\.pauseOnSilence))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Автопауза в тишине")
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
                        .font(TypeToken.font(TypeToken.body))
                        .foregroundStyle(ColorToken.secondary)
                } else {
                    MenuField(
                        selection: modelSelection,
                        options: model.models.map { ($0.id, modelTitle($0)) },
                        accessibilityName: "Модель")
                        .allowsHitTesting(modelLockedReason == nil)
                }
            }
            divider
            row("Чувствительность к паузам", caption: nil) {
                valueSlider(sensitivity, in: 0...1, number: sensitivityPercent, numberRange: 0...100, suffix: "%")
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Чувствительность к паузам")
            }
            divider
            row("Отбрасывать очень короткие фразы", caption: "Короче 0,4 с или двух символов не пишутся") {
                Toggle("Отбрасывать очень короткие фразы", isOn: settings.edit(\.dropShortPhrases))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Отбрасывать очень короткие фразы")
            }
            divider
            row("Глоссарий замен", caption: glossaryCaption) {
                Button("Изменить…") { glossaryOpen = true }
                    .buttonStyle(FieldButtonStyle())
                    .accessibilityLabel("Изменить глоссарий")
            }
        }
    }

    private var files: some View {
        VStack(spacing: 0) {
            row("Папка для текстов", caption: settings.folderCaption) {
                Button("Выбрать…") { chooseFolder() }
                    .buttonStyle(FieldButtonStyle())
                    .accessibilityLabel("Выбрать папку для текстов")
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
                .accessibilityLabel("Формат")
            }
            divider
            row("Автоудаление записей", caption: "Старые сессии удаляются вместе с текстом") {
                MenuField(
                    selection: retention,
                    options: [(0, "Никогда"), (7, "7 дней"), (30, "30 дней"), (90, "90 дней")],
                    accessibilityName: "Автоудаление записей")
            }
        }
    }

    private var overlay: some View {
        VStack(spacing: 0) {
            SubtitlePreview(settings: settings.value)
                .frame(height: 236)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(10)
            divider
            row("Использовать микрофон", caption: "Второй канал субтитров. Доступ спрашивается только при старте записи.") {
                Toggle("Использовать микрофон", isOn: settings.edit(\.microphoneEnabled))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Использовать микрофон")
            }
            divider
            row("Размер текста", caption: nil) {
                valueSlider(fontSlider, in: 18...50, number: fontPoints, numberRange: 18...50, suffix: "пт")
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Размер текста")
            }
            divider
            row("Непрозрачность фона", caption: nil) {
                valueSlider(opacitySlider, in: 0...1, number: opacityPoints, numberRange: 0...100, suffix: "%")
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Непрозрачность фона")
            }
            divider
            row("Непрозрачность текста", caption: nil) {
                valueSlider(textOpacitySlider, in: 0...1, number: textOpacityPoints, numberRange: 0...100, suffix: "%")
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Непрозрачность текста")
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
                    Text("4").tag(4)
                    Text("5").tag(5)
                    Text("6").tag(6)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(minHeight: 28)
                .accessibilityLabel("Максимум строк")
            }
            divider
            row("Цвет системного звука", caption: nil) {
                ColorPicker("Цвет системного звука", selection: sysColor, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("Цвет системного звука")
            }
            divider
            row("Цвет микрофона", caption: nil) {
                ColorPicker("Цвет микрофона", selection: micColor, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("Цвет микрофона")
            }
            divider
            row("Цвет фона", caption: nil) {
                ColorPicker("Цвет фона", selection: backgroundColor, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("Цвет фона")
            }
            divider
            row("Сворачивать молчащий канал", caption: "Секунды тишины, после которых область закрывается") {
                valueSlider(collapseSlider, in: 1...30, number: collapsePoints, numberRange: 1...30, suffix: "с")
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Сворачивать молчащий канал")
            }
            divider
            row("Автоскрытие окна", caption: "После тишины плашка плавно прячется. Новая речь возвращает её.") {
                Toggle("Автоскрытие окна", isOn: settings.edit(\.subtitleAutohide))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Автоскрытие окна")
            }
            if settings.value.subtitleAutohide {
                divider
                row("Ждать перед скрытием", caption: nil) {
                    valueSlider(autohideSlider, in: 1...30, number: autohidePoints, numberRange: 1...30, suffix: "с")
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Ждать перед скрытием")
                }
            }
            divider
            row("Сбросить цвета и фон", caption: nil) {
                Button("Сбросить") {
                    settings.update {
                        $0.subtitleSysColor = "#FFFFFF"
                        $0.subtitleMicColor = "#9FE8C7"
                        $0.subtitleBackground = "#000000"
                    }
                }
                .accessibilityLabel("Сбросить цвета и фон")
            }
        }
    }

    private var privacy: some View {
        VStack(spacing: 0) {
            row("Только офлайн", caption: offlineCaption) {
                Toggle("Только офлайн", isOn: settings.edit(\.offline, restartService: true))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Только офлайн")
            }
            divider
            row("Запускать при входе в систему", caption: settings.loginNote.isEmpty ? nil : settings.loginNote) {
                Toggle("Запускать при входе в систему", isOn: settings.edit(\.launchAtLogin))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(ColorToken.ok)
                    .accessibilityLabel("Запускать при входе в систему")
            }
            divider
            VStack(alignment: .leading, spacing: SpaceToken.inline) {
                Text("Токен Hugging Face")
                    .font(TypeToken.font(TypeToken.body, weight: .medium))
                    .foregroundStyle(ColorToken.text)
                Text("Для закрытых репозиториев. Хранится в Связке ключей, не в файле настроек.")
                    .font(TypeToken.font(TypeToken.footnote))
                    .foregroundStyle(ColorToken.tertiary)
                HStack(spacing: SpaceToken.control) {
                    SecureField("hf_…", text: $token)
                        .textFieldStyle(.plain)
                        .font(TypeToken.font(TypeToken.body))
                        .foregroundStyle(ColorToken.text)
                        .padding(.horizontal, SpaceToken.control)
                        .frame(height: 32)
                        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
                        .accessibilityLabel("Токен Hugging Face")
                    Button("Сохранить") { saveToken() }
                        .buttonStyle(FieldButtonStyle())
                        .accessibilityLabel("Сохранить токен Hugging Face")
                }
                if !tokenNote.isEmpty {
                    Text(tokenNote)
                        .font(TypeToken.font(TypeToken.footnote))
                        .foregroundStyle(ColorToken.secondary)
                }
            }
            .padding(SpaceToken.list)
        }
    }

    private var hotKeyField: some View {
        HStack(spacing: SpaceToken.chip) {
            Button(recordingHotKey ? "Клавиша…" : (settings.value.hotkey?.title ?? "Нет")) {
                recordingHotKey.toggle()
            }
            .buttonStyle(FieldButtonStyle())
            .help("Нажмите и введите новое сочетание")
            .accessibilityLabel("Горячая клавиша")
            .accessibilityValue(recordingHotKey ? "Ожидание сочетания" : (settings.value.hotkey?.title ?? "Нет"))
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
                        .font(TypeToken.font(TypeToken.caption, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .foregroundStyle(ColorToken.secondary)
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

    private var fontSlider: Binding<Double> {
        Binding(
            get: { min(50, max(18, settings.value.subtitleFontSize.rounded())) },
            set: { newValue in
                let rounded = min(50, max(18, newValue.rounded()))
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

    private var textOpacitySlider: Binding<Double> {
        Binding(
            get: { min(1, max(0, (settings.value.subtitleTextOpacity * 100).rounded() / 100)) },
            set: { newValue in
                let stored = min(100, max(0, (newValue * 100).rounded())) / 100
                guard abs(settings.value.subtitleTextOpacity - stored) > 0.0001 else { return }
                settings.update { $0.subtitleTextOpacity = stored }
            }
        )
    }

    private var textOpacityPoints: Binding<Int> {
        Binding(
            get: { Int((textOpacitySlider.wrappedValue * 100).rounded()) },
            set: { textOpacitySlider.wrappedValue = Double($0) / 100 }
        )
    }

    private var collapseSlider: Binding<Double> {
        Binding(
            get: { Double(min(30, max(1, settings.value.subtitleCollapseS))) },
            set: { settings.update { $0.subtitleCollapseS = min(30, max(1, Int($0.rounded()))) } }
        )
    }

    private var collapsePoints: Binding<Int> {
        Binding(
            get: { min(30, max(1, settings.value.subtitleCollapseS)) },
            set: { collapseSlider.wrappedValue = Double($0) }
        )
    }

    private var autohideSlider: Binding<Double> {
        Binding(
            get: { Double(min(30, max(1, settings.value.subtitleAutohideS))) },
            set: { settings.update { $0.subtitleAutohideS = min(30, max(1, Int($0.rounded()))) } }
        )
    }

    private var autohidePoints: Binding<Int> {
        Binding(
            get: { min(30, max(1, settings.value.subtitleAutohideS)) },
            set: { autohideSlider.wrappedValue = Double($0) }
        )
    }

    private var sysColor: Binding<Color> {
        colorBinding(\.subtitleSysColor, fallback: "#FFFFFF")
    }

    private var micColor: Binding<Color> {
        colorBinding(\.subtitleMicColor, fallback: "#9FE8C7")
    }

    private var backgroundColor: Binding<Color> {
        colorBinding(\.subtitleBackground, fallback: "#000000")
    }

    private func colorBinding(_ keyPath: WritableKeyPath<SettingsDocument, String>, fallback: String) -> Binding<Color> {
        Binding(
            get: {
                Color(nsColor: CaptionPaint.color(settings.value[keyPath: keyPath], fallback: CaptionPaint.color(fallback, fallback: .white)))
            },
            set: { newValue in
                settings.update { $0[keyPath: keyPath] = CaptionPaint.hex(from: newValue) }
            }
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
                .tint(ColorToken.accent)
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
        Divider().overlay(ColorToken.border)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: SpaceToken.inline) {
            Text(title)
                .font(TypeToken.font(TypeToken.caption, weight: .medium))
                .foregroundStyle(ColorToken.tertiary)
                .padding(.leading, SpaceToken.hairline)
                .accessibilityAddTraits(.isHeader)
            content()
                .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
        }
    }

    private func row<Control: View>(_ title: String, caption: String?, @ViewBuilder control: () -> Control) -> some View {
        let hasCaption = !(caption ?? "").isEmpty
        return HStack(alignment: .center, spacing: SpaceToken.section) {
            VStack(alignment: .leading, spacing: SpaceToken.tight) {
                Text(title)
                    .font(TypeToken.font(TypeToken.body, weight: .medium))
                    .foregroundStyle(ColorToken.text)
                if let caption, hasCaption {
                    Text(caption)
                        .font(TypeToken.font(TypeToken.caption))
                        .foregroundStyle(caption == settings.hotKeyError || caption == settings.loginNote ? ColorToken.stop : ColorToken.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: SpaceToken.card)
            control()
        }
        .padding(.horizontal, SpaceToken.list)
        .padding(.vertical, hasCaption ? SpaceToken.row : SpaceToken.inline)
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
    var accessibilityName: String

    var body: some View {
        let current = options.first { $0.0 == selection.wrappedValue }?.1 ?? ""
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button(option.1) { selection.wrappedValue = option.0 }
            }
        } label: {
            HStack(spacing: SpaceToken.chip) {
                Text(current)
                    .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                    .foregroundStyle(ColorToken.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(TypeToken.font(TypeToken.compact, weight: .semibold))
                    .foregroundStyle(ColorToken.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, SpaceToken.control)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.chip))
        }
        .menuStyle(.button)
        .buttonStyle(PressableButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(current)
    }
}

private struct FieldButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TypeToken.font(TypeToken.footnote, weight: .medium))
            .foregroundStyle(ColorToken.text)
            .padding(.horizontal, SpaceToken.control)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
            .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.chip))
            .opacity(configuration.isPressed ? PressableButtonStyle.pressedOpacity : 1)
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
                .foregroundStyle(ColorToken.text)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity)
                .onSubmit { commit() }
            Text(suffix)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ColorToken.text)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing)
        .contentShape(Rectangle())
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 6))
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
        VStack(alignment: .leading, spacing: SpaceToken.section) {
            Text("Глоссарий замен")
                .font(TypeToken.font(TypeToken.sheetTitle, weight: .semibold))
                .foregroundStyle(ColorToken.text)
                .accessibilityAddTraits(.isHeader)
            Text("Что распозналось → чем заменить. Пустое «на что» убирает слово. «ну» не трогает «нужен».")
                .font(TypeToken.font(TypeToken.footnote))
                .foregroundStyle(ColorToken.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: SpaceToken.inline) {
                    ForEach(rules.indices, id: \.self) { index in
                        HStack(spacing: SpaceToken.inline) {
                            sheetField("ну", text: $rules[index].source, label: "Что распозналось")
                            Text("→")
                                .foregroundStyle(ColorToken.secondary)
                                .accessibilityHidden(true)
                            sheetField("на что", text: $rules[index].replacement, label: "Чем заменить")
                            Button {
                                rules.remove(at: index)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(ColorToken.secondary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel("Удалить правило")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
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
        .padding(SpaceToken.sheet)
        .frame(width: 520, height: 360)
        .background(ColorToken.window)
        .preferredColorScheme(.dark)
        .presentationBackground(ColorToken.window)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Глоссарий замен")
    }

    private func sheetField(_ prompt: String, text: Binding<String>, label: String) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain)
            .font(TypeToken.font(TypeToken.body))
            .foregroundStyle(ColorToken.text)
            .padding(.horizontal, SpaceToken.inline)
            .frame(height: 28)
            .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
            .accessibilityLabel(label)
    }
}

private struct ApplicationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [ShareableApp] = []
    @State private var selected: Set<String>
    @State private var error = ""

    var onSave: ([String]) -> Void

    init(ids: [String], onSave: @escaping ([String]) -> Void) {
        _selected = State(initialValue: Set(ids))
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SpaceToken.section) {
            Text("Выбранные приложения")
                .font(TypeToken.font(TypeToken.sheetTitle, weight: .semibold))
                .foregroundStyle(ColorToken.text)
                .accessibilityAddTraits(.isHeader)
            Text("Звук только этих запущенных приложений. Остальные в запись не попадают.")
                .font(TypeToken.font(TypeToken.footnote))
                .foregroundStyle(ColorToken.secondary)
            if !error.isEmpty {
                Text(error)
                    .font(TypeToken.font(TypeToken.footnote))
                    .foregroundStyle(ColorToken.stop)
            }
            List(apps) { app in
                Toggle(isOn: binding(app.id)) {
                    VStack(alignment: .leading, spacing: SpaceToken.tight) {
                        Text(app.name)
                            .foregroundStyle(ColorToken.text)
                        Text(app.id)
                            .font(TypeToken.font(TypeToken.caption))
                            .foregroundStyle(ColorToken.secondary)
                    }
                }
                .toggleStyle(.checkbox)
                .tint(ColorToken.accent)
                .accessibilityLabel(app.name)
                .accessibilityValue(app.id)
                .listRowBackground(ColorToken.card)
            }
            .scrollContentBackground(.hidden)
            .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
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
        .padding(SpaceToken.sheet)
        .frame(width: 460, height: 420)
        .background(ColorToken.window)
        .preferredColorScheme(.dark)
        .presentationBackground(ColorToken.window)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Выбранные приложения")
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
            apps = try await ScreenCaptureAudioSource.runningApplications()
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
