import SwiftUI
import YapCore

/// Where the Vibes tab can go.
enum VibeRoute: Hashable {
    case day(String)
    case meeting(String)
    case allDays
    case allMeetings
    case pairMac
    case rhythm
}

/// The Vibes tab: the persona the Mac wrote, the last week or month at a glance, recent days
/// as covers, and recent meetings and moments. It shows what this iPhone heard on its own,
/// and adds the paired Mac's Vibes and cover art when there is one.
struct VibesTabView: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        VibesScreen(vibes: model.vibes)
    }
}

private enum VibeWindow: Hashable {
    case week
    case month
}

/// The parts of the Vibes tab a widget's link can ask for.
private enum VibeAnchor: Hashable {
    case persona
    case trends
}

private struct VibesScreen: View {
    @ObservedObject var vibes: YapVibesModel
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    @State private var path: [VibeRoute] = []
    @State private var window: VibeWindow = .week
    /// The part of the page a widget's link asked for, until it has been scrolled to.
    @State private var requestedAnchor: VibeAnchor?

    /// How many of each are on the tab itself; the rest are behind "See All".
    private static let carouselDays = 10
    private static let listedMeetings = 6

    private var snapshot: YapVibesSnapshot {
        vibes.snapshot
    }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { proxy in
                ScrollViewReader { scroller in
                    ScrollView {
                        if snapshot.isEmpty {
                            emptyState
                                .frame(minHeight: proxy.size.height)
                        } else {
                            content
                        }
                    }
                    .refreshable {
                        await refresh()
                    }
                    .onChange(of: requestedAnchor) { _, anchor in
                        guard let anchor else { return }
                        requestedAnchor = nil
                        withAnimation {
                            scroller.scrollTo(anchor, anchor: .top)
                        }
                    }
                }
            }
            .background(YapTheme.background)
            .navigationTitle("Vibes")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(for: VibeRoute.self) { route in
                destination(route)
            }
        }
        .onAppear {
            // A new day may have started since the page was last built.
            vibes.refresh()
        }
        // `yap://vibes`, with `?day=` or `?focus=`. Asked for again when this tab is first
        // drawn: a link that launched Yap got here before the tab did.
        .onChange(of: model.widgetDestination, initial: true) { _, destination in
            guard case .vibes(let day, let focus) = destination else { return }
            model.widgetDestination = nil
            open(day: day, focus: focus)
        }
    }

    /// Shows what a widget's link named: a day's own page, or the persona or the trends
    /// on this one. A day Vibes has nothing for opens the tab as it is.
    private func open(day: String?, focus: YapWidgetLink.VibesFocus?) {
        if let day, snapshot.days.contains(where: { $0.date == day }) {
            path = [.day(day)]
            return
        }
        path = []
        guard let focus, !snapshot.isEmpty else { return }
        // The persona is written by a paired Mac. Without one the page starts at the trends.
        requestedAnchor = focus == .persona && snapshot.persona != nil ? .persona : .trends
    }

    private func refresh() async {
        // SwiftUI cancels a refresh action when the page redraws under it, which a sync
        // does. The work runs in a task of its own, so the request is never cut short.
        let sync = sync
        await Task { await sync.refreshVibes() }.value
        vibes.refresh()
    }

    @ViewBuilder
    private func destination(_ route: VibeRoute) -> some View {
        switch route {
        case .day(let date):
            VibeDayDetailView(vibes: vibes, date: date)
        case .meeting(let id):
            MeetingDetailView(meetingID: id)
        case .allDays:
            VibeAllDaysView(vibes: vibes)
        case .allMeetings:
            VibeAllMeetingsView(vibes: vibes)
        case .pairMac:
            MacSyncView()
        case .rhythm:
            VibeRhythmDetailView(vibes: vibes)
        }
    }

    // MARK: - Content

    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 30) {
            if let persona = snapshot.persona {
                VibePersonaHero(persona: persona)
                    .padding(.horizontal, 20)
                    .id(VibeAnchor.persona)
            }

            VibeOverviewCard(trends: snapshot.trends, snapshot: snapshot, window: $window)
                .padding(.horizontal, 20)
                .id(VibeAnchor.trends)

            rhythmSection
                .padding(.horizontal, 20)

            if !snapshot.days.isEmpty {
                daysSection
            }
            if !snapshot.meetings.isEmpty {
                meetingsSection
            }
            sourceFooter
                .padding(.horizontal, 20)
        }
        .padding(.top, 8)
        .padding(.bottom, 28)
    }

    /// The week as a heatmap, and how fast words come. Under Privacy Lock one line says that
    /// they are hidden, and there is no page to open.
    private var rhythmSection: some View {
        let insights = vibes.insights
        return VStack(alignment: .leading, spacing: 14) {
            VibeSectionHeader(title: "Your Rhythm") {
                if !insights.isPrivacyLocked {
                    seeAll(.rhythm, identifier: "vibes_rhythm_see_all")
                }
            }
            VibeCard {
                VStack(alignment: .leading, spacing: 18) {
                    VibeRhythmSummary(result: insights.rhythm)
                    if !insights.isPrivacyLocked {
                        Divider()
                        VibeSpeedRow(speeds: window == .week ? insights.last7Days : insights.last30Days)
                    }
                }
            }
            .accessibilityIdentifier("vibes_rhythm_card")
        }
    }

    private var daysSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VibeSectionHeader(title: "Recent Days") {
                if snapshot.days.count > 3 {
                    seeAll(.allDays, identifier: "vibes_days_see_all")
                }
            }
            .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(snapshot.days.prefix(Self.carouselDays)) { day in
                        NavigationLink(value: VibeRoute.day(day.date)) {
                            VibeDayCard(day: day, label: VibeFormat.dayLabel(day.date, in: snapshot))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("vibes_day_\(day.date)")
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, 20, for: .scrollContent)
        }
    }

    private var meetingsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VibeSectionHeader(title: "Meetings & Moments") {
                if snapshot.meetings.count > Self.listedMeetings {
                    seeAll(.allMeetings, identifier: "vibes_meetings_see_all")
                }
            }
            VibeMeetingList(meetings: Array(snapshot.meetings.prefix(Self.listedMeetings)))
        }
        .padding(.horizontal, 20)
    }

    private func seeAll(_ route: VibeRoute, identifier: String) -> some View {
        NavigationLink(value: route) {
            Text("See All")
                .font(.subheadline)
        }
        .accessibilityIdentifier(identifier)
    }

    /// Where the page came from, in one quiet line.
    private var sourceFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            if snapshot.hasMacData {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(macLine(now: context.date))
                }
                if snapshot.isPartial {
                    Text("\(snapshot.macName) is still reading recent meetings. Some moods and sounds will fill in shortly.")
                }
            } else {
                Text("From this iPhone. Pair your Mac to add its Vibes and cover art.")
                if !sync.isPaired {
                    NavigationLink(value: VibeRoute.pairMac) {
                        Text("Pair Mac")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundStyle(YapTheme.textPrimary)
                    .accessibilityIdentifier("vibes_pair_mac")
                }
            }
            if model.settings.privacyLockEnabled {
                Label("Privacy Lock is on. Summaries, Ambient moments and your rhythm are hidden.", systemImage: "lock.fill")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func macLine(now: Date) -> String {
        var line = "From \(snapshot.macName) and this iPhone"
        if sync.isPaired {
            switch sync.activity {
            case .syncing:
                line += " · Syncing…"
            case .failed:
                line += " · Not reachable"
            case .idle:
                line += " · " + YapSyncStatusFormatter.syncedLabel(lastSyncedAt: sync.state.lastSyncedAt, now: now)
            }
        }
        return line
    }

    // MARK: - Empty

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Vibes Yet", systemImage: "sparkles")
        } description: {
            Text(sync.isPaired
                ? "The moods and sounds of your days show up here after a dictation, a meeting or some Ambient Listening. Pull down to check your Mac."
                : "The moods and sounds of your days show up here. Turn on Ambient Listening, or pair your Mac to bring its Vibes and cover art.")
        } actions: {
            if !model.isAmbientListening {
                Button("Turn On Ambient Listening") {
                    YapHaptics.light()
                    model.selectedTab = .ambient
                    model.toggleAmbientListening()
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("vibes_empty_ambient")
            }
            if !sync.isPaired {
                NavigationLink(value: VibeRoute.pairMac) {
                    Text("Pair Mac")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("vibes_empty_pair_mac")
            }
        }
        .accessibilityIdentifier("vibes_empty_state")
    }
}

// MARK: - Voice Persona

/// The persona the Mac wrote from the last weeks of talking, on the cover painted for it.
private struct VibePersonaHero: View {
    let persona: YapVibesPersona

    var body: some View {
        let palette = persona.displayPalette
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            YapArtworkView(reference: persona.artwork, palette: palette)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    // Darkens the lower half only, so the title reads on any cover.
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.42),
                            .init(color: .black.opacity(0.62), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Voice Persona")
                            .font(.caption.weight(.semibold))
                            .textCase(.uppercase)
                            .tracking(0.6)
                            .foregroundStyle(.white.opacity(0.78))
                        Text(persona.title)
                            .font(.title.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                        if let caption = persona.caption {
                            Text(caption)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(2)
                        }
                    }
                    .padding(20)
                }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
                .shadow(color: palette.dominant.color.opacity(0.32), radius: 22, y: 12)
                .frame(maxWidth: 460)
                .frame(maxWidth: .infinity)

            if !persona.summary.isEmpty {
                Text(persona.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vibes_persona_card")
    }
}

// MARK: - Overview

/// The last 7 or 30 days: the chill score and how it moved, the mood that led, how the days
/// went, speaking against listening, and the sounds heard most.
private struct VibeOverviewCard: View {
    let trends: YapVibesTrends
    let snapshot: YapVibesSnapshot
    @Binding var window: VibeWindow

    private var summary: YapVibesWindowSummary {
        window == .week ? trends.last7Days : trends.last30Days
    }

    private var points: [YapVibesDailyPoint] {
        Array(trends.daily.suffix(window == .week ? 7 : 30))
    }

    var body: some View {
        VibeCard {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text(window == .week ? "Last 7 Days" : "Last 30 Days")
                        .font(.headline)
                    Spacer(minLength: 12)
                    Picker("Window", selection: $window) {
                        Text("7D").tag(VibeWindow.week)
                        Text("30D").tag(VibeWindow.month)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 124)
                    .accessibilityIdentifier("vibes_window_picker")
                }

                if summary.isEmpty, summary.chillScore == nil {
                    Text("Nothing in this window yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    headline
                    if points.contains(where: { $0.chillScore != nil }) {
                        VibeDailyStrip(points: points, snapshot: snapshot, showsWeekdays: window == .week)
                    }
                    if summary.speakingMinutes > 0 || summary.listeningMinutes > 0 {
                        VibeTalkBalance(
                            speakingSeconds: summary.speakingMinutes * 60,
                            listeningSeconds: summary.listeningMinutes * 60
                        )
                    }
                    if !summary.topSounds.isEmpty {
                        VibeSoundPills(sounds: Array(summary.topSounds.prefix(6)))
                    }
                    Text(countsLine)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: window)
        .accessibilityIdentifier("vibes_overview_card")
    }

    private var headline: some View {
        HStack(alignment: .center, spacing: 18) {
            VibeChillRing(score: summary.chillScore, mood: summary.vibeMood)
                .frame(width: 96, height: 96)
            VStack(alignment: .leading, spacing: 8) {
                Text("Chill Score")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if summary.chillScore == nil {
                    Text("Shows up once a few moods have been heard.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let change = summary.chillChange {
                    VibeChangeBadge(change: change)
                }
                if let label = summary.dominantMoodLabel {
                    HStack(spacing: 6) {
                        VibeMoodDot(mood: summary.vibeMood)
                        Text("Mostly \(label)")
                            .font(.subheadline.weight(.medium))
                    }
                }
                if let archetype = summary.archetype {
                    Text(archetype.title)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var countsLine: String {
        var parts: [String] = []
        if summary.dictationCount > 0 { parts.append(VibeFormat.count(summary.dictationCount, "dictation")) }
        if summary.meetingCount > 0 { parts.append(VibeFormat.count(summary.meetingCount, "meeting")) }
        if summary.ambientCount > 0 { parts.append(VibeFormat.count(summary.ambientCount, "Ambient moment")) }
        parts.append(VibeFormat.count(summary.activeDays, "active day"))
        return parts.joined(separator: " · ")
    }
}

/// The chill score as a ring that fills with it, the number in the middle.
private struct VibeChillRing: View {
    let score: Int?
    let mood: YapVibeMood?

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color(uiColor: .quaternarySystemFill), lineWidth: 9)
            if let score {
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.02, Double(score) / 100)))
                    .stroke(
                        mood?.scaleColor ?? Color.primary,
                        style: StrokeStyle(lineWidth: 9, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }
            Text(score.map(String.init) ?? "–")
                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
        }
        .padding(4.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chill score")
        .accessibilityValue(score.map { "\($0) out of 100" } ?? "Not enough yet")
    }
}

/// How the chill score moved against the week before. More or less chill is neither good
/// nor bad, so the badge is not colored.
private struct VibeChangeBadge: View {
    let change: Int

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: change > 0 ? "arrow.up" : (change < 0 ? "arrow.down" : "equal"))
                .font(.caption2.weight(.bold))
            Text(change == 0 ? "No change" : "\(abs(change))")
                .font(.footnote.weight(.semibold).monospacedDigit())
            Text("vs. last week")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(change == 0
            ? "No change from last week"
            : "\(change > 0 ? "Up" : "Down") \(abs(change)) from last week")
    }
}

/// One bar a day: as tall as that day's chill score, in the color of its mood. A day with
/// nothing in it is a tick on the baseline.
private struct VibeDailyStrip: View {
    let points: [YapVibesDailyPoint]
    let snapshot: YapVibesSnapshot
    let showsWeekdays: Bool

    private static let barHeight: CGFloat = 56

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: showsWeekdays ? 10 : 2) {
                ForEach(points) { point in
                    VStack(spacing: 6) {
                        bar(point)
                        if showsWeekdays {
                            Text(weekday(point.date))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            if !showsWeekdays, let first = points.first, let last = points.last {
                HStack {
                    Text(VibeFormat.dayLabel(first.date, in: snapshot))
                    Spacer()
                    Text(VibeFormat.dayLabel(last.date, in: snapshot))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            VibeMoodLegend(moods: points.compactMap(\.vibeMood))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chill score by day")
        .accessibilityValue(spoken)
    }

    private func bar(_ point: YapVibesDailyPoint) -> some View {
        let radius: CGFloat = showsWeekdays ? 4 : 2
        return ZStack(alignment: .bottom) {
            Color.clear.frame(height: Self.barHeight)
            if let score = point.chillScore {
                UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius, style: .continuous)
                    .fill(point.vibeMood?.scaleColor ?? Color(uiColor: .tertiaryLabel))
                    .frame(height: max(6, Self.barHeight * CGFloat(score) / 100))
            } else {
                Capsule()
                    .fill(Color(uiColor: .quaternaryLabel))
                    .frame(height: 2)
            }
        }
        .frame(maxWidth: showsWeekdays ? 22 : .infinity)
    }

    private func weekday(_ key: String) -> String {
        let calendar = VibeFormat.calendar(for: snapshot)
        guard let date = YapVibesDates.date(fromDayKey: key, calendar: calendar) else { return "" }
        var style = Date.FormatStyle.dateTime.weekday(.narrow)
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// The same bars, said out loud.
    private var spoken: String {
        let active = points.filter { $0.chillScore != nil }
        guard !active.isEmpty else { return "No active days" }
        return active.map { point in
            let label = VibeFormat.dayLabel(point.date, in: snapshot)
            let mood = point.vibeMood.map { ", \($0.label)" } ?? ""
            return "\(label): \(point.chillScore ?? 0)\(mood)"
        }.joined(separator: ". ")
    }
}

// MARK: - Days

/// One day as an album: its cover, the day, and how it felt.
private struct VibeDayCard: View {
    let day: YapVibesDay
    let label: String

    private static let width: CGFloat = 158

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VibeCover(
                reference: day.artwork,
                palette: day.displayPalette,
                glyph: day.glyph,
                glyphSize: 44,
                cornerRadius: 14,
                localCoverFilename: day.localCoverFilename
            )
            .frame(width: Self.width, height: Self.width)
            .overlay(alignment: .topTrailing) {
                // The cover is a photo taken that day, not painted art.
                if day.localCoverFilename != nil {
                    YapRealPhotoBadge()
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                VibeDayMoodLine(day: day)
                if let archetype = day.archetype {
                    Text(archetype.title)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: Self.width, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// "● Upbeat · 73", or what there is to say about a day without a mood.
struct VibeDayMoodLine: View {
    let day: YapVibesDay

    var body: some View {
        HStack(spacing: 5) {
            if let label = day.dominantMoodLabel {
                VibeMoodDot(mood: day.vibeMood, size: 7)
                Text(day.chillScore.map { "\(label) · \($0)" } ?? label)
            } else if day.lockedCount > 0 {
                Text(VibeFormat.count(day.lockedCount, "locked moment"))
            } else if day.dictationCount > 0 {
                Text(VibeFormat.count(day.dictationCount, "dictation"))
            } else {
                Text(VibeFormat.count(day.turnCount, "turn"))
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var spoken: String {
        if let label = day.dominantMoodLabel {
            return day.chillScore.map { "\(label), chill score \($0)" } ?? label
        }
        if day.lockedCount > 0 { return VibeFormat.count(day.lockedCount, "locked moment") }
        if day.dictationCount > 0 { return VibeFormat.count(day.dictationCount, "dictation") }
        return VibeFormat.count(day.turnCount, "turn")
    }
}

// MARK: - Meetings

/// Meetings and moments as the rows of a grouped list. A locked moment is listed and cannot
/// be opened.
struct VibeMeetingList: View {
    let meetings: [YapVibesMeeting]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(meetings.enumerated()), id: \.element.id) { index, meeting in
                if meeting.isLocked {
                    VibeMeetingRow(meeting: meeting)
                        .accessibilityIdentifier("vibes_meeting_locked")
                } else {
                    NavigationLink(value: VibeRoute.meeting(meeting.id)) {
                        VibeMeetingRow(meeting: meeting)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("vibes_meeting_\(index)")
                }
                if index < meetings.count - 1 {
                    Divider()
                        .padding(.leading, 16 + 56 + 12)
                }
            }
        }
        .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

struct VibeMeetingRow: View {
    let meeting: YapVibesMeeting

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if meeting.isLocked {
                    VibeLockedTile(cornerRadius: 10)
                } else {
                    VibeCover(
                        reference: meeting.artwork,
                        palette: meeting.displayPalette,
                        glyph: meeting.glyph,
                        glyphSize: 20,
                        cornerRadius: 10
                    )
                }
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 4) {
                Text(meeting.title)
                    .font(.body)
                    .foregroundStyle(meeting.isLocked ? .secondary : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !meeting.isLocked {
                    details
                }
            }
            Spacer(minLength: 8)
            if meeting.isLocked {
                Image(systemName: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    /// The mood ribbon, and the sounds heard, under the title.
    @ViewBuilder
    private var details: some View {
        let segments = VibeMoodSegment.segments(for: meeting)
        if !segments.isEmpty || !meeting.sounds.isEmpty {
            HStack(spacing: 10) {
                if !segments.isEmpty {
                    VibeMoodRibbon(segments: segments, height: 5)
                        .frame(maxWidth: 120)
                }
                HStack(spacing: 6) {
                    ForEach(meeting.sounds.prefix(3)) { sound in
                        Image(systemName: VibeFormat.symbol(for: sound))
                            .symbolVariant(.none)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
    }

    private var subtitle: String {
        var parts = [VibeFormat.momentLabel(meeting)]
        if meeting.durationSeconds > 0 { parts.append(VibeFormat.duration(meeting.durationSeconds)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var spoken: String {
        var parts = [meeting.title, subtitle]
        if meeting.isLocked {
            parts.append("Kept private")
        } else {
            if let label = meeting.dominantMoodLabel { parts.append("Mostly \(label)") }
            if !meeting.sounds.isEmpty {
                parts.append("Sounds: " + meeting.sounds.prefix(3).map(\.label).joined(separator: ", "))
            }
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - See All

struct VibeAllDaysView: View {
    @ObservedObject var vibes: YapVibesModel

    var body: some View {
        let snapshot = vibes.snapshot
        List(snapshot.days) { day in
            NavigationLink(value: VibeRoute.day(day.date)) {
                HStack(spacing: 12) {
                    VibeCover(
                        reference: day.artwork,
                        palette: day.displayPalette,
                        glyph: day.glyph,
                        glyphSize: 20,
                        cornerRadius: 10,
                        localCoverFilename: day.localCoverFilename
                    )
                    .frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(VibeFormat.dayLabel(day.date, in: snapshot))
                        VibeDayMoodLine(day: day)
                        if let archetype = day.archetype {
                            Text(archetype.title)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .navigationTitle("Recent Days")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VibeAllMeetingsView: View {
    @ObservedObject var vibes: YapVibesModel

    var body: some View {
        ScrollView {
            VibeMeetingList(meetings: vibes.snapshot.meetings)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .background(YapTheme.background)
        .navigationTitle("Meetings & Moments")
        .navigationBarTitleDisplayMode(.inline)
    }
}
