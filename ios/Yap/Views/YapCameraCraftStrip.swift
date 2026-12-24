import SwiftUI
import YapCore

/// Natural, the four shapes, and the way to the recipes. Every key is 44 points to the touch.
struct YapCameraCraftStrip: View {
    let state: YapCameraCraftState
    let actions: YapCameraCraftActions
    /// Off in the locked camera, which knows nothing of the recipes and what they are called.
    var hasRecipes = true

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                key(YapNaturalOpticsPlan.label, isOn: state.isNatural, action: actions.toggleNatural)
                    .accessibilityHint("Less processing: softer sharpening and quieter colors")
                    .accessibilityIdentifier("camera_natural")
                mark
                ForEach(YapCameraAspectRatio.allCases, id: \.self) { ratio in
                    key(ratio.label, isOn: state.ratio == ratio) { actions.setRatio(ratio) }
                        .accessibilityLabel(ratio == .panorama ? "Panorama, 65 to 24" : ratio.label.replacingOccurrences(of: ":", with: " to "))
                        .accessibilityIdentifier("camera_ratio_\(ratio.label)")
                }
                if hasRecipes {
                    mark
                    key(state.recipeName ?? "Film", symbol: "film", isOn: state.hasRecipe, action: actions.openRecipes)
                        .accessibilityLabel("Film Recipes")
                        .accessibilityValue(state.recipeName ?? (state.hasRecipe ? "On" : "Off"))
                        .accessibilityIdentifier("camera_film_recipes")
                }
            }
            .padding(.horizontal, 6)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 44)
        .clipShape(Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Optics")
        .accessibilityIdentifier("camera_craft_strip")
    }

    private var mark: some View {
        Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 18).accessibilityHidden(true)
    }

    private func key(_ title: String, symbol: String? = nil, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).imageScale(.small) }
                Text(title).lineLimit(1).frame(maxWidth: 110).fixedSize()
            }
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(isOn ? 1 : 0.72))
            .padding(.horizontal, 9)
            .frame(height: 34)
            .background(Color.white.opacity(isOn ? 0.24 : 0), in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
