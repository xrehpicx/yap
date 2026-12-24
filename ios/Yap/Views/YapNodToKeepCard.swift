import SwiftUI
import YapCore

/// "Keep this?", over whatever page is up, while Yap waits for a nod (`YapHeadphoneMotionService`).
/// The two buttons do the same, for whoever would rather tap. It goes by itself after eight seconds.
struct YapNodToKeepHost: ViewModifier {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var headMotion = YapHeadphoneMotionService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let offer = headMotion.offer, !model.settings.privacyLockEnabled {
                    card(offer)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.snappy(duration: 0.25), value: headMotion.offer)
    }

    private func card(_ offer: YapNodToKeep.Offer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Keep this?")
                    .font(.yap(13, .semibold, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                Text(offer.line)
                    .font(.yap(16, .semibold, relativeTo: .callout))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("nod_to_keep_line")
            }
            HStack(spacing: 10) {
                Button("Keep") { headMotion.answer(true) }
                    .buttonStyle(YapMatteButtonStyle(height: 44))
                    .accessibilityIdentifier("nod_to_keep_yes")
                Button("Not Now") { headMotion.answer(false) }
                    .buttonStyle(YapMatteButtonStyle(height: 44))
                    .accessibilityIdentifier("nod_to_keep_no")
            }
            Text("Nod to keep it, shake your head to let it go.")
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: 420, alignment: .leading)
        .background(YapEditorialPalette.canvas, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nod_to_keep_card")
    }
}
