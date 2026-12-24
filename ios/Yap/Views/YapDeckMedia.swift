import SwiftUI
import YapCore

// What of a conversation is drawn on a deck: its lines, and its photos and clips. The app's alone:
// everything else a deck is made of is in `YapDeckKit`, which the locked camera has as well.

// MARK: - Transcript and Attachments

/// A time in the gutter of a transcript.
struct YapDeckTimeStamp: View {
    let deck: YapDeck
    let time: String
    var lit = false

    var body: some View {
        Text(time)
            .font(.deckMono(10))
            .foregroundStyle(lit ? YapDeckInk.orange : deck.ink3)
            .frame(width: 38, alignment: .leading)
    }
}

/// One turn of a transcript on a deck: when, who, and what was said.
struct YapDeckTurnRow: View {
    let deck: YapDeck
    let time: String
    let name: String
    let nameColor: Color
    let text: String
    var size: CGFloat = 14.5
    /// Still being spoken: the stamp is lit and an orange caret follows the last word.
    var live = false
    var dim = false
    var lineLimit: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            YapDeckTimeStamp(deck: deck, time: time, lit: live)
            Text("\(Text(name).font(.yap(size - 0.5, .semibold, relativeTo: .subheadline, limit: 1.25)).foregroundStyle(nameColor))  \(Text(text).foregroundStyle(deck.ink))\(Text(live ? " ▍" : "").foregroundStyle(YapDeckInk.orange))")
                .font(.yap(size, relativeTo: .subheadline, limit: 1.25))
                .lineSpacing(2.5)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(dim ? 0.74 : 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A photo or a clip that has landed in the stream: its picture, what kind it is, and what
/// it says.
struct YapDeckVisualCard: View {
    let deck: YapDeck
    let moment: YapVisualMoment
    let detail: String
    /// Something still to come of it: that it is waiting to sync.
    var status: String?

    var body: some View {
        HStack(spacing: 11) {
            YapDeckVisualThumb(moment: moment, width: 84, height: 58, radius: 6)
            VStack(alignment: .leading, spacing: 4.5) {
                Text(moment.displayLabel)
                    .font(.deckUI(13.5, .semibold))
                    .foregroundStyle(deck.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(.deckUI(12))
                    .foregroundStyle(deck.ink2)
                    .lineLimit(1)
                if let status {
                    YapDeckLegend(status, size: 11, color: deck.ink3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(deck.card))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(deck.cardStroke, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(deck.dark ? 0.25 : 0.06), radius: 3, y: 1.5)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A photo, or a clip's poster frame, at any shape. A clip says how long it is. Of a locked moment
/// its colours and a lock and nothing else, from the same update of the screen on that the lock is
/// in: the photo does not fade out (`YapVisualThumbnail`).
struct YapDeckVisualThumb: View {
    let moment: YapVisualMoment
    var width: CGFloat?
    var height: CGFloat
    var radius: CGFloat = 7
    var showsDuration = true

    private let maxPixel: Int
    @State private var picture: YapDecodedPicture?
    @ObservedObject private var looks = YapLookSwitches.shared

    /// `isJournal`: as large as the page is wide, and decoded with the pixels for it.
    init(
        moment: YapVisualMoment, width: CGFloat? = nil, height: CGFloat, radius: CGFloat = 7, showsDuration: Bool = true, isJournal: Bool = false
    ) {
        self.moment = moment
        self.width = width
        self.height = height
        self.radius = radius
        self.showsDuration = showsDuration
        let points = max(width ?? 0, height), scale = UITraitCollection.current.displayScale
        maxPixel = isJournal
            ? YapThumbnailBucket.journalPixels(points: points, scale: scale) : YapThumbnailBucket.pixels(points: points, scale: scale)
        _picture = State(initialValue: .ready(for: moment, maxPixel: maxPixel))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if moment.isLocked {
                YapLockedMomentFace(moment: moment, glyph: max(10, min(width ?? height, height) * 0.26))
                    .transition(.identity)
            } else {
                VibePaletteGradient(palette: moment.displayPalette)
                    .overlay {
                        if let picture, picture.shows(moment) {
                            Image(uiImage: picture.image)
                                .resizable()
                                .scaledToFill()
                                .transition(.identity)
                        }
                    }
                    .transition(.identity)
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(shape)
        // What is cut off of a wide picture is not there for a finger either: it would take the taps
        // of the one beside it.
        .contentShape(shape)
        .overlay(alignment: .bottomTrailing) {
            if showsDuration, !moment.isLocked, let video = moment.video {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill").font(.system(size: 6.5, weight: .bold))
                    Text(video.durationLabel).font(.deckMono(8.5, .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.66), in: Capsule())
                .padding(4)
            }
        }
        .accessibilityHidden(true)
        .task(id: YapDecodedPicture.key(of: moment, maxPixel: maxPixel, looks.rules)) {
            let loaded = await YapDecodedPicture.load(for: moment, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            picture = loaded
        }
    }
}
