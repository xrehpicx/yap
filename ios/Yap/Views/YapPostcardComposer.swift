import SwiftUI
import YapCore

/// "Make Postcard", among the ways to share a photo. Not offered yet, and nothing is there.
struct YapPostcardComposer: View {
    let moment: YapVisualMoment

    /// Only for a photo with words to go on the card.
    static func isOffered(for moment: YapVisualMoment) -> Bool {
        false
    }

    var body: some View {
        EmptyView()
    }
}
