import SwiftUI
import YapCore

/// What a lane shows in the keys' place: the Reply Pad, or the Pocket. Lane B draws both. Nothing
/// opens either yet, and the way back to the keys is here already.
struct YapSilentPanelView: View {
    let panel: YapSilentTypingCoordinator.Panel
    @ObservedObject var silent: YapSilentTypingCoordinator
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController

    var body: some View {
        Button {
            feedback.tap()
            silent.show(nil)
        } label: {
            Label("Back to Keys", systemImage: "keyboard")
                .font(.system(size: 16))
                .foregroundStyle(palette.label)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("yap_silent_panel_close")
    }
}
