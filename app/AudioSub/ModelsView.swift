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
                VStack(alignment: .leading, spacing: 24) {
                    header
                    addCard
                    installed
                    actions
                    if !notice.isEmpty {
                        Text(notice)
                            .font(.system(size: 13))
                            .foregroundStyle(ColorToken.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(32)
                .frame(maxWidth: 860, alignment: .leading)
                // Ровно ширина панели, не .infinity: иначе документ шире окна и после прокрутки пусто.
                .frame(width: proxy.size.width, alignment: .center)
            }
            .scrollContentBackground(.hidden)
        }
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
        VStack(alignment: .leading, spacing: 4) {
            Text("Модели")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(ColorToken.text)
            Text("Скачайте по ссылке с Hugging Face или выберите папку вручную")
                .font(.system(size: 13))
                .foregroundStyle(ColorToken.secondary)
        }
    }

    private var addCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Добавить по ссылке")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ColorToken.text)
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "link")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ColorToken.tertiary)
                    TextField("https://huggingface.co/ai-sage/GigaAM-v4", text: $link)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(ColorToken.text)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(ColorToken.field, in: RoundedRectangle(cornerRadius: 7))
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
            }
            result
                .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.card, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var result: some View {
        switch phase {
        case .idle, .checking:
            EmptyView()
        case .failed(let message):
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(ColorToken.stop)
                .fixedSize(horizontal: false, vertical: true)
        case .ready(let inspection):
            resultCard(inspection, progress: nil)
        case .downloading(let inspection, let received, let total):
            resultCard(inspection, progress: (received, total))
        }
    }

    private func resultCard(_ inspection: ModelInspection, progress: (Int, Int)?) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(inspection.repo)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ColorToken.text)
                HStack(spacing: 6) {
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
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ColorToken.ok)
                } else {
                    Text(inspection.message)
                        .font(.system(size: 12))
                        .foregroundStyle(ColorToken.stop)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let progress {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(progressCaption(progress.0, progress.1))
                            .font(.system(size: 11))
                            .foregroundStyle(ColorToken.secondary)
                        ProgressView(value: fraction(progress.0, progress.1))
                            .progressViewStyle(.linear)
                            .tint(ColorToken.accent)
                            .frame(maxWidth: 384)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ColorToken.sidebar, in: RoundedRectangle(cornerRadius: 9))
    }

    private var installed: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Установленные")
                .font(.system(size: 12))
                .foregroundStyle(ColorToken.secondary)
            if model.models.isEmpty {
                Text("Пока нет установленных моделей")
                    .font(.system(size: 13))
                    .foregroundStyle(ColorToken.tertiary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ColorToken.card, in: RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.models.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider().overlay(ColorToken.border)
                        }
                        installedRow(item)
                    }
                }
                .background(ColorToken.card, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func installedRow(_ item: ModelInfo) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                select(item)
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: item.active ? "circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(item.active ? ColorToken.accent : ColorToken.secondary)
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name ?? item.id)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ColorToken.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 6) {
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
                    Spacer(minLength: 8)
                    Text(item.speed.map { "×\($0)" } ?? "")
                        .font(.system(size: 13))
                        .foregroundStyle(ColorToken.secondary)
                        .frame(width: 44, alignment: .trailing)
                    Text(item.sizeBytes.map { "≈ \(approxBytes($0))" } ?? "")
                        .font(.system(size: 13))
                        .foregroundStyle(ColorToken.tertiary)
                        .frame(width: 80, alignment: .leading)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(item.active || model.isBusy)
            HStack(spacing: 8) {
                if item.update == true {
                    Badge(text: "Есть обновление", color: ColorToken.accent)
                }
                if item.active {
                    Badge(text: "Активна", color: ColorToken.ok)
                } else {
                    Button("Выбрать") { select(item) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(model.isBusy)
                }
            }
            .frame(minWidth: 190, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 64)
    }

    private var actions: some View {
        HStack(spacing: 10) {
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
            let inspection = try await ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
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
        let api = ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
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
            try await ServiceAPI(base: endpoint.httpBase, token: endpoint.token)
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
}

private enum CardPhase: Equatable {
    case idle
    case checking
    case ready(ModelInspection)
    case downloading(ModelInspection, received: Int, total: Int)
    case failed(String)
}

private struct Chip: View {
    var text: String
    var color: Color = ColorToken.secondary
    var tinted = false

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tinted ? color.opacity(0.16) : ColorToken.field, in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct Badge: View {
    var text: String
    var color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
    }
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
