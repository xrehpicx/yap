import SwiftUI
import YapCore

// A day, opened from the Vibes tab. It reads the current Vibes each time it draws, so a sync,
// or Privacy Lock being switched on, shows on a page that is already open. A meeting or a
// moment opens `MeetingDetailView`, the same page the Meetings tab opens.

/// The large cover at the top of a detail page, with a glow in its own color.
private struct VibeDetailCover: View {
    let reference: YapArtworkReference?
    let palette: YapVibesPalette
    let glyph: String
    var localCoverFilename: String?

    var body: some View {
        VibeCover(
            reference: reference,
            palette: palette,
            glyph: glyph,
            glyphSize: 84,
            cornerRadius: 26,
            localCoverFilename: localCoverFilename
        )
            .frame(maxWidth: 300)
            .shadow(color: palette.dominant.color.opacity(0.34), radius: 26, y: 14)
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
    }
}

/// A mood and a chill score, side by side under a title.
private struct VibeMoodChips: View {
    let mood: YapVibeMood?
    let label: String?
    let chillScore: Int?

    var body: some View {
        if label != nil || chillScore != nil {
            HStack(spacing: 8) {
                if let label {
                    HStack(spacing: 6) {
                        VibeMoodDot(mood: mood)
                        Text(label)
                    }
                    .modifier(VibeChip())
                }
                if let chillScore {
                    Text("\(chillScore) Chill")
                        .monospacedDigit()
                        .modifier(VibeChip())
                        .accessibilityLabel("Chill score \(chillScore)")
                }
            }
        }
    }
}

private struct VibeChip: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    }
}

/// A card with a small title above what is in it.
private struct VibeTitledCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VibeCard {
            VStack(alignment: .leading, spacing: 14) {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                content
            }
        }
    }
}

// MARK: - Day

struct VibeDayDetailView: View {
    @ObservedObject var vibes: YapVibesModel
    let date: String

    var body: some View {
        let snapshot = vibes.snapshot
        Group {
            if let day = snapshot.days.first(where: { $0.date == date }) {
                ScrollView {
                    content(day, snapshot: snapshot)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 28)
                }
            } else {
                ContentUnavailableView(
                    "Nothing for This Day",
                    systemImage: "calendar",
                    description: Text("There are no Vibes for this day any more.")
                )
            }
        }
        .background(YapTheme.background)
        .navigationTitle(VibeFormat.dayLabel(date, in: snapshot))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("vibes_day_detail")
    }

    private func content(_ day: YapVibesDay, snapshot: YapVibesSnapshot) -> some View {
        let meetings = snapshot.meetings(onDay: day.date)
        return VStack(alignment: .leading, spacing: 20) {
            VStack(spacing: 14) {
                VibeDetailCover(
                    reference: day.artwork,
                    palette: day.displayPalette,
                    glyph: day.glyph,
                    localCoverFilename: day.localCoverFilename
                )
                VStack(spacing: 6) {
                    Text(day.title)
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                    if let caption = day.caption {
                        Text(caption)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                VibeMoodChips(mood: day.vibeMood, label: day.dominantMoodLabel, chillScore: day.chillScore)
            }
            .frame(maxWidth: .infinity)

            // The photos taken that day, the one on the cover among them.
            YapVisualMomentStrip(day: day.date, calendar: VibeFormat.calendar(for: snapshot))

            if let archetype = day.archetype {
                VibeTitledCard(title: archetype.title) {
                    if !archetype.summary.isEmpty {
                        Text(archetype.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !day.moods.isEmpty {
                VibeTitledCard(title: "Your Mood") {
                    VibeMoodBreakdown(shares: day.moods)
                }
                .accessibilityIdentifier("vibes_day_your_mood")
            }
            if !day.conversationMoods.isEmpty {
                VibeTitledCard(title: "In the Room") {
                    VibeMoodBreakdown(shares: day.conversationMoods)
                }
                .accessibilityIdentifier("vibes_day_room_mood")
            }
            if !day.topSounds.isEmpty {
                VibeTitledCard(title: "Sounds") {
                    VibeSoundPills(sounds: day.topSounds)
                }
            }

            VibeTitledCard(title: "Activity") {
                if day.speakingMinutes > 0 || day.listeningMinutes > 0 {
                    VibeTalkBalance(
                        speakingSeconds: day.speakingMinutes * 60,
                        listeningSeconds: day.listeningMinutes * 60
                    )
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 14) {
                    VibeStatTile(value: "\(day.turnCount)", title: "Turns")
                    VibeStatTile(value: "\(day.dictationCount)", title: "Dictations")
                    VibeStatTile(value: "\(day.wordCount)", title: "Words")
                    VibeStatTile(value: "\(day.meetingCount)", title: "Meetings")
                    VibeStatTile(value: "\(day.ambientCount)", title: "Ambient")
                    if day.lockedCount > 0 {
                        VibeStatTile(value: "\(day.lockedCount)", title: "Locked")
                    }
                }
            }

            if !meetings.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    VibeSectionHeader("Meetings & Moments")
                    VibeMeetingList(meetings: meetings)
                }
                .padding(.top, 6)
            }
        }
    }
}

// MARK: - Rhythm

/// "Your Rhythm": the week's heatmap at full size, how fast words come, and what the time
/// from starting a dictation to sending it is made of. With Privacy Lock on there is none of
/// it, also on a page that is already open.
struct VibeRhythmDetailView: View {
    @ObservedObject var vibes: YapVibesModel

    var body: some View {
        let insights = vibes.insights
        Group {
            if insights.isPrivacyLocked {
                ContentUnavailableView(
                    "Privacy Lock Is On",
                    systemImage: "lock.fill",
                    description: Text("Your rhythm and speeds are hidden while it is.")
                )
            } else {
                ScrollView {
                    content(insights)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 28)
                }
            }
        }
        .background(YapTheme.background)
        .navigationTitle("Your Rhythm")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("vibes_rhythm_detail")
    }

    private func content(_ insights: YapVibesInsights) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VibeTitledCard(title: "When Are You Sharpest?") {
                VibeRhythmSummary(result: insights.rhythm, rowHeight: 24, isInteractive: true)
                if let heatmap = insights.rhythm.heatmap {
                    Text("From \(VibeFormat.count(heatmap.sampleCount, "moment")) on \(VibeFormat.count(heatmap.dayCount, "day")): your pace, how regular an hour is, and what you marked in it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            VibeTitledCard(title: "Speed") {
                table(
                    header: ["", "7 Days", "30 Days"],
                    rows: [
                        ["Speaking", pace(insights.last7Days.speaking), pace(insights.last30Days.speaking)],
                        ["Typing", pace(insights.last7Days.typing), pace(insights.last30Days.typing)]
                    ]
                )
                Text("Words a minute, the middle of every stretch that was timed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            VibeTitledCard(title: "Start to Send") {
                if insights.startToSend.last30Days.sampleCount == 0 {
                    Text("Dictate a message with Yap Keyboard and send it. How long that took shows up here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    sendTable(insights.startToSend)
                    Text("From the moment you start a dictation to the moment it is sent. Nine in ten were at least as fast as “Slower Ones”.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("vibes_start_to_send")

            Text("Only times and counts are kept for this, on this iPhone. Never what you said or typed.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func sendTable(_ summary: YapDictationSendLatencySummary) -> some View {
        let columns = [summary.today, summary.last7Days, summary.last30Days]
        func row(_ title: String, _ value: (YapDictationSendLatencyStats) -> Double?) -> [String] {
            [title] + columns.map { value($0).map(VibeFormat.latency) ?? "–" }
        }
        return table(
            header: ["", "Today", "7 Days", "30 Days"],
            rows: [
                row("Typical", \.medianStartToSendSeconds),
                row("Slower Ones", \.p90StartToSendSeconds),
                row("Speaking", \.averageDeliverySeconds),
                row("Reading Over", \.averageReviewToSendSeconds),
                ["Sent As Is"] + columns.map {
                    $0.uneditedSendRate?.formatted(.percent.precision(.fractionLength(0))) ?? "–"
                },
                ["Sent"] + columns.map { "\($0.sampleCount)" }
            ]
        )
    }

    private func table(header: [String], rows: [[String]]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { index, title in
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                        .accessibilityHidden(true)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { index, value in
                        Text(value)
                            .font(index == 0 ? .subheadline : .subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(index == 0 ? .secondary : .primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                            .accessibilityLabel(index == 0 ? value : "\(row[0]), \(header[index]): \(value)")
                    }
                }
            }
        }
    }

    private func pace(_ pace: YapVibesPace?) -> String {
        pace.map { "\($0.wordsPerMinute)" } ?? "–"
    }
}
