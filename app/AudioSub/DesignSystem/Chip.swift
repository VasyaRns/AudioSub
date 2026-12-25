import SwiftUI

/// Плашка модели, бейдж статуса или чип истории. Форма и вес держат текущий вид каждого экрана.
struct Chip: View {
    enum Shape {
        case rounded
        case capsule
    }

    var text: String
    var color: Color = ColorToken.secondary
    var tinted = false
    var weight: Font.Weight = .medium
    var verticalPadding: CGFloat = SpaceToken.xs
    var shape: Shape = .rounded

    var body: some View {
        Text(text)
            .font(TypeToken.font(TypeToken.caption, weight: weight))
            .foregroundStyle(color)
            .padding(.horizontal, SpaceToken.inline)
            .padding(.vertical, verticalPadding)
            .background { fill }
    }

    @ViewBuilder
    private var fill: some View {
        let fillColor = tinted ? color.opacity(0.16) : ColorToken.field
        switch shape {
        case .rounded:
            RoundedRectangle(cornerRadius: RadiusToken.chip).fill(fillColor)
        case .capsule:
            Capsule().fill(fillColor)
        }
    }
}
