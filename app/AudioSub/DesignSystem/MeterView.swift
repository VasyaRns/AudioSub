import SwiftUI

/// Полоски уровня. Панель и дашборд сохраняют свои текущие размеры, шаг и цвет покоя.
struct MeterView: View {
    enum Style {
        case panel
        case dashboard
    }

    var levels: [CGFloat]
    var active: Bool
    var style: Style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch style {
            case .panel:
                panelMeter
            case .dashboard:
                dashboardMeter
            }
        }
        .transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }

    private var panelMeter: some View {
        HStack(alignment: .center, spacing: SpaceToken.xs) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, value in
                Capsule()
                    .fill(active ? ColorToken.accent : ColorToken.meterIdle)
                    .frame(width: 3, height: panelHeight(value))
            }
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
    }

    private var dashboardMeter: some View {
        HStack(alignment: .center, spacing: SpaceToken.meter) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, value in
                RoundedRectangle(cornerRadius: RadiusToken.meterBar)
                    .fill(active ? ColorToken.accent : ColorToken.selected)
                    .frame(width: 3, height: dashboardHeight(value))
            }
        }
        .frame(width: 108, height: 24)
    }

    /// При Reduce Motion полоски не прыгают: остаётся цвет активности и VoiceOver-значение.
    private func panelHeight(_ value: CGFloat) -> CGFloat {
        if reduceMotion || !active { return 3 }
        return max(3, value * 28)
    }

    private func dashboardHeight(_ value: CGFloat) -> CGFloat {
        if reduceMotion || !active { return 2 }
        return max(4, value * 24)
    }
}
