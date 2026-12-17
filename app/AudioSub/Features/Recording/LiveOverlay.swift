import AppKit

/// Плавающие субтитры. Сессия только просит показать, спрятать и применить настройки.
@MainActor
final class LiveOverlay {
    let panel = SubtitlePanel()

    func apply(_ settings: SettingsDocument) {
        panel.apply(
            fontSize: settings.subtitleFontSize,
            opacity: settings.subtitleOpacity,
            lines: settings.subtitleLines,
            widthPercent: settings.subtitleWidth,
            fit: settings.subtitleFit)
    }

    func show() { panel.show() }
    func hide() { panel.hide() }
    func showPartial(_ text: String) { panel.showPartial(text) }
    func append(_ text: String) { panel.append(text) }
}
