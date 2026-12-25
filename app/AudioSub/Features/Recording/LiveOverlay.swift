import AppKit

/// Плавающие субтитры: редьюсер, области, раскладка и кадры движения на одном владельце.
@MainActor
final class LiveOverlay {
    let panel = SubtitlePanel()
    var onVisibilityChange: ((Bool) -> Void)?
    var notice: String?

    private var settings = SettingsDocument()
    private var reducer = CaptionReducer(session: 0)
    private var activity = CaptionActivity(collapseMs: CaptionTiming.collapseMsDefault)
    private let clock = SystemCaptionClock()
    private var session = 0
    private var paused = false
    private var activityTimer: Timer?
    private var motionTimer: Timer?
    private var share = 1.0
    private var shareFrom = 1.0
    private var shareTo = 1.0
    private var shareStarted = 0
    private var appeared = false
    private var appearStarted = 0
    private var lastSpeechAt = 0
    private var fadeStarted: Int?
    private var fadingOut = false
    private var sysPage = 0
    private var micPage = 0
    private var sysPageAt = 0
    private var micPageAt = 0
    private var pendingPages = 0
    private var userHidden = false

    var isVisible: Bool { panel.isVisible }

    func apply(_ settings: SettingsDocument) {
        self.settings = settings
        activity.collapseMs = min(30_000, max(1_000, settings.subtitleCollapseS * 1000))
        panel.apply(settings)
        if panel.isVisible {
            render(now: clock.nowMs())
        }
    }

    func show() {
        setVisible(true)
    }

    func hide() {
        setVisible(false)
    }

    func setVisible(_ visible: Bool) {
        userHidden = !visible
        if visible {
            panel.show()
            startTimers()
            render(now: clock.nowMs())
        } else {
            stopTimers()
            panel.hide()
        }
        onVisibilityChange?(panel.isVisible)
    }

    func begin(session: Int) {
        self.session = session
        reducer.begin(session: session)
        activity = CaptionActivity(collapseMs: min(30_000, max(1_000, settings.subtitleCollapseS * 1000)))
        appeared = false
        share = settings.microphoneEnabled ? 1 : 1
        shareFrom = share
        shareTo = share
        lastSpeechAt = clock.nowMs()
        fadeStarted = nil
        fadingOut = false
        sysPage = 0
        micPage = 0
        pendingPages = 0
        paused = false
        if panel.isVisible {
            render(now: clock.nowMs())
        }
    }

    func apply(_ subtitle: Subtitle, session: Int) {
        guard !paused else { return }
        guard reducer.apply(subtitle, session: session) else { return }
        let now = clock.nowMs()
        if !subtitle.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            activity.note(source: subtitle.source, text: subtitle.text, at: now)
            lastSpeechAt = now
            cancelFade()
            if !appeared {
                appeared = true
                appearStarted = now
            }
        }
        if !subtitle.partial {
            enqueuePages(for: subtitle.source)
        }
        render(now: now)
    }

    /// Тесты: один раз сбрасывает черновики, замораживает активность, текст остаётся.
    func pause() {
        guard !paused else { return }
        paused = true
        reducer.clearDrafts()
        activity.freeze(at: clock.nowMs())
        render(now: clock.nowMs())
    }

    func resume() {
        guard paused else { return }
        let now = clock.nowMs()
        activity.unfreeze(at: now)
        paused = false
        lastSpeechAt = now
        render(now: now)
    }

    private func startTimers() {
        stopTimers()
        activityTimer = Timer.scheduledTimer(withTimeInterval: Double(CaptionTiming.activityTickMs) / 1000, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        motionTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.render(now: self?.clock.nowMs() ?? 0)
            }
        }
    }

    private func stopTimers() {
        activityTimer?.invalidate()
        motionTimer?.invalidate()
        activityTimer = nil
        motionTimer = nil
    }

    private func tick() {
        guard panel.isVisible, !paused else { return }
        render(now: clock.nowMs())
    }

    private func render(now: Int) {
        guard panel.isVisible else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let snap = activity.snapshot(at: now, microphoneEnabled: settings.microphoneEnabled)
        if snap.targetShare != shareTo {
            shareFrom = share
            shareTo = snap.targetShare
            shareStarted = now
        }
        share = CaptionRegions.interpolatedShare(
            from: shareFrom,
            to: shareTo,
            elapsedMs: now - shareStarted,
            durationMs: CaptionTiming.regionMs,
            reduceMotion: reduceMotion)
        advancePages(now: now)
        updateAutohide(now: now, reduceMotion: reduceMotion)
        let appearElapsed = appeared ? now - appearStarted : CaptionTiming.firstAppearMs
        panel.render(
            sysText: pagedText(for: .sys),
            micText: pagedText(for: .mic),
            sysPhraseID: reducer.phraseID(for: .sys),
            micPhraseID: reducer.phraseID(for: .mic),
            share: share,
            microphoneEnabled: settings.microphoneEnabled,
            appearElapsedMs: appearElapsed,
            appeared: appeared,
            fade: fadeAmount(now: now, reduceMotion: reduceMotion),
            status: statusText(),
            reduceMotion: reduceMotion,
            nowMs: now)
    }

    private func statusText() -> String? {
        let sys = reducer.visibleText(for: .sys)
        let mic = reducer.visibleText(for: .mic)
        if sys.isEmpty && mic.isEmpty {
            if let notice, !notice.isEmpty { return notice }
            return "Слушаю…"
        }
        return nil
    }

    private func pagedText(for source: CaptionSource) -> String {
        let full = reducer.visibleText(for: source)
        guard !full.isEmpty else { return "" }
        let font = CaptionLayout.font(of: settings.subtitleFontSize)
        let width = max(40, panel.contentWidth)
        let lines = CaptionLayout.wrap(text: full, font: font, width: width)
        let limit = max(1, settings.subtitleLines)
        guard lines.count > limit else { return full }
        let page = source == .mic ? micPage : sysPage
        let start = min(page * limit, max(0, lines.count - limit))
        return lines[start..<min(lines.count, start + limit)].joined(separator: " ")
    }

    private func enqueuePages(for source: CaptionSource) {
        let full = reducer.visibleText(for: source)
        let font = CaptionLayout.font(of: settings.subtitleFontSize)
        let lines = CaptionLayout.wrap(text: full, font: font, width: max(40, panel.contentWidth))
        let limit = max(1, settings.subtitleLines)
        let pages = max(1, Int(ceil(Double(lines.count) / Double(limit))))
        pendingPages = min(8, pendingPages + max(0, pages - 1))
        if source == .mic {
            micPage = 0
            micPageAt = clock.nowMs()
        } else {
            sysPage = 0
            sysPageAt = clock.nowMs()
        }
    }

    private func advancePages(now: Int) {
        let limit = max(1, settings.subtitleLines)
        func advance(text: String, page: inout Int, stamped: inout Int) {
            let font = CaptionLayout.font(of: settings.subtitleFontSize)
            let lines = CaptionLayout.wrap(text: text, font: font, width: max(40, panel.contentWidth))
            let pages = max(1, Int(ceil(Double(max(lines.count, 1)) / Double(limit))))
            guard pages > 1, now - stamped >= CaptionTiming.pageHoldMs else { return }
            if page + 1 < pages {
                page += 1
                stamped = now
                pendingPages = max(0, pendingPages - 1)
            }
        }
        advance(text: reducer.visibleText(for: .sys), page: &sysPage, stamped: &sysPageAt)
        if settings.microphoneEnabled {
            advance(text: reducer.visibleText(for: .mic), page: &micPage, stamped: &micPageAt)
        }
    }

    private func updateAutohide(now: Int, reduceMotion: Bool) {
        guard settings.subtitleAutohide, appeared, pendingPages == 0 else {
            cancelFade()
            return
        }
        let wait = min(30_000, max(1_000, settings.subtitleAutohideS * 1000))
        guard now - lastSpeechAt >= wait else { return }
        if fadeStarted == nil {
            fadeStarted = now
            fadingOut = true
        }
        if fadeAmount(now: now, reduceMotion: reduceMotion) <= 0.02 {
            panel.orderOutKeepingSession()
        }
    }

    private func fadeAmount(now: Int, reduceMotion: Bool) -> Double {
        guard fadingOut, let fadeStarted else { return 1 }
        if reduceMotion { return 0 }
        let t = min(1, Double(now - fadeStarted) / Double(CaptionTiming.autoHideFadeMs))
        return 1 - t
    }

    private func cancelFade() {
        fadeStarted = nil
        fadingOut = false
        if panel.isVisible == false, appeared, !userHidden {
            panel.show()
        }
        panel.alpha = 1
    }
}
