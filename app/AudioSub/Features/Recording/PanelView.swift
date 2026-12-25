import AppKit
import SwiftUI

struct PanelView: View {
    @ObservedObject var model: CaptureModel
    @ObservedObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: SpaceToken.list) {
            header
            recordButton
            meter
            card
            modelRow
            Rectangle()
                .fill(ColorToken.border)
                .frame(height: 1)
                .accessibilityHidden(true)
            actions
            if let hotkey = settings.value.hotkey?.title {
                Text("\(hotkey) — старт и остановка с клавиатуры")
                    .font(TypeToken.font(TypeToken.caption))
                    .foregroundStyle(ColorToken.tertiary)
            }
        }
        .padding(SpaceToken.panel)
        .frame(width: 320, alignment: .leading)
        .background(ColorToken.card)
        .overlay {
            RoundedRectangle(cornerRadius: RadiusToken.menuBar)
                .strokeBorder(ColorToken.border, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: RadiusToken.menuBar))
        .tint(ColorToken.accent)
        .preferredColorScheme(.dark)
        .onAppear {
            Task {
                if !model.isBusy {
                    await model.refresh()
                }
                await model.refreshLastSession()
            }
        }
        .onChange(of: model.isRecording) { _, recording in
            guard !recording else { return }
            Task { await model.refreshLastSession() }
        }
    }

    private var header: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: SpaceToken.inline) {
                statusMark
                Text(statusTitle)
                    .font(TypeToken.font(TypeToken.headline, weight: .semibold))
                    .foregroundStyle(ColorToken.text)
                Spacer(minLength: SpaceToken.inline)
                Text(clock(context.date))
                    .font(TypeToken.font(TypeToken.footnoteLoose, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ColorToken.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(statusTitle)
            .accessibilityValue(clock(context.date))
        }
        .frame(height: 18)
    }

    /// Запись — залитый круг, покой — кольцо: статус читается и без цвета.
    private var statusMark: some View {
        Group {
            if model.isRecording {
                Circle()
                    .fill(ColorToken.stop)
            } else {
                Circle()
                    .strokeBorder(ColorToken.tertiary, lineWidth: 1.5)
            }
        }
        .frame(width: 9, height: 9)
        .accessibilityHidden(true)
    }

    private var recordButton: some View {
        Button {
            Task {
                if model.canStop {
                    await model.recording.stop()
                } else {
                    await model.recording.start()
                }
            }
        } label: {
            Text(model.isRecording ? "Остановить запись" : "Начать запись")
                .font(TypeToken.font(TypeToken.body, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .contentShape(Rectangle())
                .background(model.isRecording ? ColorToken.stop : ColorToken.accent, in: RoundedRectangle(cornerRadius: RadiusToken.control))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(model.phase == .stopping || (model.isBusy && !model.canStop))
        .accessibilityLabel(model.isRecording ? "Остановить запись" : "Начать запись")
    }

    private var meter: some View {
        MeterView(levels: model.meter, active: model.isRecording, style: .panel)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Уровень звука")
            .accessibilityValue(model.isRecording ? "Идёт запись" : "Запись не идёт")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: SpaceToken.sm) {
            Text(cardTitle)
                .font(TypeToken.font(TypeToken.caption))
                .foregroundStyle(ColorToken.secondary)
            Text(cardBody)
                .font(TypeToken.font(TypeToken.body))
                .foregroundStyle(ColorToken.text)
                .lineSpacing(SpaceToken.xs)
                .fixedSize(horizontal: false, vertical: true)
            if model.isRecording, model.droppedSeconds >= 0.05 {
                Text("Пропущено \(formatDropped(model.droppedSeconds)) с звука: распознавание не успевает")
                    .font(TypeToken.font(TypeToken.caption))
                    .foregroundStyle(ColorToken.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = model.microphoneProblem, !problem.isEmpty {
                Text(problem)
                    .font(TypeToken.font(TypeToken.caption))
                    .foregroundStyle(ColorToken.stop)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Ошибка микрофона")
                    .accessibilityValue(problem)
            }
            if case .failed(_, true) = model.phase, !model.isRecording {
                Button {
                    model.openSettings()
                } label: {
                    Text("Открыть настройки")
                        .font(TypeToken.font(TypeToken.body, weight: .medium))
                        .foregroundStyle(ColorToken.accent)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
            }
            if case .installing(let progress) = model.phase {
                ProgressView(value: progress.fraction)
                    .progressViewStyle(.linear)
                    .tint(ColorToken.accent)
                    .accessibilityLabel("Установка")
                    .accessibilityValue(progress.title)
                if !progress.detail.isEmpty {
                    Text(progress.detail)
                        .font(TypeToken.font(TypeToken.caption))
                        .foregroundStyle(ColorToken.secondary)
                        .lineLimit(1)
                }
            }
            if model.offersInstall || model.isInstalling {
                Button {
                    Task { await model.install() }
                } label: {
                    Text("Установить")
                        .font(TypeToken.font(TypeToken.body, weight: .medium))
                        .foregroundStyle(ColorToken.accent)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(model.isInstalling)
                .opacity(model.isInstalling ? 0.45 : 1)
            }
        }
        .padding([.horizontal, .top], SpaceToken.card)
        .padding(.bottom, SpaceToken.list)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.card))
        .accessibilityElement(children: .contain)
    }

    private var modelRow: some View {
        VStack(alignment: .trailing, spacing: SpaceToken.sm) {
            HStack(spacing: SpaceToken.inline) {
                Text("Модель")
                    .font(TypeToken.font(TypeToken.bodyLoose))
                    .foregroundStyle(ColorToken.secondary)
                    .accessibilityHidden(true)
                Spacer(minLength: SpaceToken.inline)
                modelMenu
            }
            if model.isRecording {
                Text("Запись идёт: модель сменится после остановки")
                    .font(TypeToken.font(TypeToken.caption))
                    .foregroundStyle(ColorToken.tertiary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    @ViewBuilder
    private var modelMenu: some View {
        if model.models.isEmpty {
            modelMenuLabel("Нет модели")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Модель")
                .accessibilityValue("Нет модели")
        } else {
            Menu {
                ForEach(model.models) { item in
                    Button(item.displayName) {
                        Task { await model.activate(item.id) }
                    }
                }
            } label: {
                modelMenuLabel(selectedModelName)
            }
            // `.borderlessButton` отдаёт метку AppKit: тот рисует только текст и иконку, без фона и в своём порядке.
            .menuStyle(.button)
            .buttonStyle(PressableButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(!model.isBusy)
            .opacity(model.isBusy && !model.isRecording ? 0.45 : 1)
            .accessibilityLabel("Модель")
            .accessibilityValue(selectedModelName)
        }
    }

    private func modelMenuLabel(_ title: String) -> some View {
        HStack(spacing: SpaceToken.menu) {
            Text(title)
                .font(TypeToken.font(TypeToken.bodyLoose))
                .foregroundStyle(ColorToken.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(TypeToken.font(TypeToken.caption, weight: .semibold))
                .foregroundStyle(ColorToken.secondary)
                .accessibilityHidden(true)
        }
        .padding(.leading, SpaceToken.control)
        .padding(.trailing, SpaceToken.menu)
        .frame(height: 30)
        .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
    }

    private var actions: some View {
        HStack(spacing: SpaceToken.inline) {
            Button {
                open(AppSection.dashboard)
            } label: {
                HStack(spacing: SpaceToken.inline) {
                    Image(systemName: "square.grid.2x2")
                        .font(TypeToken.font(TypeToken.headline, weight: .medium))
                    Text("Открыть окно")
                }
                .font(TypeToken.font(TypeToken.body, weight: .medium))
                .foregroundStyle(ColorToken.text)
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
                .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("Открыть окно")
            iconButton("folder", label: "Открыть папку") {
                model.openFolder()
            }
            iconButton("slider.horizontal.3", label: "Настройки") {
                open(AppSection.settings)
            }
        }
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(TypeToken.font(TypeToken.callout, weight: .medium))
                .foregroundStyle(ColorToken.text)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.control))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }

    private func open(_ section: AppSection) {
        model.requestedSection = section.rawValue
        // Окно одно: закрытое openWindow создаёт заново, открытое — выводит вперёд.
        // Процесс не завершается: см. applicationShouldTerminateAfterLastWindowClosed.
        openWindow(id: MainWindow.windowID)
        // У меню-бар приложения нет Dock-иконки: без активации окно откроется под чужими.
        NSApp.activate()
    }

    private var selectedModelName: String {
        if let item = model.models.first(where: { $0.id == model.selectedID }) {
            return item.displayName
        }
        if model.selectedID.isEmpty { return "Нет модели" }
        return ModelInfo.title(id: model.selectedID)
    }

    private var statusTitle: String {
        model.isRecording ? "Идёт запись" : "Остановлено"
    }

    private var cardTitle: String {
        if model.isRecording { return "Сейчас" }
        if case .failed = model.phase { return "Ошибка" }
        if model.isInstalling { return "Установка" }
        return "Последняя сессия"
    }

    private var cardBody: String {
        if model.isRecording {
            return model.liveLine.isEmpty ? "Слушаю…" : model.liveLine
        }
        if case .failed(let message, _) = model.phase {
            return message
        }
        if case .installing(let progress) = model.phase {
            return progress.title
        }
        guard let session = model.lastSession else { return "Записей пока нет" }
        let time = HistoryFormat.clock(session.startedAt, seconds: false)
        let duration = HistoryFormat.duration(session.durationS)
        let words = HistoryFormat.wordCount(session.words)
        return "\(time) · \(duration) · \(words)"
    }

    private func formatDropped(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds).replacingOccurrences(of: ".", with: ",")
    }

    private func clock(_ now: Date) -> String {
        guard model.isRecording, let started = model.recordingStarted else { return "—" }
        let total = max(0, Int(now.timeIntervalSince(started)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
}
