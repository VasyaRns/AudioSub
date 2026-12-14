import AppKit
import SwiftUI

/// Размер, фон, лимит видимых строк, ширина окна и подгонка шрифта. Одни и те же числа у окна и у предпросмотра.
struct SubtitleStyle: Equatable {
    var fontSize: CGFloat = 22
    var opacity: CGFloat = 0.7
    var lineLimit: Int = 2
    var widthPercent: Int = 50
    var fit: Bool = false

    func clamped() -> SubtitleStyle {
        SubtitleStyle(
            fontSize: min(40, max(14, fontSize)),
            opacity: min(1, max(0, opacity)),
            lineLimit: min(3, max(1, lineLimit)),
            widthPercent: min(80, max(30, widthPercent)),
            fit: fit)
    }
}

/// Перенос по словам и отбор хвоста. Окно и предпросмотр зовут только это, второй вёрстки нет.
enum SubtitleLines {
    static let inset: CGFloat = 16

    /// Подгонка не опускает шрифт ниже 70 % выбранного и не ниже 12 пт.
    static func minimumFitSize(_ userSize: CGFloat) -> CGFloat {
        max(12, (userSize * 0.7).rounded(.up))
    }
    static let previewSample = "Живые субтитры остаются поверх всех окон. Длинная фраза переносится, и старые строки уходят вверх. На экране виден только хвост текста."

    struct Fragment: Equatable {
        /// "" у первой строки, " " у переноса, "\n" у новой фразы. Пустая строка — кусок слишком длинного слова.
        var separator: String
        var text: String
    }

    struct Snapshot: Equatable {
        var text: String
        var userSize: CGFloat
        var fontSize: CGFloat
        var width: CGFloat
        var lineLimit: Int
        var fragments: [Fragment]
        var fitFloor: CGFloat?
    }

    struct Line: Equatable {
        var text: String
        var latest: Bool
    }

    struct Result: Equatable {
        var lines: [Line]
        var fontSize: CGFloat
        var lineHeight: CGFloat
        /// Высота самого текста, без отступов окна. Не больше `lineLimit` строк.
        var textHeight: CGFloat
    }

    static func font(of size: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: .medium)
    }

    static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    static func layout(
        text: String,
        userFontSize: CGFloat,
        contentWidth: CGFloat,
        lineLimit: Int,
        fit: Bool,
        draftActive: Bool,
        previous: Snapshot?
    ) -> (result: Result, snapshot: Snapshot) {
        let userSize = min(40, max(14, userFontSize))
        let limit = min(3, max(1, lineLimit))
        let width = max(40, contentWidth)
        let lowest = min(userSize, minimumFitSize(userSize))
        let sameMetrics = previous.map {
            abs($0.width - width) < 0.5 && $0.lineLimit == limit && abs($0.userSize - userSize) < 0.1
        } ?? false

        var size = userSize
        if fit {
            // Пока гипотеза переписывается, шрифт только уменьшается: иначе каждая правка дёргает все строки.
            if draftActive, sameMetrics, let locked = previous?.fitFloor, locked <= lowest + 0.1 {
                size = locked
            } else {
                size = fittedSize(text: text, userSize: userSize, lowest: lowest, width: width, lineLimit: limit)
                if draftActive, sameMetrics, let locked = previous?.fitFloor {
                    size = min(size, locked)
                }
            }
        }

        let font = font(of: size)
        let fragments = stableFragments(text: text, font: font, width: width, previous: previous)
        let latestStart = fragments.lastIndex(where: { $0.separator == "\n" }).map { $0 } ?? 0
        let start = max(0, fragments.count - limit)
        let visible = fragments.enumerated().dropFirst(start).map { index, fragment in
            Line(text: fragment.text, latest: index >= latestStart)
        }
        let height = lineHeight(for: font)
        let shown = visible.isEmpty ? 1 : visible.count
        let snapshot = Snapshot(
            text: text,
            userSize: userSize,
            fontSize: size,
            width: width,
            lineLimit: limit,
            fragments: fragments,
            fitFloor: draftActive ? size : nil)
        let result = Result(
            lines: visible,
            fontSize: size,
            lineHeight: height,
            textHeight: height * CGFloat(shown))
        return (result, snapshot)
    }

    /// Самый крупный размер от `lowest` до заданного, при котором текст ещё умещается в лимит. Иначе `lowest`.
    private static func fittedSize(
        text: String,
        userSize: CGFloat,
        lowest: CGFloat,
        width: CGFloat,
        lineLimit: Int
    ) -> CGFloat {
        let high = Int(userSize.rounded())
        let low = Int(lowest.rounded())
        if high <= low { return CGFloat(low) }
        if lineCount(text, size: CGFloat(high), width: width) <= lineLimit { return CGFloat(high) }
        var left = low
        var right = high
        var best = low
        while left <= right {
            let mid = (left + right) / 2
            if lineCount(text, size: CGFloat(mid), width: width) <= lineLimit {
                best = mid
                left = mid + 1
            } else {
                right = mid - 1
            }
        }
        return CGFloat(best)
    }

    private static func lineCount(_ text: String, size: CGFloat, width: CGFloat) -> Int {
        let lines = wrap(text, font: font(of: size), width: width)
        return max(1, lines.count)
    }

    /// Уже перенесённые строки не пересобираются, пока у текста тот же префикс.
    /// Иначе правка гипотезы в хвосте сдвигает слова на границе строки туда-сюда.
    private static func stableFragments(text: String, font: NSFont, width: CGFloat, previous: Snapshot?) -> [Fragment] {
        guard let previous,
              abs(previous.fontSize - font.pointSize) < 0.1,
              abs(previous.width - width) < 0.5,
              !previous.fragments.isEmpty
        else {
            return wrap(text, font: font, width: width)
        }
        var rest = text
        var kept: [Fragment] = []
        for (index, fragment) in previous.fragments.enumerated() {
            let piece = fragment.separator + fragment.text
            guard !piece.isEmpty, rest.hasPrefix(piece) else { break }
            if index == previous.fragments.count - 1 { break }
            kept.append(fragment)
            rest.removeFirst(piece.count)
        }
        if rest.isEmpty { return kept }
        kept.append(contentsOf: wrapRemainder(rest, font: font, width: width, continued: !kept.isEmpty))
        return kept
    }

    private static func wrapRemainder(_ rest: String, font: NSFont, width: CGFloat, continued: Bool) -> [Fragment] {
        var rest = rest
        var separator = ""
        if rest.hasPrefix("\n") {
            separator = "\n"
            rest.removeFirst()
        } else if rest.hasPrefix(" ") {
            separator = continued ? " " : ""
            rest.removeFirst()
        }
        guard let newline = rest.firstIndex(of: "\n") else {
            return rest.isEmpty ? [] : wrapParagraph(rest, font: font, width: width, firstSeparator: separator)
        }
        let head = String(rest[..<newline])
        let tail = String(rest[rest.index(after: newline)...])
        var parts: [Fragment] = []
        if !head.isEmpty {
            parts.append(contentsOf: wrapParagraph(head, font: font, width: width, firstSeparator: separator))
        }
        parts.append(contentsOf: wrapRemainder("\n" + tail, font: font, width: width, continued: true))
        return parts
    }

    private static func wrap(_ text: String, font: NSFont, width: CGFloat) -> [Fragment] {
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var fragments: [Fragment] = []
        var started = false
        for paragraph in paragraphs {
            let trimmed = paragraph.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let separator = started ? "\n" : ""
            fragments.append(contentsOf: wrapParagraph(trimmed, font: font, width: width, firstSeparator: separator))
            started = true
        }
        return fragments
    }

    private static func wrapParagraph(
        _ paragraph: String,
        font: NSFont,
        width: CGFloat,
        firstSeparator: String
    ) -> [Fragment] {
        let words = paragraph.split(whereSeparator: \.isWhitespace).map(String.init)
        var lines: [(text: String, hard: Bool)] = []
        var current = ""
        var hardNext = false
        func flush() {
            if current.isEmpty { return }
            lines.append((current, hardNext))
            current = ""
            hardNext = false
        }
        for word in words {
            if measure(word, font: font) > width {
                flush()
                var chunk = ""
                for character in word {
                    let next = chunk + String(character)
                    if chunk.isEmpty || measure(next, font: font) <= width {
                        chunk = next
                    } else {
                        lines.append((chunk, hardNext))
                        hardNext = true
                        chunk = String(character)
                    }
                }
                current = chunk
                continue
            }
            let candidate = current.isEmpty ? word : current + " " + word
            if current.isEmpty || measure(candidate, font: font) <= width {
                current = candidate
            } else {
                flush()
                current = word
            }
        }
        flush()
        return lines.enumerated().map { index, line in
            let separator: String
            if index == 0 {
                separator = firstSeparator
            } else if line.hard {
                separator = ""
            } else {
                separator = " "
            }
            return Fragment(separator: separator, text: line.text)
        }
    }

    private static func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// Плашка субтитров. Её же кладёт предпросмотр в настройках: текст, лимит строк и шрифт считаются один раз.
@MainActor
final class SubtitleOverlayView: NSView {
    var draggable = false
    private(set) var fittingHeight: CGFloat = 64
    private var rendered = NSAttributedString()
    private var opacity: CGFloat = 0.7
    private var snapshot: SubtitleLines.Snapshot?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func reset() {
        snapshot = nil
    }

    /// `viewWidth` — ширина всей плашки, вместе с полями. Высота после вызова — `fittingHeight`.
    func update(text: String, status: String?, draftActive: Bool, style: SubtitleStyle, viewWidth: CGFloat) {
        let style = style.clamped()
        opacity = style.opacity
        layer?.backgroundColor = NSColor.black.withAlphaComponent(opacity).cgColor
        let contentWidth = max(40, viewWidth - SubtitleLines.inset * 2)
        if let status {
            snapshot = nil
            let font = SubtitleLines.font(of: style.fontSize)
            let lineHeight = SubtitleLines.lineHeight(for: font)
            rendered = attributed(lines: [SubtitleLines.Line(text: status, latest: false)], font: font, lineHeight: lineHeight, dimmed: true)
            fittingHeight = lineHeight + SubtitleLines.inset * 2
            needsDisplay = true
            return
        }
        let laid = SubtitleLines.layout(
            text: text,
            userFontSize: style.fontSize,
            contentWidth: contentWidth,
            lineLimit: style.lineLimit,
            fit: style.fit,
            draftActive: draftActive,
            previous: snapshot)
        snapshot = laid.snapshot
        let font = SubtitleLines.font(of: laid.result.fontSize)
        rendered = attributed(lines: laid.result.lines, font: font, lineHeight: laid.result.lineHeight, dimmed: false)
        fittingHeight = laid.result.textHeight + SubtitleLines.inset * 2
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: SubtitleLines.inset, dy: SubtitleLines.inset)
        rendered.draw(with: rect, options: [.usesLineFragmentOrigin])
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard draggable else { return super.hitTest(point) }
        return frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard draggable else {
            super.mouseDown(with: event)
            return
        }
        window?.performDrag(with: event)
    }

    private func attributed(lines: [SubtitleLines.Line], font: NSFont, lineHeight: CGFloat, dimmed: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byClipping
        let result = NSMutableAttributedString()
        if lines.isEmpty {
            return result
        }
        for (index, line) in lines.enumerated() {
            let color: NSColor
            if dimmed {
                color = NSColor.white.withAlphaComponent(0.5)
            } else if line.latest {
                color = .white
            } else {
                color = NSColor.white.withAlphaComponent(0.55)
            }
            let prefix = index == 0 ? "" : "\n"
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowBlurRadius = 3
            result.append(NSAttributedString(string: prefix + line.text, attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
                .shadow: shadow,
            ]))
        }
        return result
    }
}

/// Окно субтитров: поверх всех окон и пространств, не становится ключевым, тянется за любое место.
@MainActor
final class SubtitlePanel {
    private static let autosaveName = "SubtitlePanel"

    private let panel: NSPanel
    private let overlay = SubtitleOverlayView()
    private var phrases: [String] = []
    /// Текст ещё не закрытой фразы. Следующая гипотеза заменяет его целиком, а не дописывается.
    private var draft: String?
    private var showingStatus = false
    private var style = SubtitleStyle()
    private var placeAtBottom = false

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 64),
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
        overlay.draggable = true
        panel.contentView = overlay
        if !panel.setFrameUsingName(Self.autosaveName) {
            placeAtBottom = true
        }
        panel.setFrameAutosaveName(Self.autosaveName)
    }

    func show() {
        phrases = []
        draft = nil
        showingStatus = true
        overlay.reset()
        render()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
        phrases = []
        draft = nil
        showingStatus = false
        overlay.reset()
    }

    func append(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showingStatus = false
        draft = nil
        phrases.append(trimmed)
        render()
    }

    func showPartial(_ text: String) {
        showingStatus = false
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = trimmed.isEmpty ? nil : trimmed
        render()
    }

    /// Размер, фон, число видимых строк, ширина и подгонка. Открытое окно перерисовывается сразу.
    func apply(fontSize: Double, opacity: Double, lines: Int, widthPercent: Int, fit: Bool) {
        style = SubtitleStyle(
            fontSize: fontSize,
            opacity: opacity,
            lineLimit: lines,
            widthPercent: widthPercent,
            fit: fit
        ).clamped()
        if panel.isVisible {
            render()
        }
    }

    private func render() {
        // Без сохранённого кадра окно с `defer` ещё не на экране: `panel.screen` пуст.
        let placed = placeAtBottom ? screenUnderMouse() : nil
        let width = pixelWidth(preferred: placed)
        let text = displayText()
        let status = showingStatus && text.isEmpty ? "Слушаю…" : nil
        overlay.update(
            text: text,
            status: status,
            draftActive: draft != nil,
            style: style,
            viewWidth: width)
        let height = overlay.fittingHeight
        var frame = panel.frame
        if placeAtBottom {
            if let screen = placed?.visibleFrame {
                frame.origin = NSPoint(x: screen.midX - width / 2, y: screen.minY + 80)
            }
            placeAtBottom = false
        } else {
            // Ширина меняется от центра, низ остаётся на месте: новая строка растит окно вверх.
            let dx = (frame.size.width - width) / 2
            if abs(dx) >= 0.5 { frame.origin.x += dx }
        }
        frame.size = NSSize(width: width, height: height)
        // При нуле тень даёт сам текст. Тень окна на пустой плашке рисовала бы прямоугольник.
        panel.hasShadow = style.opacity > 0.02
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
    }

    private func displayText() -> String {
        var parts = phrases.filter { !$0.isEmpty }
        if let draft, !draft.isEmpty {
            parts.append(draft)
        }
        return parts.joined(separator: "\n")
    }

    private func pixelWidth(preferred: NSScreen? = nil) -> CGFloat {
        let screen = preferred ?? panel.screen ?? NSScreen.main
        let full = screen?.frame.width ?? 1440
        return max(160, (full * CGFloat(style.widthPercent) / 100).rounded())
    }

    /// `NSScreen.main` — экран ключевого окна или меню-бара, не экран под курсором.
    private func screenUnderMouse() -> NSScreen? {
        let point = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main
    }
}

/// Картинка-фон и та же плашка, что на экране. Ширина плашки — доля ширины этой картинки, как доля экрана у окна.
struct SubtitlePreview: NSViewRepresentable {
    var style: SubtitleStyle

    func makeNSView(context: Context) -> SubtitlePreviewWell {
        SubtitlePreviewWell()
    }

    func updateNSView(_ view: SubtitlePreviewWell, context: Context) {
        view.style = style
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
    }
}

@MainActor
final class SubtitlePreviewWell: NSView {
    var style = SubtitleStyle()
    private let overlay = SubtitleOverlayView()
    private var layingOut = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(overlay)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func layout() {
        super.layout()
        guard !layingOut, bounds.width > 1 else { return }
        layingOut = true
        let width = max(120, floor(bounds.width * CGFloat(style.clamped().widthPercent) / 100))
        overlay.update(
            text: SubtitleLines.previewSample,
            status: nil,
            draftActive: false,
            style: style,
            viewWidth: width)
        let height = overlay.fittingHeight
        let next = NSRect(
            x: floor((bounds.width - width) / 2),
            y: max(12, bounds.height - 16 - height),
            width: width,
            height: height)
        if overlay.frame != next {
            overlay.frame = next
        }
        layingOut = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.10, green: 0.14, blue: 0.24, alpha: 1),
            NSColor(calibratedRed: 0.20, green: 0.16, blue: 0.30, alpha: 1),
            NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 1),
        ])
        gradient?.draw(in: bounds, angle: -70)
        NSColor(calibratedRed: 0.25, green: 0.48, blue: 0.72, alpha: 0.35).setFill()
        NSBezierPath(ovalIn: NSRect(x: -30, y: bounds.height * 0.25, width: 180, height: 110)).fill()
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(ovalIn: NSRect(x: bounds.width * 0.5, y: bounds.height * 0.15, width: 220, height: 130)).fill()
    }
}
