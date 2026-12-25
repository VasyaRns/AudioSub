import AppKit
import SwiftUI

enum CaptionPaint {
    static func color(_ hex: String, fallback: NSColor) -> NSColor {
        var raw = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if raw.hasPrefix("#") { raw.removeFirst() }
        guard raw.count == 6, let value = Int(raw, radix: 16) else { return fallback }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1)
    }

    static func hex(from color: Color) -> String {
        let ns = NSColor(color)
        guard let rgb = ns.usingColorSpace(.sRGB) else { return "#FFFFFF" }
        let r = Int((rgb.redComponent * 255).rounded())
        let g = Int((rgb.greenComponent * 255).rounded())
        let b = Int((rgb.blueComponent * 255).rounded())
        return "#" + [r, g, b].map { String($0, radix: 16).uppercased().padding(toLength: 2, withPad: "0", startingAt: 0) }.joined()
    }
}

/// Окно субтитров: поверх всех окон и пространств, не становится ключевым.
@MainActor
final class SubtitlePanel {
    private static let autosaveName = "SubtitlePanel"
    private static let frameKey = "caption.frame"
    private static let pinnedKey = "caption.pinned"
    private static let manualKey = "caption.manual"

    private let panel: NSPanel
    private let canvas = CaptionCanvasView()
    private var settings = SettingsDocument()
    private var placeAtBottom = false
    private var pinned = true
    private var manualSize = false
    private(set) var contentWidth: CGFloat = 320

    var isVisible: Bool { panel.isVisible }
    var alpha: Double {
        get { Double(panel.alphaValue) }
        set { panel.alphaValue = CGFloat(newValue) }
    }

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 96),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: true)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 220, height: 56)
        canvas.owner = self
        panel.contentView = canvas
        let defaults = UserDefaults.standard
        pinned = defaults.object(forKey: Self.pinnedKey) as? Bool ?? true
        manualSize = defaults.bool(forKey: Self.manualKey)
        applyLevel()
        if !restoreFrame() {
            placeAtBottom = true
        }
        panel.setFrameAutosaveName(Self.autosaveName)
        canvas.onClose = { [weak self] in self?.hide() }
        canvas.onTogglePin = { [weak self] in self?.togglePin() }
        canvas.onManualResize = { [weak self] in self?.markManual() }
    }

    func apply(_ settings: SettingsDocument) {
        self.settings = settings
        canvas.settings = settings
        if panel.isVisible {
            relayout(
                sysText: canvas.sysText,
                micText: canvas.micText,
                sysPhraseID: canvas.sysPhraseID,
                micPhraseID: canvas.micPhraseID,
                share: canvas.share,
                microphoneEnabled: settings.microphoneEnabled,
                appearElapsedMs: CaptionTiming.firstAppearMs,
                appeared: canvas.appeared,
                fade: Double(panel.alphaValue),
                status: canvas.status,
                reduceMotion: true,
                nowMs: canvas.nowMs)
        }
    }

    func show() {
        panel.alphaValue = 1
        placeIfNeeded()
        panel.orderFrontRegardless()
        canvas.needsDisplay = true
    }

    func hide() {
        persistFrame()
        panel.orderOut(nil)
    }

    func orderOutKeepingSession() {
        persistFrame()
        panel.orderOut(nil)
    }

    func render(
        sysText: String,
        micText: String,
        sysPhraseID: Int,
        micPhraseID: Int,
        share: Double,
        microphoneEnabled: Bool,
        appearElapsedMs: Int,
        appeared: Bool,
        fade: Double,
        status: String?,
        reduceMotion: Bool,
        nowMs: Int
    ) {
        relayout(
            sysText: sysText,
            micText: micText,
            sysPhraseID: sysPhraseID,
            micPhraseID: micPhraseID,
            share: share,
            microphoneEnabled: microphoneEnabled,
            appearElapsedMs: appearElapsedMs,
            appeared: appeared,
            fade: fade,
            status: status,
            reduceMotion: reduceMotion,
            nowMs: nowMs)
    }

    fileprivate func markManual() {
        manualSize = true
        UserDefaults.standard.set(true, forKey: Self.manualKey)
        persistFrame()
    }

    fileprivate func persistFrame() {
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.frameKey)
    }

    private func togglePin() {
        pinned.toggle()
        UserDefaults.standard.set(pinned, forKey: Self.pinnedKey)
        applyLevel()
        canvas.pinned = pinned
        canvas.needsDisplay = true
    }

    private func applyLevel() {
        panel.level = pinned ? .statusBar : .floating
        canvas.pinned = pinned
    }

    private func restoreFrame() -> Bool {
        if panel.setFrameUsingName(Self.autosaveName) {
            clampToVisible()
            return true
        }
        if let raw = UserDefaults.standard.string(forKey: Self.frameKey) {
            panel.setFrame(NSRectFromString(raw), display: false)
            clampToVisible()
            return true
        }
        return false
    }

    private func clampToVisible() {
        let screen = panel.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        var frame = panel.frame
        frame.size.width = min(max(frame.size.width, panel.minSize.width), visible.width)
        frame.size.height = min(max(frame.size.height, panel.minSize.height), visible.height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.size.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.size.height)
        panel.setFrame(frame, display: false)
    }

    private func placeIfNeeded() {
        guard placeAtBottom else { return }
        let screen = screenUnderMouse()
        let width = startWidth(screen)
        var frame = panel.frame
        frame.size.width = width
        if let visible = screen?.visibleFrame {
            frame.origin = NSPoint(x: visible.midX - width / 2, y: visible.minY + 80)
        }
        panel.setFrame(frame, display: false)
        placeAtBottom = false
    }

    private func relayout(
        sysText: String,
        micText: String,
        sysPhraseID: Int,
        micPhraseID: Int,
        share: Double,
        microphoneEnabled: Bool,
        appearElapsedMs: Int,
        appeared: Bool,
        fade: Double,
        status: String?,
        reduceMotion: Bool,
        nowMs: Int
    ) {
        let font = CaptionLayout.font(of: settings.subtitleFontSize)
        let lineHeight = CaptionLayout.lineHeight(for: font)
        let screen = panel.screen ?? NSScreen.main
        if !manualSize {
            let width = startWidth(screen)
            var frame = panel.frame
            let dx = (frame.size.width - width) / 2
            if abs(dx) >= 0.5 { frame.origin.x += dx }
            frame.size.width = width
            panel.setFrame(frame, display: false)
        }
        contentWidth = max(40, panel.frame.width - CaptionLayout.inset * 2)
        let available = manualSize ? panel.frame.height : lineHeight * CGFloat(settings.subtitleLines) + CaptionLayout.inset * 2
        let capacity = CaptionRegions.capacity(
            availableHeight: available,
            lineHeight: lineHeight,
            inset: CaptionLayout.inset,
            automaticLimit: settings.subtitleLines,
            manual: manualSize)
        let geometry = CaptionRegions.geometry(capacity: capacity, share: microphoneEnabled ? share : 1)
        if !manualSize {
            var frame = panel.frame
            let rows = microphoneEnabled && geometry.columns ? 1 : CGFloat(capacity)
            frame.size.height = lineHeight * rows + CaptionLayout.inset * 2
            panel.setFrame(frame, display: true)
        }
        panel.alphaValue = CGFloat(fade)
        panel.hasShadow = settings.subtitleOpacity > 0.02
        canvas.update(
            sysText: sysText,
            micText: micText,
            sysPhraseID: sysPhraseID,
            micPhraseID: micPhraseID,
            geometry: geometry,
            settings: settings,
            status: status,
            appearElapsedMs: appearElapsedMs,
            appeared: appeared,
            reduceMotion: reduceMotion,
            microphoneEnabled: microphoneEnabled,
            nowMs: nowMs,
            contentWidth: contentWidth)
        persistFrame()
    }

    private func startWidth(_ screen: NSScreen?) -> CGFloat {
        let full = screen?.frame.width ?? 1440
        return max(220, (full * 0.5).rounded())
    }

    private func screenUnderMouse() -> NSScreen? {
        let point = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main
    }
}

@MainActor
final class CaptionCanvasView: NSView {
    weak var owner: SubtitlePanel?
    var onClose: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onManualResize: (() -> Void)?
    var settings = SettingsDocument()
    var pinned = true
    private(set) var sysText = ""
    private(set) var micText = ""
    private(set) var sysPhraseID = 0
    private(set) var micPhraseID = 0
    private(set) var share = 1.0
    private(set) var status: String?
    private(set) var appeared = false
    private(set) var nowMs = 0
    private var geometry = CaptionRegions.geometry(capacity: 2, share: 1)
    private var appearElapsedMs = CaptionTiming.firstAppearMs
    private var reduceMotion = false
    private var microphoneEnabled = false
    private var sysMotion = ChannelMotion()
    private var micMotion = ChannelMotion()
    private var lastLayout: LayoutKey?
    private var hovering = false
    private var dragEdge: ResizeEdge?
    private var dragStart = NSPoint.zero
    private var startFrame = NSRect.zero
    private let pinButton = CaptionChromeButton(symbol: "pin.fill", label: "Закрепить субтитры")
    private let closeButton = CaptionChromeButton(symbol: "xmark", label: "Скрыть субтитры")

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        pinButton.target = self
        pinButton.action = #selector(togglePin)
        closeButton.target = self
        closeButton.action = #selector(closePanel)
        addSubview(pinButton)
        addSubview(closeButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Субтитры")
    }

    required init?(coder: NSCoder) { nil }

    func update(
        sysText: String,
        micText: String,
        sysPhraseID: Int,
        micPhraseID: Int,
        geometry: CaptionRegionState,
        settings: SettingsDocument,
        status: String?,
        appearElapsedMs: Int,
        appeared: Bool,
        reduceMotion: Bool,
        microphoneEnabled: Bool,
        nowMs: Int,
        contentWidth: CGFloat
    ) {
        self.sysText = sysText
        self.micText = micText
        self.sysPhraseID = sysPhraseID
        self.micPhraseID = micPhraseID
        self.geometry = geometry
        self.share = geometry.share
        self.settings = settings
        self.status = status
        self.appearElapsedMs = appearElapsedMs
        self.appeared = appeared
        self.reduceMotion = reduceMotion
        self.microphoneEnabled = microphoneEnabled
        self.nowMs = nowMs
        let layout = LayoutKey(
            width: contentWidth,
            height: bounds.height,
            fontSize: settings.subtitleFontSize,
            lines: settings.subtitleLines)
        let snap = reduceMotion || (lastLayout != nil && lastLayout != layout)
        lastLayout = layout
        advance(
            motion: &sysMotion,
            text: sysText,
            source: .sys,
            phraseID: sysPhraseID,
            width: channelWidth(for: .sys, contentWidth: contentWidth),
            height: channelHeight(for: .sys),
            snap: snap)
        if microphoneEnabled {
            advance(
                motion: &micMotion,
                text: micText,
                source: .mic,
                phraseID: micPhraseID,
                width: channelWidth(for: .mic, contentWidth: contentWidth),
                height: channelHeight(for: .mic),
                snap: snap)
        } else {
            micMotion = ChannelMotion()
        }
        pinButton.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: "Закрепить субтитры")
        let channel = microphoneEnabled ? "Системный звук сверху, микрофон снизу" : "Системный звук"
        setAccessibilityValue([status, sysText, microphoneEnabled ? micText : nil, channel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". "))
        needsDisplay = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        pinButton.frame = NSRect(x: bounds.width - 64, y: 8, width: 24, height: 24)
        closeButton.frame = NSRect(x: bounds.width - 32, y: 8, width: 24, height: 24)
        pinButton.isHidden = !hovering
        closeButton.isHidden = !hovering
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsLayout = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsLayout = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = CaptionPaint.color(settings.subtitleBackground, fallback: .black)
            .withAlphaComponent(settings.subtitleOpacity)
        background.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()

        let font = CaptionLayout.font(of: settings.subtitleFontSize)
        let lineHeight = CaptionLayout.lineHeight(for: font)
        let inset = CaptionLayout.inset
        let content = bounds.insetBy(dx: inset, dy: inset)
        if let status, sysText.isEmpty, micText.isEmpty {
            drawLines([status], in: content, font: font, lineHeight: lineHeight, color: NSColor.white.withAlphaComponent(0.7), opacity: 1)
            return
        }
        if microphoneEnabled && geometry.columns {
            let sysWidth = content.width * geometry.share
            let sysRect = NSRect(x: content.minX, y: content.minY, width: sysWidth, height: content.height)
            let micRect = NSRect(x: content.minX + sysWidth, y: content.minY, width: content.width - sysWidth, height: content.height)
            drawChannel(sysMotion, source: .sys, in: sysRect, font: font, lineHeight: lineHeight)
            drawChannel(micMotion, source: .mic, in: micRect, font: font, lineHeight: lineHeight)
        } else if microphoneEnabled {
            let sysHeight = content.height * geometry.share
            let sysRect = NSRect(x: content.minX, y: content.minY, width: content.width, height: sysHeight)
            let micRect = NSRect(x: content.minX, y: content.minY + sysHeight, width: content.width, height: content.height - sysHeight)
            drawChannel(sysMotion, source: .sys, in: sysRect, font: font, lineHeight: lineHeight)
            drawChannel(micMotion, source: .mic, in: micRect, font: font, lineHeight: lineHeight)
        } else {
            drawChannel(sysMotion, source: .sys, in: content, font: font, lineHeight: lineHeight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        dragEdge = edge(at: point)
        dragStart = event.locationInWindow
        startFrame = window?.frame ?? .zero
        if dragEdge == nil {
            window?.performDrag(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragEdge, let window else { return }
        let now = event.locationInWindow
        var frame = startFrame
        let dx = now.x - dragStart.x
        let dy = now.y - dragStart.y
        switch dragEdge {
        case .right:
            frame.size.width = max(window.minSize.width, startFrame.width + dx)
        case .left:
            frame.size.width = max(window.minSize.width, startFrame.width - dx)
            frame.origin.x = startFrame.maxX - frame.size.width
        case .top:
            frame.size.height = max(window.minSize.height, startFrame.height + dy)
        case .bottom:
            frame.size.height = max(window.minSize.height, startFrame.height - dy)
            frame.origin.y = startFrame.maxY - frame.size.height
        case .bottomRight:
            frame.size.width = max(window.minSize.width, startFrame.width + dx)
            frame.size.height = max(window.minSize.height, startFrame.height - dy)
            frame.origin.y = startFrame.maxY - frame.size.height
        }
        window.setFrame(frame, display: true)
        onManualResize?()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragEdge = nil
        owner?.persistFrame()
    }

    @objc private func togglePin() { onTogglePin?() }
    @objc private func closePanel() { onClose?() }

    private func drawChannel(
        _ motion: ChannelMotion,
        source: CaptionSource,
        in rect: NSRect,
        font: NSFont,
        lineHeight: CGFloat
    ) {
        guard rect.height > 1, rect.width > 1 else { return }
        let frame = motion.frame(
            appearElapsedMs: appearElapsedMs,
            nowMs: nowMs,
            lineHeight: lineHeight,
            reduceMotion: reduceMotion)
        guard !frame.rows.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        let color = CaptionPaint.color(
            source == .mic ? settings.subtitleMicColor : settings.subtitleSysColor,
            fallback: source == .mic ? NSColor(srgbRed: 0.62, green: 0.91, blue: 0.78, alpha: 1) : .white)
        let textOpacity = settings.subtitleTextOpacity
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 3
        let fromIndex = Dictionary(uniqueKeysWithValues: motion.from.enumerated().map { ($0.element.id, $0.offset) })
        let currentIndex = Dictionary(uniqueKeysWithValues: motion.current.enumerated().map { ($0.element.id, $0.offset) })
        for row in frame.rows {
            var opacity = (frame.opacity[row.id] ?? 1) * textOpacity
            if motion.kind == .idle, !row.latest {
                opacity *= 0.8
            }
            let offset = frame.offsetY[row.id] ?? 0
            let base: Int
            switch motion.kind {
            case .replace:
                base = 0
            case .rollover:
                base = fromIndex[row.id] ?? currentIndex[row.id] ?? 0
            case .idle, .appear, .same:
                base = currentIndex[row.id] ?? fromIndex[row.id] ?? 0
            }
            let drawn = NSAttributedString(string: row.text, attributes: [
                .font: font,
                .foregroundColor: color.withAlphaComponent(opacity),
                .paragraphStyle: paragraph,
                .shadow: shadow,
            ])
            // CaptionMotion считает смещение в неперевёрнутых координатах: плюс — вверх.
            let lineY = rect.minY + CGFloat(base) * lineHeight - offset
            drawn.draw(
                with: NSRect(x: rect.minX, y: lineY, width: rect.width, height: lineHeight),
                options: [.usesLineFragmentOrigin])
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawLines(
        _ lines: [String],
        in rect: NSRect,
        font: NSFont,
        lineHeight: CGFloat,
        color: NSColor,
        opacity: Double
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 3
        var y = rect.minY
        for (index, line) in lines.enumerated() {
            let alpha = index == lines.count - 1 ? opacity : opacity * 0.8
            let drawn = NSAttributedString(string: line, attributes: [
                .font: font,
                .foregroundColor: color.withAlphaComponent(alpha),
                .paragraphStyle: paragraph,
                .shadow: shadow,
            ])
            drawn.draw(with: NSRect(x: rect.minX, y: y, width: rect.width, height: lineHeight), options: [.usesLineFragmentOrigin])
            y += lineHeight
        }
    }

    private func channelWidth(for source: CaptionSource, contentWidth: CGFloat) -> CGFloat {
        if microphoneEnabled && geometry.columns {
            return source == .sys ? contentWidth * geometry.share : contentWidth * (1 - geometry.share)
        }
        return contentWidth
    }

    private func channelHeight(for source: CaptionSource) -> CGFloat {
        let content = max(1, bounds.height - CaptionLayout.inset * 2)
        if microphoneEnabled && !geometry.columns {
            return source == .sys ? content * geometry.share : content * (1 - geometry.share)
        }
        return content
    }

    private func advance(
        motion: inout ChannelMotion,
        text: String,
        source: CaptionSource,
        phraseID: Int,
        width: CGFloat,
        height: CGFloat,
        snap: Bool
    ) {
        let font = CaptionLayout.font(of: settings.subtitleFontSize)
        let lineHeight = CaptionLayout.lineHeight(for: font)
        let limit = max(1, Int(floor(height / max(lineHeight, 1))))
        let next = text.isEmpty ? [] : CaptionLayout.visibleRows(
            text: text,
            source: source,
            phraseID: phraseID,
            font: font,
            width: max(40, width),
            limit: limit)
        motion.advance(
            next: next,
            nowMs: nowMs,
            appearElapsedMs: appearElapsedMs,
            reduceMotion: reduceMotion,
            snap: snap || reduceMotion)
    }

    private func edge(at point: NSPoint) -> ResizeEdge? {
        let grip: CGFloat = 8
        let left = point.x <= grip
        let right = point.x >= bounds.width - grip
        let top = point.y <= grip
        let bottom = point.y >= bounds.height - grip
        if bottom && right { return .bottomRight }
        if left { return .left }
        if right { return .right }
        if top { return .top }
        if bottom { return .bottom }
        return nil
    }
}

private enum ResizeEdge {
    case left, right, top, bottom, bottomRight
}

private struct LayoutKey: Equatable {
    var width: CGFloat
    var height: CGFloat
    var fontSize: CGFloat
    var lines: Int
}

private enum ChannelMotionKind {
    case idle, appear, same, rollover, replace
}

/// Состояние движения одного канала: хранит прошлые ряды и выбирает кадр `CaptionMotion`.
private struct ChannelMotion {
    var kind = ChannelMotionKind.idle
    var from: [CaptionRow] = []
    var current: [CaptionRow] = []
    private var pending: [CaptionRow]?
    private var startedAt = 0

    mutating func advance(
        next: [CaptionRow],
        nowMs: Int,
        appearElapsedMs: Int,
        reduceMotion: Bool,
        snap: Bool
    ) {
        if snap || reduceMotion {
            settle(next)
            return
        }
        finishIfNeeded(nowMs: nowMs, appearElapsedMs: appearElapsedMs)
        if next == current {
            return
        }
        if (kind == .rollover || kind == .replace), isBusy(nowMs: nowMs, appearElapsedMs: appearElapsedMs) {
            pending = next
            return
        }
        start(next: next, nowMs: nowMs, appearElapsedMs: appearElapsedMs)
    }

    func frame(appearElapsedMs: Int, nowMs: Int, lineHeight: CGFloat, reduceMotion: Bool) -> CaptionFrame {
        switch kind {
        case .idle:
            return settledFrame(current)
        case .appear:
            return CaptionMotion.firstAppear(rows: current, elapsedMs: appearElapsedMs, reduceMotion: reduceMotion)
        case .same:
            return CaptionMotion.sameLine(
                previous: from,
                next: current,
                elapsedMs: nowMs - startedAt,
                reduceMotion: reduceMotion)
        case .rollover:
            return CaptionMotion.rollover(
                previous: from,
                next: current,
                lineHeight: lineHeight,
                elapsedMs: nowMs - startedAt,
                reduceMotion: reduceMotion)
        case .replace:
            guard let next = current.first else { return settledFrame([]) }
            return CaptionMotion.replaceSingleLine(
                previous: from.first,
                next: next,
                elapsedMs: nowMs - startedAt,
                reduceMotion: reduceMotion)
        }
    }

    private mutating func finishIfNeeded(nowMs: Int, appearElapsedMs: Int) {
        guard kind != .idle, !isBusy(nowMs: nowMs, appearElapsedMs: appearElapsedMs) else { return }
        kind = .idle
        from = current
        if let pending {
            self.pending = nil
            start(next: pending, nowMs: nowMs, appearElapsedMs: appearElapsedMs)
        }
    }

    private func isBusy(nowMs: Int, appearElapsedMs: Int) -> Bool {
        switch kind {
        case .idle:
            return false
        case .appear:
            return appearElapsedMs < CaptionTiming.firstAppearMs
        case .same:
            return nowMs - startedAt < CaptionTiming.sameLineMs
        case .rollover, .replace:
            return nowMs - startedAt < CaptionTiming.lineChangeMs
        }
    }

    private mutating func start(next: [CaptionRow], nowMs: Int, appearElapsedMs: Int) {
        if next.isEmpty {
            settle([])
            return
        }
        if current.isEmpty {
            kind = appearElapsedMs < CaptionTiming.firstAppearMs ? .appear : .idle
            from = []
            current = next
            startedAt = nowMs
            pending = nil
            return
        }
        if keepsPrefix(current, next) {
            if current.map(\.id) == next.map(\.id) {
                current = next
                return
            }
            from = current
            current = next
            kind = .same
            startedAt = nowMs
            return
        }
        from = current
        current = next
        kind = currentCountWasSingle && next.count == 1 ? .replace : .rollover
        startedAt = nowMs
    }

    private var currentCountWasSingle: Bool { from.count == 1 }

    private mutating func settle(_ rows: [CaptionRow]) {
        kind = .idle
        from = rows
        current = rows
        pending = nil
    }

    private func keepsPrefix(_ previous: [CaptionRow], _ next: [CaptionRow]) -> Bool {
        guard next.count >= previous.count else { return false }
        return zip(previous, next).allSatisfy { $0.id == $1.id }
    }

    private func settledFrame(_ rows: [CaptionRow]) -> CaptionFrame {
        var opacity: [CaptionRunID: Double] = [:]
        var offset: [CaptionRunID: CGFloat] = [:]
        for row in rows {
            opacity[row.id] = 1
            offset[row.id] = 0
        }
        return CaptionFrame(rows: rows, opacity: opacity, offsetY: offset, blank: rows.isEmpty)
    }
}

@MainActor
final class CaptionChromeButton: NSButton {
    init(symbol: String, label: String) {
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        imagePosition = .imageOnly
        isBordered = false
        bezelStyle = .regularSquare
        setAccessibilityLabel(label)
        setAccessibilityRole(.button)
        setButtonType(.momentaryChange)
    }

    required init?(coder: NSCoder) { nil }
}

/// Предпросмотр настроек: тот же `CaptionLayout` и цвета каналов.
struct SubtitlePreview: NSViewRepresentable {
    var settings: SettingsDocument

    func makeNSView(context: Context) -> SubtitlePreviewWell {
        SubtitlePreviewWell()
    }

    func updateNSView(_ view: SubtitlePreviewWell, context: Context) {
        view.settings = settings
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        view.needsDisplay = true
    }
}

@MainActor
final class SubtitlePreviewWell: NSView {
    var settings = SettingsDocument()

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.10, green: 0.14, blue: 0.24, alpha: 1),
            NSColor(calibratedRed: 0.20, green: 0.16, blue: 0.30, alpha: 1),
            NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 1),
        ])
        gradient?.draw(in: bounds, angle: -70)
        let width = max(160, bounds.width * 0.72)
        let font = CaptionLayout.font(of: settings.subtitleFontSize)
        let lineHeight = CaptionLayout.lineHeight(for: font)
        let sample = "Живые субтитры остаются поверх всех окон. Длинная фраза переносится, и старые строки уходят вверх."
        let rows = CaptionLayout.visibleRows(
            text: sample,
            source: .sys,
            phraseID: 1,
            font: font,
            width: width - CaptionLayout.inset * 2,
            limit: settings.subtitleLines)
        let height = lineHeight * CGFloat(max(rows.count, 1)) + CaptionLayout.inset * 2
        let plate = NSRect(
            x: floor((bounds.width - width) / 2),
            y: max(12, bounds.height - 16 - height),
            width: width,
            height: height)
        CaptionPaint.color(settings.subtitleBackground, fallback: .black)
            .withAlphaComponent(settings.subtitleOpacity)
            .setFill()
        NSBezierPath(roundedRect: plate, xRadius: 12, yRadius: 12).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        var y = plate.minY + CaptionLayout.inset
        let color = CaptionPaint.color(settings.subtitleSysColor, fallback: .white)
            .withAlphaComponent(settings.subtitleTextOpacity)
        for row in rows {
            NSAttributedString(string: row.text, attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]).draw(in: NSRect(x: plate.minX + CaptionLayout.inset, y: y, width: plate.width - CaptionLayout.inset * 2, height: lineHeight))
            y += lineHeight
        }
    }
}
