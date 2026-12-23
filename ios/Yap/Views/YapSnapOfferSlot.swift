import SwiftUI
import YapCore

/// The line of the Saved pill that says where a photo went, which one question about the photo may
/// take the place of. There are no questions yet, and this is the line.
struct YapSnapOfferSlot<Destination: View>: View {
    let moment: YapVisualMoment
    @ViewBuilder var destination: Destination

    var body: some View {
        destination
    }
}
