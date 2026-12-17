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

    /// Те же компоненты для `NSTextView`: SwiftUI `Color` в атрибуты текста не кладётся.
    enum AppKit {
        static let text = Channels.text.nsColor()
        static let secondary = Channels.secondary.nsColor()
        static let accent = Channels.accent.nsColor()
        static let accentFill = Channels.accent.nsColor(alpha: 0.2)
        static let selection = Channels.accent.nsColor(alpha: 0.4)
    }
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
