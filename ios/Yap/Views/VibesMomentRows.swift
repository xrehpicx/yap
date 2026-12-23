import SwiftUI
import YapCore

// Meetings & Moments, as Vibes lists them: straight on the canvas under the day they were,
// each with its own cover. The same rows are on the tab, on a day's page and behind See All.

/// All, Meetings or Moments, in plain words.
struct VibeFilterBar: View {
    @Binding var filter: YapVibesFilter
    let meetings: [YapVibesMeeting]

    var body: some View {
        HStack(spacing: 18) {
            ForEach(YapVibesFilter.allCases) { option in
                YapTextFilterTab(
                    title: option.rawValue,
                    count: meetings.count(where: option.includes),
                    selected: filter == option
                ) {
                    withAnimation(.snappy(duration: 0.2)) { filter = option }
                }
                .accessibilityIdentifier("vibes_filter_\(option.id.lowercased())")
            }
            Spacer(minLength: 0)
        }
    }
}

/// The rows, under their days. In a `LazyVStack` each header and each row is its own item,
/// so nothing is made for a row that is not on screen.
struct VibeMomentRows: View {
    let meetings: [YapVibesMeeting]
    /// Off on a day's own page, which says which day it is.
    var showsDays = true

    @EnvironmentObject private var library: YapEditorialLibraryModel
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        ForEach(YapVibesPresentation.days(meetings)) { day in
            if showsDays {
                header(day)
            }
            ForEach(Array(day.meetings.enumerated()), id: \.element.id) { index, meeting in
                if index > 0 {
                    YapHairline(faint: true)
                        // Past the sleeve, so the covers stand in one column.
                        .padding(.leading, YapEditorialCoverSleeve.Style.vibesRow.side + 12)
                }
                row(meeting)
            }
        }
    }

    private func header(_ day: YapVibesMomentDay) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(day.label.uppercased())
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text("\(day.meetings.count)")
                .foregroundStyle(.tertiary)
        }
        .font(.yap(11, .semibold, mono: true, relativeTo: .caption2, limit: 1.3))
        .padding(.top, 16)
        .padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(day.label), \(day.meetings.count)")
        .accessibilityAddTraits(.isHeader)
    }

    /// A locked moment is listed and cannot be opened.
    @ViewBuilder
    private func row(_ meeting: YapVibesMeeting) -> some View {
        if meeting.isLocked {
            VibeLockedRow(meeting: meeting)
                .accessibilityIdentifier("vibes_meeting_locked")
        } else {
            let entry = library.entry(meeting.id)
            NavigationLink(value: VibeRoute.meeting(meeting.id)) {
                VibeMeetingRow(
                    meeting: meeting, entry: entry,
                    title: VibeFormat.title(meeting, entry: entry, isPrivacyLocked: model.settings.privacyLockEnabled),
                    isPrivacyLocked: model.settings.privacyLockEnabled
                )
            }
            .buttonStyle(VibeRowButtonStyle())
            .accessibilityIdentifier("vibes_meeting_\(meeting.id)")
        }
    }
}

extension VibeFormat {
    /// What a meeting goes by: the name it was given on this iPhone, when it was given one.
    static func title(_ meeting: YapVibesMeeting, entry: YapMeetingLibraryEntry?, isPrivacyLocked: Bool) -> String {
        isPrivacyLocked || meeting.isLocked ? meeting.title : (entry?.title ?? meeting.title)
    }
}

extension View {
    /// Has a cover composed for every moment these rows show that has none yet.
    func vibeCovers(for meetings: [YapVibesMeeting]) -> some View {
        modifier(VibeCoverRequest(ids: meetings.filter { !$0.isLocked }.map(\.id)))
    }
}

private struct VibeCoverRequest: ViewModifier {
    let ids: [String]

    @EnvironmentObject private var library: YapEditorialLibraryModel

    func body(content: Content) -> some View {
        content.task(id: ids) { library.showCovers(forListed: ids) }
    }
}

/// A row that dims under the finger, with no card to light up.
struct VibeRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}

/// A meeting or a moment: its cover, its title, when and how long, how it felt and what was
/// heard, and which of the two devices heard it.
struct VibeMeetingRow: View {
    let meeting: YapVibesMeeting
    /// The same meeting in the library, which knows its cover.
    let entry: YapMeetingLibraryEntry?
    let title: String
    let isPrivacyLocked: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isFromIPhone: Bool {
        meeting.id.hasPrefix(YapMeetingLibrary.localPrefix)
    }

    var body: some View {
        HStack(spacing: 12) {
            sleeve
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.yap(15, .semibold, relativeTo: .subheadline))
                    .tracking(-0.2)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(YapVibesPresentation.meta(meeting))
                    .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.85)
                chips
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Image(systemName: isFromIPhone ? "iphone" : "desktopcomputer")
                    .font(.yap(12, relativeTo: .caption1, limit: 1.2))
                    .foregroundStyle(.tertiary)
                Image(systemName: "chevron.right")
                    .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    @ViewBuilder
    private var sleeve: some View {
        if isPrivacyLocked {
            VibeLockedTile(
                cornerRadius: YapEditorialCoverSleeve.Style.vibesRow.radius,
                glyphSize: YapEditorialCoverSleeve.Style.vibesRow.side * 0.3
            )
            .frame(width: YapEditorialCoverSleeve.Style.vibesRow.side)
        } else if let entry {
            YapEditorialCoverSleeve(meeting: entry, style: .vibesRow)
        } else {
            // Not in the library yet, for a moment: what Vibes says of its cover.
            YapEditorialCoverSleeve(
                seed: meeting.id, title: meeting.title, reference: meeting.artwork, palette: meeting.palette, style: .vibesRow
            )
        }
    }

    @ViewBuilder
    private var chips: some View {
        let mood = YapVibesPresentation.mood(meeting.dominantMoodLabel, chillScore: meeting.chillScore)
        let sound = YapVibesPresentation.soundChip(meeting.sounds)
        if mood != nil || sound != nil {
            HStack(spacing: 6) {
                if let mood {
                    YapEditorialTag(
                        title: mood,
                        dot: meeting.vibeMood.map { YapEditorialPalette.paperMood($0, scheme) } ?? .secondary
                    )
                    .layoutPriority(1)
                }
                if let sound {
                    YapEditorialTag(title: sound.text, systemImage: VibeFormat.symbol(for: sound.sound))
                }
            }
            .padding(.top, 2)
        }
    }

    private var spoken: String {
        var parts = [title, YapVibesPresentation.meta(meeting)]
        if let label = meeting.dominantMoodLabel {
            parts.append(meeting.chillScore.map { "\(label), chill score \($0)" } ?? label)
        }
        let sounds = YapVibesPresentation.sounds(meeting.sounds).prefix(3).map(\.label)
        if !sounds.isEmpty { parts.append("Sounds: " + sounds.joined(separator: ", ")) }
        parts.append(isFromIPhone ? "Heard on this iPhone" : "From your Mac")
        return parts.joined(separator: ", ")
    }
}

/// A moment that is kept private: when it was, and nothing that comes from it. There is no
/// cover behind the lock, no color, nothing being loaded and nowhere to go.
struct VibeLockedRow: View {
    let meeting: YapVibesMeeting

    var body: some View {
        HStack(spacing: 12) {
            VibeLockedTile(cornerRadius: YapEditorialCoverSleeve.Style.vibesRow.radius)
                .frame(width: YapEditorialCoverSleeve.Style.vibesRow.side, height: YapEditorialCoverSleeve.Style.vibesRow.side)
            VStack(alignment: .leading, spacing: 4) {
                Text(YapVibesMeeting.lockedTitle)
                    .font(.yap(15, .semibold, relativeTo: .subheadline))
                    .tracking(-0.2)
                    .foregroundStyle(.secondary)
                Text(YapVibesPresentation.meta(meeting))
                    .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 11)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(YapVibesMeeting.lockedTitle), \(YapVibesPresentation.meta(meeting)), kept private")
    }
}

// MARK: - See All

/// Every meeting and moment Vibes has, to scroll and to search.
struct VibeAllMeetingsView: View {
    @ObservedObject var vibes: YapVibesModel

    @EnvironmentObject private var library: YapEditorialLibraryModel
    @EnvironmentObject private var model: YapAppModel
    @State private var filter: YapVibesFilter = .all
    @State private var query = ""

    var body: some View {
        let all = vibes.snapshot.meetings
        let isLocked = model.settings.privacyLockEnabled
        let shown = YapVibesPresentation.listed(all, filter: filter, query: query) {
            VibeFormat.title($0, entry: library.entry($0.id), isPrivacyLocked: isLocked)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VibeFilterBar(filter: $filter, meetings: all)
                if shown.isEmpty {
                    if query.isEmpty {
                        VibeNothingListed(filter: filter)
                    } else {
                        ContentUnavailableView.search(text: query)
                            .padding(.top, 40)
                    }
                } else {
                    VibeMomentRows(meetings: shown)
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 4)
        }
        .yapFloatingBarClearance()
        .scrollDismissesKeyboard(.interactively)
        .searchable(
            text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Titles, moods, sounds"
        )
        .vibeCovers(for: shown)
        .yapEditorialCanvas()
        .navigationTitle("Meetings & Moments")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("vibes_all_meetings")
    }
}

/// A filter with nothing behind it.
struct VibeNothingListed: View {
    let filter: YapVibesFilter

    var body: some View {
        Text(filter == .moments ? "No Ambient moments in the last 30 days." : "No meetings in the last 30 days.")
            .font(.yap(14, relativeTo: .subheadline))
            .foregroundStyle(.secondary)
            .padding(.vertical, 20)
    }
}
