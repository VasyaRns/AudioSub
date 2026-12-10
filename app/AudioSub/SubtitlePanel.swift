import AppKit

/// Окно субтитров: поверх всех окон и пространств, не становится ключевым, тянется за любое место.
@MainActor
final class SubtitlePanel {
    private static let width: CGFloat = 720
    private static let inset: CGFloat = 16
    private static let maxHeight: CGFloat = 260
    private static let autosaveName = "SubtitlePanel"

    private let panel: NSPanel
    private let background: DragView
    private let label: NSTextField
    private var phrases: [String] = []
    /// Текст ещё не закрытой фразы. Не копится: следующая гипотеза заменяет эту строку.
    private var draft: String?
    private var showingStatus = false
    private var fontSize: CGFloat = 22
    private var lineLimit = 2

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true

        background = DragView()
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        background.layer?.cornerRadius = 12
        panel.contentView = background

        label = NSTextField(wrappingLabelWithString: "")
        label.alignment = .center
        label.isSelectable = false
        label.drawsBackground = false
        background.addSubview(label)

        if !panel.setFrameUsingName(Self.autosaveName) {
            placeAtBottomCenter()
        }
        panel.setFrameAutosaveName(Self.autosaveName)
    }

    func show() {
        phrases = []
        draft = nil
        showingStatus = true
        render()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
        phrases = []
        draft = nil
        showingStatus = false
    }

    func append(_ text: String) {
        showingStatus = false
        draft = nil
        phrases.append(text)
        trimLines()
        render()
    }

    func showPartial(_ text: String) {
        showingStatus = false
        draft = text.isEmpty ? nil : text
        render()
    }

    /// Размер, фон и число строк из настроек. Видимое окно перерисовывается сразу.
    func apply(fontSize: Double, opacity: Double, lines: Int) {
        self.fontSize = CGFloat(min(48, max(12, fontSize)))
        self.lineLimit = min(3, max(1, lines))
        let alpha = CGFloat(min(1, max(0, opacity)))
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(alpha).cgColor
        trimLines()
        if panel.isVisible {
            render()
        }
    }

    private func trimLines() {
        if phrases.count > lineLimit {
            phrases.removeFirst(phrases.count - lineLimit)
        }
    }

    private func render() {
        let status = showingStatus && phrases.isEmpty && draft == nil ? "Слушаю…" : nil
        let textWidth = Self.width - Self.inset * 2
        var shown = phrases
        if let draft, !draft.isEmpty {
            shown.append(draft)
        }
        if shown.count > lineLimit {
            shown = Array(shown.suffix(lineLimit))
        }
        var text = attributed(shown, status: status)
        // Новая фраза важнее старой: если обе не влезают, старая уходит.
        while shown.count > 1, height(of: text, width: textWidth) > Self.maxHeight - Self.inset * 2 {
            shown.removeFirst()
            text = attributed(shown, status: status)
        }
        let textHeight = min(height(of: text, width: textWidth), Self.maxHeight - Self.inset * 2)

        var frame = panel.frame
        frame.size = NSSize(width: Self.width, height: textHeight + Self.inset * 2)
        panel.setFrame(frame, display: true)
        label.frame = NSRect(x: Self.inset, y: Self.inset, width: textWidth, height: textHeight)
    }

    private func attributed(_ phrases: [String], status: String?) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let result = NSMutableAttributedString()
        if let status, phrases.isEmpty {
            result.append(NSAttributedString(string: status, attributes: [
                .font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.5), .paragraphStyle: paragraph
            ]))
            return result
        }
        for (index, phrase) in phrases.enumerated() {
            let latest = index == phrases.count - 1
            let color = latest ? NSColor.white : NSColor.white.withAlphaComponent(0.55)
            result.append(NSAttributedString(string: (index == 0 ? "" : "\n") + phrase, attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph
            ]))
        }
        return result
    }

    private func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        label.attributedStringValue = text
        let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        return ceil(label.cell?.cellSize(forBounds: bounds).height ?? 0)
    }

    private func placeAtBottomCenter() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let origin = NSPoint(x: screen.midX - Self.width / 2, y: screen.minY + 80)
        panel.setFrameOrigin(origin)
    }
}

/// Перехватывает клики у подписи: borderless-окно иначе нечем тянуть.
private final class DragView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
