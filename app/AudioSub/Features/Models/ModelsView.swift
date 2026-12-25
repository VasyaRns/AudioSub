import AppKit
import SwiftUI

/// Токен Hugging Face в Связке ключей. Сервис сам её не открывает: приложение читает значение и передаёт в запрос.
enum HuggingFaceToken {
    private static let service = "AudioSub"
    private static let account = "huggingface"

    static func read() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    static func write(_ token: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw ServiceFailure(message: "Не удалось записать токен в Связку ключей (\(status))")
        }
    }
}

struct ModelsPage: View {
    @ObservedObject var model: CaptureModel
    @State private var link = ""
    @State private var phase = CardPhase.idle
    @State private var notice = ""
    @State private var downloadTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: SpaceToken.page) {
                    header
                    addCard
                    installed
                    actions
                    if !notice.isEmpty {
                        Text(notice)
                            .font(TypeToken.font(TypeToken.body))
                            .foregroundStyle(ColorToken.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(SpaceToken.modelsPage)
                .frame(maxWidth: 860, alignment: .leading)
                // Ровно ширина панели, не .infinity: иначе документ шире окна и после прокрутки пусто.
                .frame(width: proxy.size.width, alignment: .center)
            }
            .scrollContentBackground(.hidden)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Модели")
        .task { await model.refresh() }
        .onChange(of: link) { _, _ in
            // Ошибка прошлой проверки не должна висеть на уже исправленной строке.
            if downloadTask == nil {
                if case .ready = phase { phase = .idle }
                if case .failed = phase { phase = .idle }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: SpaceToken.sm) {
            Text("Модели")
                .font(TypeToken.font(TypeToken.pageTitle, weight: .bold))
                .foregroundStyle(ColorToken.text)
                .accessibilityAddTraits(.isHeader)
            Text("Скачайте по ссылке с Hugging Face или выберите папку вручную")
                .font(TypeToken.font(TypeToken.body))
                .foregroundStyle(ColorToken.secondary)
        }
    }

    private var addCard: some View {
        VStack(alignment: .leading, spacing: SpaceToken.card) {
            Text("Добавить по ссылке")
                .font(TypeToken.font(TypeToken.callout, weight: .semibold))
                .foregroundStyle(ColorToken.text)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: SpaceToken.control) {
                HStack(spacing: SpaceToken.inline) {
                    Image(systemName: "link")
                        .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                        .foregroundStyle(ColorToken.secondary)
                        .accessibilityHidden(true)
                    TextField("https://huggingface.co/ai-sage/GigaAM-v4", text: $link)
                        .textFieldStyle(.plain)
                        .font(TypeToken.font(TypeToken.body))
                        .foregroundStyle(ColorToken.text)
                        .accessibilityLabel("Ссылка на модель")
                }
                .padding(.horizontal, SpaceToken.control)
                .frame(height: 30)
                .background(ColorToken.field, in: RoundedRectangle(cornerRadius: RadiusToken.field))
                Button {
                    Task { await inspect() }
                } label: {
                    if case .checking = phase {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Проверить")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(ColorToken.accent)
                .disabled(checking || downloadTask != nil || Self.modelLink(link).isEmpty)
                .accessibilityLabel(checking ? "Проверка" : "Проверить")
            }
            result
                .padding(.top, SpaceToken.tight)
        }
        .padding(SpaceToken.cardPad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
    }

    @ViewBuilder
    private var result: some View {
        switch phase {
        case .idle, .checking:
            EmptyView()
        case .failed(let message):
            Text(message)
                .font(TypeToken.font(TypeToken.body))
                .foregroundStyle(ColorToken.stop)
                .fixedSize(horizontal: false, vertical: true)
        case .ready(let inspection):
            resultCard(inspection, progress: nil)
        case .downloading(let inspection, let received, let total):
            resultCard(inspection, progress: (received, total))
        }
    }

    private func resultCard(_ inspection: ModelInspection, progress: (Int, Int)?) -> some View {
        HStack(alignment: .center, spacing: SpaceToken.section) {
            VStack(alignment: .leading, spacing: SpaceToken.inline) {
                Text(inspection.repo)
                    .font(TypeToken.font(TypeToken.callout, weight: .semibold))
                    .foregroundStyle(ColorToken.text)
                HStack(spacing: SpaceToken.chip) {
                    if !inspection.license.isEmpty {
                        Chip(text: inspection.license.uppercased(), color: ColorToken.ok, tinted: true)
                    }
                    if inspection.noncommercial {
                        Chip(text: "некоммерческая", color: ColorToken.stop, tinted: true)
                    }
                    if inspection.supported {
                        Chip(text: "ONNX")
                    }
                    Chip(text: filesCaption(inspection.fileCount, inspection.sizeBytes))
                }
                if inspection.supported {
                    Label(inspection.message, systemImage: "checkmark")
                        .font(TypeToken.font(TypeToken.footnote, weight: .medium))
                        .foregroundStyle(ColorToken.ok)
                } else {
                    Text(inspection.message)
                        .font(TypeToken.font(TypeToken.footnote))
                        .foregroundStyle(ColorToken.stop)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let progress {
                    VStack(alignment: .leading, spacing: SpaceToken.inline) {
                        Text(progressCaption(progress.0, progress.1))
                            .font(TypeToken.font(TypeToken.caption))
                            .foregroundStyle(ColorToken.secondary)
                        ProgressView(value: fraction(progress.0, progress.1))
                            .progressViewStyle(.linear)
                            .tint(ColorToken.accent)
                            .frame(maxWidth: 384)
                            .accessibilityLabel("Загрузка модели")
                            .accessibilityValue(progressCaption(progress.0, progress.1))
                    }
                }
            }
            Spacer(minLength: 0)
            if progress != nil {
                Button("Отмена") { cancelDownload() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            } else if inspection.supported {
                Button("Скачать") { startDownload(inspection) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(ColorToken.accent)
            }
        }
        .padding(.horizontal, SpaceToken.list)
        .padding(.vertical, SpaceToken.list)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.sidebar, in: RoundedRectangle(cornerRadius: RadiusToken.inset))
    }

    private var installed: some View {
        VStack(alignment: .leading, spacing: SpaceToken.inline) {
            Text("Установленные")
                .font(TypeToken.font(TypeToken.footnote))
                .foregroundStyle(ColorToken.secondary)
                .accessibilityAddTraits(.isHeader)
            if model.models.isEmpty {
                Text("Пока нет установленных моделей")
                    .font(TypeToken.font(TypeToken.body))
                    .foregroundStyle(ColorToken.tertiary)
                    .padding(SpaceToken.section)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.models.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider().overlay(ColorToken.border)
                        }
                        installedRow(item)
                    }
                }
                .background(ColorToken.card, in: RoundedRectangle(cornerRadius: RadiusToken.panel))
            }
        }
    }

    private func installedRow(_ item: ModelInfo) -> some View {
        HStack(alignment: .center, spacing: SpaceToken.card) {
            Button {
                select(item)
            } label: {
                HStack(alignment: .center, spacing: SpaceToken.card) {
                    Image(systemName: item.active ? "circle.fill" : "circle")
                        .font(TypeToken.font(TypeToken.headline))
                        .foregroundStyle(item.active ? ColorToken.accent : ColorToken.secondary)
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: SpaceToken.chip) {
                        Text(item.name ?? item.id)
                            .font(TypeToken.font(TypeToken.callout, weight: .semibold))
                            .foregroundStyle(ColorToken.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: SpaceToken.chip) {
                            if let language = spoken(item.language) {
                                Chip(text: language)
                            }
                            if let kind = item.kind {
                                Chip(text: kind == "streaming" ? "поток" : "офлайн")
                            }
                            if let quantization = item.quantization, !quantization.isEmpty, quantization != "none" {
                                Chip(text: quantization.uppercased())
                            }
                        }
                    }
                    Spacer(minLength: SpaceToken.inline)
                    Text(item.speed.map { "×\($0)" } ?? "")
                        .font(TypeToken.font(TypeToken.body))
                        .foregroundStyle(ColorToken.secondary)
                        .frame(width: 44, alignment: .trailing)
                    Text(item.sizeBytes.map { "≈ \(approxBytes($0))" } ?? "")
                        .font(TypeToken.font(TypeToken.body))
                        .foregroundStyle(ColorToken.tertiary)
                        .frame(width: 80, alignment: .leading)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(item.active || model.isBusy)
            .accessibilityLabel(item.name ?? item.id)
            .accessibilityValue(modelValue(item))
            .accessibilityAddTraits(item.active ? .isSelected : [])
            HStack(spacing: SpaceToken.inline) {
                if item.update == true {
                    Chip(text: "Есть обновление", color: ColorToken.accent, tinted: true, verticalPadding: SpaceToken.sm)
                }
                if item.active {
                    Chip(text: "Активна", color: ColorToken.ok, tinted: true, verticalPadding: SpaceToken.sm)
                } else {
                    Button("Выбрать") { select(item) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(model.isBusy)
                        .accessibilityLabel("Выбрать \(item.name ?? item.id)")
                }
            }
            .frame(minWidth: 190, alignment: .trailing)
        }
        .padding(.horizontal, SpaceToken.section)
        .frame(minHeight: 64)
    }

    private var actions: some View {
        HStack(spacing: SpaceToken.control) {
            Button {
                chooseFolder()
            } label: {
                Label("Выбрать папку с моделью…", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(model.isBusy)
            Button("Проверить обновления") {
                Task { await checkUpdates() }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(model.endpoint == nil || model.isBusy)
        }
    }

    private var checking: Bool {
        if case .checking = phase { return true }
        return false
    }

    /// Первая строка вставки. Однострочное поле прячет хвост, а сервис из-за него отклонял ссылку.
    private static func modelLink(_ raw: String) -> String {
        let line = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func inspect() async {
        let url = Self.modelLink(link)
        guard let endpoint = model.endpoint else {
            phase = .failed("Сервис не запущен. Дождитесь «Сервис работает» или сначала установите модель.")
            return
        }
        phase = .checking
        notice = ""
        do {
            let inspection = try await endpoint.client()
                .inspectModel(url: url, token: HuggingFaceToken.read())
            phase = .ready(inspection)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func startDownload(_ inspection: ModelInspection) {
        guard let endpoint = model.endpoint else {
            phase = .failed("Сервис не запущен")
            return
        }
        phase = .downloading(inspection, received: 0, total: inspection.sizeBytes)
        let api = endpoint.client()
        let token = HuggingFaceToken.read()
        downloadTask = Task {
            do {
                try await api.downloadModel(url: inspection.repoURL, revision: inspection.revision, token: token) { received, total in
                    phase = .downloading(inspection, received: received, total: total)
                }
                phase = .idle
                link = ""
                notice = "Модель скачана"
                await model.refresh()
                model.restartServiceIfIdle()
            } catch is CancellationError {
                phase = .ready(inspection)
            } catch let error as URLError where error.code == .cancelled {
                phase = .ready(inspection)
            } catch {
                phase = .ready(inspection)
                notice = error.localizedDescription
            }
            downloadTask = nil
        }
    }

    private func cancelDownload() {
        downloadTask?.cancel()
    }

    private func checkUpdates() async {
        guard let endpoint = model.endpoint else {
            notice = "Сервис не запущен"
            return
        }
        notice = ""
        do {
            try await endpoint.client()
                .checkModelUpdates(token: HuggingFaceToken.read())
            await model.refresh()
            let updates = model.models.contains { $0.update == true }
            notice = updates ? "Для отмеченных моделей на Hugging Face есть новая ревизия. Файлы не скачивались." : "Обновлений нет"
        } catch {
            notice = error.localizedDescription
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.prompt = "Выбрать"
        panel.message = "Папка с файлами модели"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        notice = ""
        Task {
            do {
                try await model.importModel(at: url)
                notice = "Папка добавлена"
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func select(_ item: ModelInfo) {
        guard !item.active, !model.isBusy else { return }
        Task { await model.activate(item.id) }
    }

    private func modelValue(_ item: ModelInfo) -> String {
        var parts: [String] = []
        if item.active { parts.append("Активна") }
        if item.update == true { parts.append("Есть обновление") }
        if let language = spoken(item.language) { parts.append(language) }
        if let kind = item.kind { parts.append(kind == "streaming" ? "поток" : "офлайн") }
        if let quantization = item.quantization, !quantization.isEmpty, quantization != "none" {
            parts.append(quantization.uppercased())
        }
        if let speed = item.speed { parts.append("×\(speed)") }
        if let size = item.sizeBytes { parts.append("≈ \(approxBytes(size))") }
        return parts.joined(separator: ", ")
    }
}

private enum CardPhase: Equatable {
    case idle
    case checking
    case ready(ModelInspection)
    case downloading(ModelInspection, received: Int, total: Int)
    case failed(String)
}

private extension ModelInspection {
    /// Карточка Hub знает `owner/name`, а не исходную строку из поля.
    var repoURL: String { "https://huggingface.co/\(repo)" }
}

private func spoken(_ language: String?) -> String? {
    guard let language, !language.isEmpty else { return nil }
    return language.replacingOccurrences(of: "+", with: " + ")
}

private func filesCaption(_ count: Int, _ bytes: Int) -> String {
    "\(count) \(filesWord(count)) · ≈ \(approxBytes(bytes))"
}

private func filesWord(_ count: Int) -> String {
    HistoryFormat.plural(count, one: "файл", few: "файла", many: "файлов")
}

private func fraction(_ received: Int, _ total: Int) -> Double {
    guard total > 0 else { return 0 }
    return min(1, Double(received) / Double(total))
}

private func progressCaption(_ received: Int, _ total: Int) -> String {
    let percent = Int((fraction(received, total) * 100).rounded())
    return "Загрузка \(percent)% · \(approxBytes(received)) из \(approxBytes(total))"
}

private func approxBytes(_ bytes: Int) -> String {
    if bytes >= 1_000_000_000 {
        let text = String(format: "%.1f", Double(bytes) / 1_000_000_000).replacingOccurrences(of: ".", with: ",")
        return "\(text) ГБ"
    }
    if bytes >= 1_000_000 {
        return "\(Int((Double(bytes) / 1_000_000).rounded())) МБ"
    }
    if bytes >= 1_000 {
        return "\(Int((Double(bytes) / 1_000).rounded())) КБ"
    }
    return "\(bytes) Б"
}
