import SwiftUI
import YapCore

/// A photo on its page, with its Glimpse over it when it has one. No photo has one yet, and this is
/// the photo.
struct YapGlimpsePlayerView<Photo: View>: View {
    let moment: YapVisualMoment
    @ViewBuilder var photo: Photo

    var body: some View {
        photo
    }
}
