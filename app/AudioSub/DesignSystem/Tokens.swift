import AppKit
import SwiftUI

/// Общие цвета экранов. Компоненты sRGB не менялись при выносе из `Palette`.
enum ColorToken {
    static let window = Channels.window.color
    static let sidebar = Channels.sidebar.color
    static let card = Channels.card.color
    static let field = Channels.field.color
    static let selected = Channels.selected.color
    static let text = Channels.text.color
    static let secondary = Channels.secondary.color
    static let tertiary = Channels.tertiary.color
    static let accent = Channels.accent.color
    static let bar = Channels.bar.color
    static let ok = Channels.ok.color
    static let stop = Channels.stop.color
    static let border = Channels.border.color
    /// Полоски meter в панели, пока запись не идёт. Тот же `#4A4A52`, что был в `PanelView`.
    static let meterIdle = Channels.meterIdle.color

    /// Те же компоненты для `NSTextView`: SwiftUI `Color` в атрибуты текста не кладётся.
    enum AppKit {
        static let text = Channels.text.nsColor()
        static let secondary = Channels.secondary.nsColor()
        static let accent = Channels.accent.nsColor()
        static let accentFill = Channels.accent.nsColor(alpha: 0.2)
        static let selection = Channels.accent.nsColor(alpha: 0.4)
    }
}

/// Текущие размеры шрифта экранов. Числа совпадают с прежними `.system(size:)`.
enum TypeToken {
    static let railTick: CGFloat = 10
    static let compact: CGFloat = 9
    static let caption: CGFloat = 11
    static let captionLoose: CGFloat = 11.5
    static let footnote: CGFloat = 12
    static let footnoteLoose: CGFloat = 12.5
    static let body: CGFloat = 13
    static let bodyLoose: CGFloat = 13.5
    static let callout: CGFloat = 14
    static let headline: CGFloat = 15
    static let sheetTitle: CGFloat = 18
    static let readerTitle: CGFloat = 22
    static let statValue: CGFloat = 24
    static let pageTitle: CGFloat = 26
    static let heroClock: CGFloat = 40

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// Те же размеры для `NSTextView`.
    enum AppKit {
        static func font(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
            NSFont.systemFont(ofSize: size, weight: weight)
        }

        static func monospacedDigit(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
            NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        }
    }
}

/// Текущие отступы и промежутки. Числа не округлялись.
enum SpaceToken {
    static let hairline: CGFloat = 1
    static let tight: CGFloat = 2
    static let meter: CGFloat = 2.5
    static let xs: CGFloat = 3
    static let sm: CGFloat = 4
    static let chip: CGFloat = 6
    static let chart: CGFloat = 7
    static let inline: CGFloat = 8
    static let row: CGFloat = 9
    static let control: CGFloat = 10
    static let menu: CGFloat = 11
    static let card: CGFloat = 12
    static let list: CGFloat = 14
    static let sidebar: CGFloat = 15
    static let section: CGFloat = 16
    static let panel: CGFloat = 17
    static let cardPad: CGFloat = 18
    static let hero: CGFloat = 19
    static let sheet: CGFloat = 20
    static let reader: CGFloat = 22
    static let page: CGFloat = 24
    static let settingsPage: CGFloat = 28
    static let dashboardPage: CGFloat = 30
    static let modelsPage: CGFloat = 32
}

/// Текущие скругления карточек, полей и кнопок.
enum RadiusToken {
    static let meterBar: CGFloat = 2
    static let chip: CGFloat = 6
    static let field: CGFloat = 7
    static let control: CGFloat = 8
    static let inset: CGFloat = 9
    static let card: CGFloat = 10
    static let panel: CGFloat = 12
    static let menuBar: CGFloat = 14
}

private enum Channels {
    static let window = RGB(0x1C, 0x1C, 0x1F)
    static let sidebar = RGB(0x24, 0x24, 0x28)
    static let card = RGB(0x2A, 0x2A, 0x2F)
    static let field = RGB(0x35, 0x35, 0x3B)
    static let selected = RGB(0x3A, 0x3A, 0x41)
    static let text = RGB(0xF2, 0xF2, 0xF5)
    static let secondary = RGB(0xA1, 0xA1, 0xAA)
    static let tertiary = RGB(0x91, 0x91, 0x91)
    static let accent = RGB(0x0A, 0x84, 0xFF)
    static let bar = RGB(0x2B, 0x5C, 0x9E)
    static let ok = RGB(0x30, 0xD1, 0x58)
    static let stop = RGB(0xFF, 0x45, 0x3A)
    static let border = RGB(0x3C, 0x3C, 0x43)
    static let meterIdle = RGB(0x4A, 0x4A, 0x52)
}

private struct RGB {
    var red: Int
    var green: Int
    var blue: Int

    init(_ red: Int, _ green: Int, _ blue: Int) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    var color: Color {
        Color(red: Double(red) / 255.0, green: Double(green) / 255.0, blue: Double(blue) / 255.0)
    }

    func nsColor(alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat(red) / 255.0,
            green: CGFloat(green) / 255.0,
            blue: CGFloat(blue) / 255.0,
            alpha: alpha
        )
    }
}
