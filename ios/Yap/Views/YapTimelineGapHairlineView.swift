import SwiftUI
import YapCore

/// What there is to say about a stretch with nothing in it, on one quiet line between two cards:
/// `On a call · 12 min ─────`. A silence under an hour has none: it is the space between the cards.
struct AmbientInterludeView: View {
    let interlude: YapAmbientInterlude

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 10) {
            Text(interlude.text(time: Self.time))
                .font(YapJournalType.whisper)
                .foregroundStyle(YapEditorialPalette.ink2)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .layoutPriority(1)
            if !typeSize.isAccessibilitySize {
                Rectangle()
                    .fill(YapEditorialPalette.hairline)
                    .frame(height: 0.5)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(interlude.accessibilityText(time: Self.time))
    }

    private static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
