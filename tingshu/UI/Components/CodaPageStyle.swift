import SwiftUI

/// Coda DesignSystem/Theme.swift motion tokens used by the adapted pages.
enum CodaPageMotion {
    static let standard = Animation.easeInOut(duration: 0.25)
    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.7)
}

/// Coda ButtonStyles.ChipButtonStyle (iOS branch), with the app's accent binding.
struct CodaCategoryChipStyle: ButtonStyle {
    var isSelected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(isSelected ? .semibold : .medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Capsule().fill(isSelected
                ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.06))))
            .foregroundStyle(isSelected ? .white : .primary)
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .animation(reduceMotion ? nil : CodaPageMotion.spring, value: configuration.isPressed)
    }
}

/// Coda Components.ContentCrossfade: animate only the condition that changes,
/// never every row, image arrival or progress update in the page.
struct CodaContentCrossfade<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : CodaPageMotion.standard, value: value)
    }
}

/// Coda PageFormStyle's iOS grouped form, including the iPad canvas treatment.
struct CodaSettingsFormStyle: ViewModifier {
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content.formStyle(.grouped).scrollContentBackground(.hidden)
        } else {
            content.formStyle(.grouped)
        }
    }
}
