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

/// The Vibes tab: today on its cover, the persona the Mac wrote, the last week or month as an
/// almanac, recent days as covers, and recent meetings and moments. It shows what this iPhone
/// heard on its own, and adds the paired Mac's Vibes and cover art when there is one.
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
    @ObservedObject private var tagger = YapShelfTaggerService.shared
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @EnvironmentObject private var library: YapEditorialLibraryModel

    @State private var path: [VibeRoute] = []
    @State private var window: VibeWindow = .week
    @State private var filter: YapVibesFilter = .all
    /// The part of the page a widget's link asked for, until it has been scrolled to.
    @State private var requestedAnchor: VibeAnchor?

    /// How many of each are on the tab itself; the rest are behind "See All".
    private static let carouselDays = 10
    private static let listedMeetings = 6

    private var snapshot: YapVibesSnapshot {
        vibes.snapshot
    }

    /// Today, also when nothing has been heard yet: the page opens on it either way.
    private var today: YapVibesDay {
        let calendar = VibeFormat.calendar(for: snapshot)
        let key = YapVibesDates.dayKey(for: Date(), calendar: calendar)
        return snapshot.days.first { $0.date == key }
            ?? YapVibesDay(date: key, title: YapVibesDates.dayTitle(for: Date(), calendar: calendar))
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
                    .yapFloatingBarClearance()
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
            .background(alignment: .top) {
                ZStack(alignment: .top) {
                    YapEditorialPalette.canvas
                    if !snapshot.isEmpty {
                        VibeDayCrown(day: today, height: 460)
                    }
                }
                .ignoresSafeArea()
            }
            .navigationTitle("Vibes")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    YapGlobalSearchButton().accessibilityIdentifier("global_search_button")
                }
            }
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
        let today = today
        return LazyVStack(alignment: .leading, spacing: 34) {
            VStack(alignment: .leading, spacing: 18) {
                VibeStatusPill(macName: snapshot.macName)
                hero(today)
            }
            .padding(.horizontal, YapEditorialPalette.margin)

            if let persona = snapshot.persona {
                VibePersonaCard(persona: persona)
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .id(VibeAnchor.persona)
            } else if !sync.isPaired {
                VibePairMacRow()
                    .padding(.horizontal, YapEditorialPalette.margin)
            }

            VibeAlmanac(snapshot: snapshot, window: $window)
                .padding(.horizontal, YapEditorialPalette.margin)
                .id(VibeAnchor.trends)

            circlingSection

            if !snapshot.days.isEmpty {
                daysSection
            }
            if !snapshot.meetings.isEmpty {
                meetingsSection
            }
            rhythmSection
                .padding(.horizontal, YapEditorialPalette.margin)
            footer
                .padding(.horizontal, YapEditorialPalette.margin)
        }
        .padding(.top, 4)
        .task(id: coveredDays) {
            library.showDayCovers(for: coveredDays)
        }
    }

    /// The days that wear a cover on this page.
    private var coveredDays: [YapVibesDay] {
        Array(snapshot.days.prefix(Self.carouselDays))
    }

    @ViewBuilder
    private func hero(_ today: YapVibesDay) -> some View {
        if snapshot.days.contains(where: { $0.date == today.date }) {
            NavigationLink(value: VibeRoute.day(today.date)) {
                VibeTodayHero(day: today, snapshot: snapshot)
            }
            .buttonStyle(VibeRowButtonStyle())
            .accessibilityIdentifier("vibes_today_hero")
        } else {
            VibeTodayHero(day: today, snapshot: snapshot)
                .accessibilityIdentifier("vibes_today_hero")
        }
    }

    /// The topics of more than one moment, meeting or note this week. Nothing at all when there are
    /// none, and nothing under Privacy Lock.
    @ViewBuilder
    private var circlingSection: some View {
        let topics = model.settings.privacyLockEnabled ? [] : tagger.shelf.circling(now: Date())
        if !topics.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                VibeSectionHeader("What You Kept Circling")
                VibeFlowLayout(spacing: 8, lineSpacing: 8) {
                    ForEach(topics) { item in
                        YapEditorialTag(title: "\(item.topic) · \(item.count)")
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(item.topic), \(item.count) times this week")
                    }
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vibes_circling")
        }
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
                        YapHairline()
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
                if snapshot.days.count > 2 {
                    seeAll(.allDays, identifier: "vibes_days_see_all")
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(coveredDays) { day in
                        NavigationLink(value: VibeRoute.day(day.date)) {
                            VibeDayCard(day: day, label: VibeFormat.dayLabel(day.date, in: snapshot))
                        }
                        .buttonStyle(VibeRowButtonStyle())
                        .accessibilityIdentifier("vibes_day_\(day.date)")
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, YapEditorialPalette.margin, for: .scrollContent)
            // The glow under a sleeve reaches past the row.
            .scrollClipDisabled()
        }
    }

    private var meetingsSection: some View {
        let shown = Array(
            YapVibesPresentation.listed(snapshot.meetings, filter: filter).prefix(Self.listedMeetings)
        )
        return VStack(alignment: .leading, spacing: 0) {
            VibeSectionHeader(title: "Meetings & Moments") {
                if snapshot.meetings.count > Self.listedMeetings {
                    seeAll(.allMeetings, identifier: "vibes_meetings_see_all")
                }
            }
            VibeFilterBar(filter: $filter, meetings: snapshot.meetings)
                .padding(.top, 4)
            if shown.isEmpty {
                VibeNothingListed(filter: filter)
            } else {
                VibeMomentRows(meetings: shown)
            }
        }
        .padding(.horizontal, YapEditorialPalette.margin)
        .vibeCovers(for: shown)
    }

    private func seeAll(_ route: VibeRoute, identifier: String) -> some View {
        NavigationLink(value: route) {
            Text("See All")
                .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.25))
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier(identifier)
    }

    /// What is missing from the page, and why. Nothing on most days.
    @ViewBuilder
    private var footer: some View {
        if snapshot.isPartial || model.settings.privacyLockEnabled {
            VStack(alignment: .leading, spacing: 10) {
                if snapshot.isPartial {
                    Text("\(snapshot.macName) is still reading recent meetings. Some moods and sounds will fill in shortly.")
                }
                if model.settings.privacyLockEnabled {
                    Label("Privacy Lock is on. Summaries, Ambient moments and your rhythm are hidden.", systemImage: "lock.fill")
                }
            }
            .font(.yap(13, relativeTo: .footnote))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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

// MARK: - Almanac

/// The last 7 or 30 days: the chill score and how it moved, every day as a stack of its
/// moods, speaking against listening, and the sounds heard most.
private struct VibeAlmanac: View {
    let snapshot: YapVibesSnapshot
    @Binding var window: VibeWindow

    @Environment(\.dynamicTypeSize) private var typeSize

    private var summary: YapVibesWindowSummary {
        window == .week ? snapshot.trends.last7Days : snapshot.trends.last30Days
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VibeSectionHeader(title: "Almanac") {
                Picker("Window", selection: $window) {
                    Text("7D").tag(VibeWindow.week)
                    Text("30D").tag(VibeWindow.month)
                }
                .pickerStyle(.segmented)
                .frame(width: 116)
                .accessibilityIdentifier("vibes_window_picker")
            }
            VibeCard {
                if summary.isEmpty, summary.chillScore == nil {
                    Text("Nothing in this window yet.")
                        .font(.yap(14, relativeTo: .subheadline))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 20) {
                        headline
                        VibeAlmanacBars(
                            points: Array(snapshot.trends.daily.suffix(window == .week ? 7 : 30)),
                            snapshot: snapshot, showsWeekdays: window == .week
                        )
                        if summary.speakingMinutes > 0 || summary.listeningMinutes > 0 {
                            VibeTalkBalance(
                                speakingSeconds: summary.speakingMinutes * 60,
                                listeningSeconds: summary.listeningMinutes * 60
                            )
                        }
                        if !summary.topSounds.isEmpty {
                            VibeSoundPills(sounds: summary.topSounds, limit: 6)
                        }
                        Text(countsLine)
                            .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                            .minimumScaleFactor(0.75)
                    }
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: window)
        .accessibilityIdentifier("vibes_overview_card")
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let archetype = summary.archetype {
                Text(archetype.title)
                    .font(.vibeSerif(21, relativeTo: .title3))
                    .foregroundStyle(YapEditorialPalette.ink)
            }
            if let score = summary.chillScore {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VibeChillFigure(score: score, change: summary.chillChange, since: "last week", size: 34)
                    Spacer(minLength: 8)
                    if let label = summary.dominantMoodLabel {
                        HStack(spacing: 6) {
                            VibeMoodDot(mood: summary.vibeMood, size: 7)
                            Text("Mostly \(label)")
                                .font(.yap(13, .medium, relativeTo: .footnote))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                Text("The chill score shows up once a few moods have been heard.")
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var countsLine: String {
        var parts: [String] = []
        if summary.dictationCount > 0 { parts.append(VibeFormat.count(summary.dictationCount, "dictation")) }
        if summary.meetingCount > 0 { parts.append(VibeFormat.count(summary.meetingCount, "meeting")) }
        if summary.ambientCount > 0 { parts.append(VibeFormat.count(summary.ambientCount, "moment")) }
        parts.append(VibeFormat.count(summary.activeDays, "active day"))
        return parts.joined(separator: " · ")
    }
}

/// One bar a day, stacked from the moods of that day, calm at the foot. A day with none is a
/// tick on the baseline.
private struct VibeAlmanacBars: View {
    let points: [YapVibesDailyPoint]
    let snapshot: YapVibesSnapshot
    let showsWeekdays: Bool

    @Environment(\.colorScheme) private var scheme

    private static let barHeight: CGFloat = 64

    private struct Bar {
        var date: String
        var score: Int?
        var shares: [YapVibesMoodShare]
    }

    private var bars: [Bar] {
        let days = Dictionary(snapshot.days.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
        return points.map { point in
            // A day Vibes has only the point of, still in the color of its one known mood.
            let day = days[point.date] ?? YapVibesDay(date: point.date, title: "", dominantMood: point.dominantMood)
            return Bar(date: point.date, score: point.chillScore, shares: YapVibesPresentation.moods(of: day))
        }
    }

    var body: some View {
        let bars = bars
        let gap: CGFloat = showsWeekdays ? 12 : 3
        VStack(alignment: .leading, spacing: 8) {
            // Drawn in one pass: thirty days of five moods are not a hundred and fifty views.
            Canvas { context, size in
                let width = max(1, (size.width - gap * CGFloat(max(0, bars.count - 1))) / CGFloat(max(1, bars.count)))
                for (index, bar) in bars.enumerated() {
                    let column = CGRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: size.height)
                    draw(bar, in: column, context: context)
                }
            }
            .frame(height: Self.barHeight)
            if showsWeekdays {
                HStack(spacing: gap) {
                    ForEach(bars, id: \.date) { bar in
                        Text(weekday(bar.date))
                            .frame(maxWidth: .infinity)
                    }
                }
                .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.25))
                .foregroundStyle(.secondary)
            } else if let first = bars.first, let last = bars.last {
                HStack {
                    Text(VibeFormat.dayLabel(first.date, in: snapshot))
                    Spacer()
                    Text(VibeFormat.dayLabel(last.date, in: snapshot))
                }
                .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.25))
                .foregroundStyle(.secondary)
            }
            YapMoodLegend(moods: bars.flatMap { $0.shares.compactMap(\.vibeMood) })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Moods by day")
        .accessibilityValue(spoken(bars))
    }

    private func draw(_ bar: Bar, in column: CGRect, context: GraphicsContext) {
        let bands = YapMoodRibbon.bands(shares: bar.shares)
        guard !bands.isEmpty else {
            let tick = CGRect(x: column.minX, y: column.maxY - 2, width: column.width, height: 2)
            context.fill(Path(roundedRect: tick, cornerRadius: 1), with: .color(YapEditorialPalette.hairline))
            return
        }
        var context = context
        context.clip(to: Path(roundedRect: column, cornerRadius: showsWeekdays ? 5 : 2, style: .continuous))
        for band in bands {
            guard let mood = band.mood else { continue }
            let rect = CGRect(
                x: column.minX, y: column.maxY - CGFloat(band.end) * column.height,
                width: column.width, height: CGFloat(band.end - band.start) * column.height
            )
            context.fill(Path(rect), with: .color(YapEditorialPalette.paperMood(mood, scheme)))
        }
    }

    private func weekday(_ key: String) -> String {
        let calendar = VibeFormat.calendar(for: snapshot)
        guard let date = YapVibesDates.date(fromDayKey: key, calendar: calendar) else { return "" }
        var style = Date.FormatStyle.dateTime.weekday(.narrow)
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// The same bars, said out loud.
    private func spoken(_ bars: [Bar]) -> String {
        let active = bars.filter { !$0.shares.isEmpty }
        guard !active.isEmpty else { return "No active days" }
        return active.map { bar in
            let score = bar.score.map { ", chill score \($0)" } ?? ""
            return "\(VibeFormat.dayLabel(bar.date, in: snapshot)): \(bar.shares[0].label)\(score)"
        }.joined(separator: ". ")
    }
}

// MARK: - Days

/// One day as an album: its cover, the day, and how it felt.
private struct VibeDayCard: View {
    let day: YapVibesDay
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VibeDaySleeve(day: day, style: .vibesCard)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.yap(15, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(1)
                VibeDayMoodLine(day: day)
                if let archetype = day.archetype {
                    Text(archetype.title)
                        .font(.vibeSerif(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: YapEditorialCoverSleeve.Style.vibesCard.side, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// "● Upbeat 73", or what there is to say about a day without a mood.
struct VibeDayMoodLine: View {
    let day: YapVibesDay

    var body: some View {
        HStack(spacing: 5) {
            if let mood = YapVibesPresentation.mood(day.dominantMoodLabel, chillScore: day.chillScore) {
                VibeMoodDot(mood: day.vibeMood, size: 7)
                Text(mood)
            } else {
                Text(YapVibesPresentation.counts(of: day))
            }
        }
        .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            day.dominantMoodLabel.map { label in day.chillScore.map { "\(label), chill score \($0)" } ?? label }
                ?? YapVibesPresentation.counts(of: day)
        )
    }
}

// MARK: - See All

struct VibeAllDaysView: View {
    @ObservedObject var vibes: YapVibesModel

    @EnvironmentObject private var library: YapEditorialLibraryModel

    var body: some View {
        let snapshot = vibes.snapshot
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(snapshot.days) { day in
                    NavigationLink(value: VibeRoute.day(day.date)) {
                        row(day, label: VibeFormat.dayLabel(day.date, in: snapshot))
                    }
                    .buttonStyle(VibeRowButtonStyle())
                    // Row by row: there are more days than covers are kept for.
                    .task(id: day) { library.showDayCovers(for: [day]) }
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 4)
        }
        .yapFloatingBarClearance()
        .yapEditorialCanvas()
        .navigationTitle("Recent Days")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ day: YapVibesDay, label: String) -> some View {
        HStack(spacing: 12) {
            VibeDaySleeve(day: day, style: .vibesRow)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.yap(15, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(YapEditorialPalette.ink)
                VibeDayMoodLine(day: day)
                if let archetype = day.archetype {
                    Text(archetype.title)
                        .font(.vibeSerif(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                .foregroundStyle(.quaternary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}
