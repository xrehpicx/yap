import SwiftUI
import YapCore

/// What a lane offers at the start of the bar: a Pocket draft by its label, or a reply.
struct YapSilentChipSlot: View {
    @ObservedObject var silent: YapSilentTypingCoordinator
    let palette: YapKeyboardPalette
    let height: CGFloat
    let feedback: YapKeyboardFeedbackController

    var body: some View {
        ForEach(silent.chips) { chip in
            Button {
                feedback.barTap()
                silent.tap(chip)
            } label: {
                Label(chip.title, systemImage: chip.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.activeCandidateLabel)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: 128)
                    .frame(height: min(34, max(height - 10, 22)))
                    .background(Capsule().fill(palette.activeCandidateFill))
                    .frame(height: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
            .accessibilityIdentifier("yap_silent_chip_\(chip.id)")
        }
    }
}
