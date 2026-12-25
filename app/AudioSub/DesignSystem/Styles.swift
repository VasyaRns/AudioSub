import SwiftUI

/// Как `.plain`, но с откликом нажатия. Выключенная кнопка тускнеет до 0.5, как у `.plain`.
struct PressableButtonStyle: ButtonStyle {
    static let pressedOpacity = 0.75
    static let disabledOpacity = 0.5

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? Self.pressedOpacity : 1) : Self.disabledOpacity)
    }
}
