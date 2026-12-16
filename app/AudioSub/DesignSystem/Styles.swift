import SwiftUI

/// Как `.plain`, но с откликом нажатия. Выключенная кнопка тускнеет до 0.5, как у `.plain`.
struct PressableButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.5)
    }
}
