import SwiftUI
import YapCore

/// What Yap has just written, on the bar until the next key. Lane A tints the words that are new
/// and puts the safety chips after them; until then it is the sentence alone.
struct YapSilentReceiptStrip: View {
    let edit: YapSilentEdit
    @ObservedObject var silent: YapSilentTypingCoordinator
    let palette: YapKeyboardPalette
    let height: CGFloat

    var body: some View {
        Text(edit.inserted)
            .font(.system(size: 14))
            .foregroundStyle(palette.candidateLabel)
            .lineLimit(1)
            .truncationMode(.head)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .accessibilityIdentifier("yap_silent_receipt")
    }
}
