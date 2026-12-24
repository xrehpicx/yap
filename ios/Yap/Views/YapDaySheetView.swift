import SwiftUI
import YapCards
import YapCore

/// A day on one page, to look at, print or give to somebody.
struct YapDaySheetView: View {
    @StateObject private var session: YapDaySheetSession

    init(day: String, app: YapAppModel) {
        _session = StateObject(wrappedValue: YapDaySheetSession(day: day, app: app))
    }

    var body: some View {
        YapCardPage(session: session, title: "Day Sheet") {
            YapCardPreview(image: session.page, isFailed: session.isFailed)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isImage)
                .accessibilityLabel("Day Sheet")
                .accessibilityIdentifier("day_sheet_page")
            if session.hasWords {
                Toggle("Show What Was Said", isOn: $session.showsWords)
                    .toggleStyle(YapSwitchStyle())
                    .font(YapJournalType.reading)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 50)
                    .yapEditorialCard()
                    .accessibilityIdentifier("day_sheet_words")
            }
        } actions: {
            Menu {
                Button("Share Picture", systemImage: "photo") { session.share(as: .png) }
                    .accessibilityIdentifier("day_sheet_share_picture")
                Button("Share PDF", systemImage: "doc.richtext") { session.share(as: .pdf) }
                    .accessibilityIdentifier("day_sheet_share_pdf")
            } label: { YapCardShareLabel() }
                .accessibilityIdentifier("card_share")
        }
    }
}

/// The Day Chord under the date in Ambient. A tap opens the Day Sheet it is on as well. Never there under
/// Privacy Lock.
struct AmbientDayChordRow: View {
    let chord: YapDayChord?
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: onOpen) {
            Group {
                if let chord {
                    YapDayChordStrip(chord, ink: YapEditorialPalette.ink) { name in
                        YapVibeMood(wire: name).map { YapEditorialPalette.paperMood($0, scheme) }
                    }
                    .transition(.opacity)
                } else {
                    // Its room is kept while it is worked out, so the day does not move.
                    Color.clear
                }
            }
            .frame(height: 28)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the Day Sheet")
        .accessibilityIdentifier("ambient_day_chord")
    }
}
