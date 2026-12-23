import SwiftUI
import YapCore
import YapSemantics

/// What a search found by its meaning, set apart from what has the words themselves.
struct YapRelatedHeader: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Related")
                .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.secondary)
            Text("The same idea, in other words")
                .font(.yap(12, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 22)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("search_related_header")
    }
}

/// The line that is close to what was searched for. A tap shows it in its day.
struct YapRelatedMomentRow: View {
    let moment: YapRelatedMoment
    let onOpen: () -> Void

    /// "Yesterday, 3:40 PM · Maya".
    private var meta: String {
        let time = moment.saidAt.formatted(date: .omitted, time: .shortened)
        return ["\(YapMeetingLibrary.dayLabel(moment.day)), \(time)", moment.speaker].compactMap { $0 }
            .joined(separator: " · ")
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 3) {
                Text(moment.line)
                    .font(.yap(15, relativeTo: .subheadline))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Text(meta)
                    .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { YapHairline(faint: true) }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows it in its day")
        .accessibilityIdentifier("ambient_related_row")
    }
}
