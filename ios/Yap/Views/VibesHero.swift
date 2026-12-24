import SwiftUI
import YapCore

// The top of the Vibes tab: where the page came from, today on its cover, and the persona
// the paired Mac wrote.

// MARK: - A Day's Cover

/// The sleeve of a day: the photo chosen as its cover, the cover the Mac painted, or the one
/// composed on this iPhone. A day of nothing but locked moments gets the lock, and so does one
/// whose cover Privacy Lock hides.
struct VibeDaySleeve: View {
    let day: YapVibesDay
    let style: YapEditorialCoverSleeve.Style

    @EnvironmentObject private var library: YapEditorialLibraryModel

    var body: some View {
        if day.hidesCover {
            VibeLockedTile(cornerRadius: style.radius, glyphSize: style.side * 0.24)
                .frame(width: style.side, height: style.side)
        } else {
            let composed = day.composedCover(in: library)
            YapEditorialCoverSleeve(
                seed: day.date,
                reference: day.artwork,
                palette: composed?.palette ?? day.displayPalette,
                localCoverFilename: day.localCoverFilename,
                generated: composed?.generatedCover,
                style: style
            )
            .overlay(alignment: .topTrailing) {
                // The cover is a photo taken that day, not painted art.
                if day.localCoverFilename != nil, style == .vibesCard || style == .vibesHero {
                    YapRealPhotoBadge()
                }
            }
        }
    }
}

extension YapVibesDay {
    /// The cover composed here, for a day that has neither a photo nor a painted cover.
    @MainActor
    func composedCover(in library: YapEditorialLibraryModel) -> YapMeetingCover? {
        artwork == nil && localCoverFilename == nil && !hidesCover ? library.dayCovers[date] : nil
    }
}

/// The wash of a day's cover behind the top of a page.
struct VibeDayCrown: View {
    let day: YapVibesDay
    var height: CGFloat = 420

    @EnvironmentObject private var library: YapEditorialLibraryModel

    var body: some View {
        if !day.hidesCover {
            let composed = day.composedCover(in: library)
            YapCoverCrownBackdrop(
                seed: day.date,
                reference: day.artwork,
                palette: composed?.palette ?? day.displayPalette,
                localCoverFilename: day.localCoverFilename,
                generated: composed?.generatedCover,
                height: height
            )
        }
    }
}

// MARK: - Status

/// Where the page came from, under its title: "MacBook Pro · Synced 2 min ago".
struct VibeStatusPill: View {
    let macName: String

    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let link = link
            HStack(spacing: 6) {
                Image(systemName: symbol(link))
                    .imageScale(.small)
                    .accessibilityHidden(true)
                Text(YapVibesPresentation.status(
                    link, macName: macName.isEmpty ? (sync.state.macName ?? "") : macName,
                    lastSyncedAt: sync.state.lastSyncedAt, now: context.date
                ))
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .font(.yap(12, .medium, mono: true, relativeTo: .caption1, limit: 1.25))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(YapEditorialPalette.control, in: Capsule())
            .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vibes_status_pill")
    }

    private var link: YapVibesPresentation.Link {
        guard sync.isPaired else { return .unpaired }
        switch sync.activity {
        case .syncing: return .syncing
        case .failed: return .unreachable
        case .updateRequired(let requirement): return .needsUpdate(requirement.title)
        case .idle: return .idle
        }
    }

    private func symbol(_ link: YapVibesPresentation.Link) -> String {
        switch link {
        case .unpaired: return "iphone"
        case .unreachable: return "wifi.slash"
        case .needsUpdate: return "exclamationmark.arrow.triangle.2.circlepath"
        case .idle, .syncing: return "desktopcomputer"
        }
    }
}

// MARK: - Today

/// Today: its cover, what kind of day it is, the chill score and how it moved, the moods as
/// one strand across the page, and what was counted. It is here without a Mac as well.
struct VibeTodayHero: View {
    let day: YapVibesDay
    let snapshot: YapVibesSnapshot

    @Environment(\.dynamicTypeSize) private var typeSize

    private var shares: [YapVibesMoodShare] {
        YapVibesPresentation.moods(of: day)
    }

    var body: some View {
        // Beside the cover there is no room for words at the accessibility sizes.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 18))
        VStack(alignment: .leading, spacing: 16) {
            layout {
                VibeDaySleeve(day: day, style: .vibesHero)
                VStack(alignment: .leading, spacing: 8) {
                    Text(YapVibesPresentation.eyebrow(day.date, calendar: VibeFormat.calendar(for: snapshot)))
                        .font(.yap(11, .semibold, mono: true, relativeTo: .caption2, limit: 1.3))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(headline)
                        .font(.vibeSerif(25, relativeTo: .title2))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .lineLimit(3)
                        .minimumScaleFactor(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                    if let score = day.chillScore {
                        VibeChillFigure(
                            score: score, change: change?.change, since: change?.since, size: 40
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 10) {
                if !shares.isEmpty {
                    YapEditorialMoodRibbon(bands: YapMoodRibbon.bands(shares: shares), height: 8)
                    YapMoodLegend(moods: shares.compactMap(\.vibeMood))
                }
                Text(YapVibesPresentation.counts(of: day))
                    .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    .minimumScaleFactor(0.75)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var headline: String {
        if let archetype = day.archetype { return archetype.title }
        if let mood = day.dominantMoodLabel { return "Mostly \(mood.lowercased())" }
        return day.isSealed ? "Kept private" : "A quiet day so far"
    }

    private var change: (change: Int, since: String)? {
        YapVibesPresentation.chillChange(of: day, daily: snapshot.trends.daily).map {
            ($0.change, VibeFormat.dayLabel($0.since, in: snapshot))
        }
    }

    private var spoken: String {
        var parts = ["Today", headline]
        if let score = day.chillScore { parts.append("Chill score \(score)") }
        if let change { parts.append(VibeChillFigure.spoken(change.change, since: change.since)) }
        if !shares.isEmpty { parts.append("Moods: " + shares.map(\.label).joined(separator: ", ")) }
        parts.append(YapVibesPresentation.counts(of: day))
        return parts.joined(separator: ". ")
    }
}

extension Font {
    /// The one place Vibes is set in a serif: what kind of day, week or voice it is.
    static func vibeSerif(_ size: CGFloat, relativeTo style: UIFont.TextStyle) -> Font {
        let scaled = min(UIFontMetrics(forTextStyle: style).scaledValue(for: size), size * 1.35)
        return .system(size: scaled, weight: .medium, design: .serif).italic()
    }
}

/// The chill score as a figure, and how it moved. More or less chill is neither good nor
/// bad, so the change is not colored.
struct VibeChillFigure: View {
    let score: Int
    var change: Int?
    /// What the change is against: "Yesterday", "last week".
    var since: String?
    var size: CGFloat = 40

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(score)")
                .font(.yap(size, .semibold, mono: true, relativeTo: .largeTitle, limit: 1.25))
                .tracking(-1.5)
                .foregroundStyle(YapEditorialPalette.ink)
                .contentTransition(.numericText())
            VStack(alignment: .leading, spacing: 1) {
                Text("chill")
                    .foregroundStyle(.secondary)
                if let change, let since {
                    HStack(spacing: 3) {
                        Image(systemName: change > 0 ? "arrow.up" : (change < 0 ? "arrow.down" : "equal"))
                            .font(.yap(9, .bold, relativeTo: .caption2, limit: 1.25))
                        Text(change == 0 ? "vs \(since.lowercased())" : "\(abs(change)) vs \(since.lowercased())")
                    }
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }
            }
            .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.25))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chill score")
        .accessibilityValue(["\(score) out of 100", change.flatMap { change in since.map { Self.spoken(change, since: $0) } }]
            .compactMap { $0 }.joined(separator: ", "))
    }

    static func spoken(_ change: Int, since: String) -> String {
        change == 0 ? "no change from \(since)" : "\(change > 0 ? "up" : "down") \(abs(change)) from \(since)"
    }
}

// MARK: - Voice Persona

/// The persona the Mac wrote from the last weeks of talking, under the cover painted for it.
struct VibePersonaCard: View {
    let persona: YapVibesPersona

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            YapArtworkView(reference: persona.artwork, palette: persona.displayPalette, maxPixel: YapArtworkCache.maxPixels)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            VStack(alignment: .leading, spacing: 6) {
                Text("VOICE PERSONA")
                    .font(.yap(11, .semibold, mono: true, relativeTo: .caption2, limit: 1.3))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Text(persona.title)
                    .font(.vibeSerif(24, relativeTo: .title2))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(2)
                if let words = persona.summary.isEmpty ? persona.caption : persona.summary {
                    Text(words)
                        .font(.yap(14, relativeTo: .subheadline))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .yapEditorialCard(radius: 18)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vibes_persona_card")
    }
}

/// Where the persona would be, on an iPhone without a Mac.
struct VibePairMacRow: View {
    var body: some View {
        NavigationLink(value: VibeRoute.pairMac) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.yap(17, relativeTo: .body, limit: 1.2))
                    .foregroundStyle(.secondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pair your Mac")
                        .font(.yap(15, .semibold, relativeTo: .subheadline))
                        .foregroundStyle(YapEditorialPalette.ink)
                    Text("Adds its meetings, painted covers and your Voice Persona.")
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .yapEditorialCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("vibes_pair_mac")
    }
}
