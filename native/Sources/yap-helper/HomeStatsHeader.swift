import SwiftUI

// MARK: - Home stats style

/// How Home sums up the day above the Meetings and Recent Dictations lists.
/// A window preference, so it lives in UserDefaults (`@AppStorage`), not in the daemon's Config.
enum HomeStatsStyle: String, Codable, CaseIterable, Identifiable {
    case timeline
    case figures
    case cadence
    case sentence
    case waveform
    case heatmap
    case rhythm
    case telemetry
    case chapters
    case tokens

    static let storageKey = "yap.home.statsStyle"
    static let visibilityKey = "yap.home.statsVisible"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .timeline: return "Timeline"
        case .figures: return "Figures"
        case .cadence: return "Cadence"
        case .sentence: return "Sentence"
        case .waveform: return "Waveform"
        case .heatmap: return "Heatmap"
        case .rhythm: return "Rhythm"
        case .telemetry: return "Telemetry"
        case .chapters: return "Chapters"
        case .tokens: return "Tokens"
        }
    }

    var subtitle: String {
        switch self {
        case .timeline: return "Your day on one line, with meetings to open."
        case .figures: return "Four big numbers, ruled like a ledger."
        case .cadence: return "Words by the hour, meetings underneath."
        case .sentence: return "One quiet line. The most room for your lists."
        case .waveform: return "Your day as a voice trace. Meetings glow orange."
        case .heatmap: return "A row of tiles that warm up when you talk."
        case .rhythm: return "One smooth curve of when you spoke most."
        case .telemetry: return "How fast each recent take came back."
        case .chapters: return "Your day split into talks and meetings."
        case .tokens: return "Plain labels, no chart. Easy to read at a glance."
        }
    }
}

// MARK: - Shared data

/// Immutable inputs for the Home header. Rebuild only when the minute or source data changes.
struct HomeStatsData {
    struct Dictation: Identifiable {
        let id: String
        let minute: Double
        let words: Int
    }

    /// A fixed slice of the day, for the heatmap tiles.
    struct Slot: Identifiable {
        let index: Int
        let start: Double
        let minutes: Double
        var words = 0
        var dictations = 0
        var id: Int { index }
        var end: Double { start + minutes }
    }

    /// A stretch of the day: a burst of dictations close together, or a meeting.
    struct Chapter: Identifiable {
        enum Kind {
            case dictation(count: Int, words: Int)
            case meeting(Meeting)
        }

        let id: String
        let kind: Kind
        let start: Double
        let end: Double
    }

    struct Meeting: Identifiable {
        let id: String
        let title: String
        let startMinute: Double
        let durationMinutes: Double
        let seconds: Double
        let startLabel: String
        let durationLabel: String

        var endMinute: Double { startMinute + durationMinutes }
        var tooltip: String { "\(title) · \(startLabel) · \(durationLabel). Click to open." }
    }

    struct Hour: Identifiable {
        let hour: Int
        var words = 0
        var dictations = 0
        var meetingMinutes = 0.0
        var id: Int { hour }
    }

    var title = "Today"
    var dictationCount = 0
    var words = 0
    var averageMs: Int?
    var dictations: [Dictation] = []
    var meetings: [Meeting] = []
    var nowMinute = 0.0
    var startMinute = 0.0
    var endMinute = 180.0
    var hours: [Hour] = []
    /// Speech-to-text times of the latest dictations with a timing, oldest first.
    var recentLatencies: [Double] = []

    var span: Double { max(60, endMinute - startMinute) }
    var fastestMs: Int? { recentLatencies.min().map { Int($0.rounded()) } }
    var recentAverageMs: Double? {
        recentLatencies.isEmpty ? nil : recentLatencies.reduce(0, +) / Double(recentLatencies.count)
    }
    var meetingSeconds: Double { meetings.reduce(0) { $0 + $1.seconds } }
    var maxDictationWords: Int { dictations.map(\.words).max() ?? 1 }
    var maxHourWords: Int { hours.map(\.words).max() ?? 0 }
    var peakHour: Int? { hours.filter { $0.words > 0 }.max { $0.words < $1.words }?.hour }
    var currentHour: Int { Int(nowMinute / 60) }
    var titleLowercased: String { title == "Today" ? "today" : "recently" }

    /// Where a minute of the day sits along the axis, from 0 to 1.
    func ratio(_ minute: Double) -> CGFloat {
        CGFloat(min(1, max(0, (minute - startMinute) / span)))
    }

    init(stats: DictationStats, days: [HistoryDay], sessions: [MeetingSessionRecord],
         now: Date = Date(), calendar: Calendar = .current) {
        title = stats.title
        dictationCount = stats.dictations
        words = stats.words
        averageMs = stats.averageMs

        let dayStart = calendar.startOfDay(for: now)
        nowMinute = now.timeIntervalSince(dayStart) / 60

        // `historyDays` already carries parsed dates, so nothing is re-parsed on redraw.
        let todayItems = days.first { $0.title == "Today" }?.items ?? []
        dictations = todayItems.compactMap { item in
            guard let date = item.date, calendar.isDate(date, inSameDayAs: now) else { return nil }
            return Dictation(
                id: item.id,
                minute: date.timeIntervalSince(dayStart) / 60,
                words: item.wordCount)
        }
        .sorted { $0.minute < $1.minute }

        // Items are newest first; keep the latest timings and draw them oldest to newest.
        let latest = days.lazy.flatMap(\.items).prefix(Self.latencyWindow).compactMap(\.entry.transcribeMs)
        recentLatencies = Array(latest).reversed()

        meetings = sessions.formalMeetings.compactMap { session in
            guard let date = session.createdDate, calendar.isDate(date, inSameDayAs: now) else { return nil }
            let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return Meeting(
                id: session.id,
                title: title.isEmpty ? "Untitled meeting" : title,
                startMinute: date.timeIntervalSince(dayStart) / 60,
                durationMinutes: max(1, session.durationSeconds / 60),
                seconds: session.durationSeconds,
                startLabel: date.formatted(date: .omitted, time: .shortened),
                durationLabel: Self.duration(session.durationSeconds))
        }
        .sorted { $0.startMinute < $1.startMinute }

        // Clean hour boundaries, at least three hours wide, always reaching now.
        let starts = dictations.map(\.minute) + meetings.map(\.startMinute)
        let ends = dictations.map(\.minute) + meetings.map(\.endMinute)
        let rawMin = starts.min() ?? max(0, nowMinute - 180)
        let rawMax = max(ends.max() ?? nowMinute, nowMinute)
        startMinute = max(0, floor((rawMin - 20) / 60) * 60)
        endMinute = min(1440, max(startMinute + 180, ceil((rawMax + 20) / 60) * 60))

        let firstHour = Int(startMinute / 60)
        let lastHour = max(firstHour, Int(ceil(endMinute / 60)) - 1)
        var buckets = (firstHour...lastHour).map { Hour(hour: $0) }
        for d in dictations {
            let i = Int(d.minute / 60) - firstHour
            guard buckets.indices.contains(i) else { continue }
            buckets[i].words += d.words
            buckets[i].dictations += 1
        }
        for m in meetings {
            var cursor = m.startMinute
            while cursor < m.endMinute {
                let h = Int(cursor / 60)
                let next = min(m.endMinute, Double(h + 1) * 60)
                if buckets.indices.contains(h - firstHour) {
                    buckets[h - firstHour].meetingMinutes += next - cursor
                }
                cursor = next
            }
        }
        hours = buckets
    }

    static let latencyWindow = 24

    /// How much was said around a minute: each take's words, spread over a few minutes either side.
    func density(at minute: Double, sigma: Double) -> Double {
        dictations.reduce(0) { total, d in
            let z = (minute - d.minute) / sigma
            return abs(z) > 4 ? total : total + Double(d.words) * exp(-0.5 * z * z)
        }
    }

    /// The axis cut into equal slots, as few as keeps them under `maxCount`.
    func slots(maxCount: Int = 36) -> [Slot] {
        let size = [15.0, 20, 30, 60, 120].first { span / $0 <= Double(maxCount) } ?? 120
        let count = Int((span / size).rounded(.up))
        var result = (0..<count).map { Slot(index: $0, start: startMinute + Double($0) * size, minutes: size) }
        for d in dictations {
            let i = Int((d.minute - startMinute) / size)
            guard result.indices.contains(i) else { continue }
            result[i].words += d.words
            result[i].dictations += 1
        }
        return result
    }

    /// Dictations within 30 minutes of each other form one chapter, broken by any meeting in between.
    /// Takes dictated during a meeting belong to that meeting.
    var chapters: [Chapter] {
        var result: [Chapter] = []
        var group: [Dictation] = []
        func close() {
            guard let first = group.first, let last = group.last else { return }
            result.append(Chapter(
                id: "d-\(first.id)",
                kind: .dictation(count: group.count, words: group.reduce(0) { $0 + $1.words }),
                start: first.minute - 2, end: max(last.minute + 3, first.minute + 6)))
            group = []
        }
        for d in dictations where !meetings.contains(where: { d.minute >= $0.startMinute && d.minute <= $0.endMinute }) {
            if let last = group.last,
                d.minute - last.minute > 30 || meetings.contains(where: { $0.startMinute > last.minute && $0.startMinute < d.minute }) {
                close()
            }
            group.append(d)
        }
        close()
        result += meetings.map { Chapter(id: "m-\($0.id)", kind: .meeting($0), start: $0.startMinute, end: $0.endMinute) }
        return result.sorted { $0.start < $1.start }
    }

    static func clockLabel(_ minute: Double) -> String {
        let total = Int(minute.rounded())
        let m = total % 60
        let label = hourLabel(total / 60)
        guard m != 0 else { return label }
        return "\(label.dropLast()):\(m < 10 ? "0" : "")\(m)\(label.suffix(1))"
    }

    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }

    static func hourLabel(_ hour24: Int) -> String {
        let h = ((hour24 % 24) + 24) % 24
        if h == 0 { return "12a" }
        if h < 12 { return "\(h)a" }
        if h == 12 { return "12p" }
        return "\(h - 12)p"
    }

    var accessibilitySummary: String {
        var parts = ["\(words) words in \(dictationCount) dictations \(titleLowercased)"]
        if let ms = averageMs { parts.append("\(ms) milliseconds on average") }
        if !meetings.isEmpty {
            parts.append("\(meetings.count) \(meetings.count == 1 ? "meeting" : "meetings"), \(Self.duration(meetingSeconds))")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Header

/// Today's summary on Home. Sits flush on the window, with no card around it.
struct HomeStatsHeader: View {
    @ObservedObject var store: AppStore
    let style: HomeStatsStyle
    var isActiveTab: Bool = true
    let onSelectMeeting: (String) -> Void

    @State private var prepared: HomeStatsData?
    @State private var minuteBucket: Int = Int(Date().timeIntervalSince1970 / 60)
    @State private var refreshNonce = 0
    @State private var activity = TabActivityState()

    var body: some View {
        let now = Date(timeIntervalSince1970: TimeInterval(minuteBucket * 60))
        let key = "\(minuteBucket)|\(store.historyRevision)|\(store.timelineRevision)|\(refreshNonce)"
        let data = prepared ?? HomeStatsData(stats: store.stats, days: [], sessions: [], now: now)
        Group {
            switch style {
            case .timeline: StatsTimeline(data: data, onSelectMeeting: onSelectMeeting)
            case .figures: StatsFigures(data: data, onSelectMeeting: onSelectMeeting)
            case .cadence: StatsCadence(data: data, onSelectMeeting: onSelectMeeting)
            case .sentence: StatsSentence(data: data, onSelectMeeting: onSelectMeeting)
            case .waveform: StatsWaveform(data: data, onSelectMeeting: onSelectMeeting)
            case .heatmap: StatsHeatmap(data: data, onSelectMeeting: onSelectMeeting)
            case .rhythm: StatsRhythm(data: data, onSelectMeeting: onSelectMeeting)
            case .telemetry: StatsTelemetry(data: data, onSelectMeeting: onSelectMeeting)
            case .chapters: StatsChapters(data: data, onSelectMeeting: onSelectMeeting)
            case .tokens: StatsTokens(data: data, onSelectMeeting: onSelectMeeting)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(data.accessibilitySummary)
        .background {
            HomeStatsMinuteTicker(
                minuteBucket: $minuteBucket,
                activity: activity,
                onActivateDirty: { refreshNonce &+= 1 }
            )
        }
        .task(id: key) {
            guard activity.isActive else {
                activity.isDirty = true
                return
            }
            activity.isDirty = false
            let stats = store.stats, days = store.historyDays, sessions = store.meetingSessions
            let sampleDate = Date()
            let snapshot = await PageLoading.run {
                HomeStatsData(stats: stats, days: days, sessions: sessions, now: sampleDate)
            }
            if !Task.isCancelled { prepared = snapshot }
        }
    }
}

/// Zero-size minute ticker mounted only while Home is active and on screen (0% idle wakeups when
/// hidden or occluded) so `HomeStatsHeader` keeps its structural identity across tab switches.
private struct HomeStatsMinuteTicker: View {
    @Binding var minuteBucket: Int
    let activity: TabActivityState
    let onActivateDirty: () -> Void

    var body: some View {
        TabVisibilityReader { isActiveTab, windowOnScreen in
            Group {
                if isActiveTab && windowOnScreen {
                    TimelineView(.everyMinute) { context in
                        let bucket = Int(context.date.timeIntervalSince1970 / 60)
                        Color.clear
                            .frame(width: 0, height: 0)
                            .onChange(of: bucket) { _, next in
                                if minuteBucket != next { minuteBucket = next }
                            }
                    }
                } else {
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                activity.isActive = isActiveTab
            }
            .onChange(of: isActiveTab) { _, active in
                activity.isActive = active
                guard active else { return }
                let nowBucket = Int(Date().timeIntervalSince1970 / 60)
                if minuteBucket != nowBucket {
                    minuteBucket = nowBucket
                } else if activity.isDirty {
                    onActivateDirty()
                }
            }
        }
    }
}

/// Compact inline popover for switching between all 10 `HomeStatsStyle` layouts and toggling header visibility.
/// Bound to `@AppStorage` and mirrored into `AppStore` so Settings and Home stay instantly in sync.
struct HomeStatsLayoutSwitcherPopover: View {
    @ObservedObject var store: AppStore
    @AppStorage(HomeStatsStyle.storageKey) private var storedStyleRaw: String = HomeStatsStyle.timeline.rawValue
    @AppStorage(HomeStatsStyle.visibilityKey) private var storedVisible: Bool = true
    var onDismiss: () -> Void = {}

    @Environment(\.colorScheme) private var scheme
    @State private var hoveredStyle: HomeStatsStyle? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Home header")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { store.showsHomeStats },
                    set: { shown in
                        storedVisible = shown
                        store.setShowsHomeStats(shown)
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help("Show or hide the Home stats header")
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)

            Rectangle()
                .fill(Surface.faintHairline(scheme))
                .frame(height: 0.5)

            VStack(spacing: 1.5) {
                ForEach(HomeStatsStyle.allCases) { style in
                    let selected = store.homeStatsStyle == style
                    let hovered = hoveredStyle == style
                    Button {
                        storedStyleRaw = style.rawValue
                        if !store.showsHomeStats {
                            storedVisible = true
                            store.setShowsHomeStats(true)
                        }
                        store.setHomeStatsStyle(style)
                        onDismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                                .frame(width: 12)
                                .opacity(selected ? 1 : 0)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(style.title)
                                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                Text(style.subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(
                                    selected
                                        ? Palette.accent.opacity(scheme == .dark ? 0.14 : 0.10)
                                        : (hovered ? Color.primary.opacity(scheme == .dark ? 0.07 : 0.05) : .clear)
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveredStyle = $0 ? style : (hoveredStyle == style ? nil : hoveredStyle) }
                }
            }
            .opacity(store.showsHomeStats ? 1.0 : 0.55)
        }
        .padding(10)
        .frame(width: 248)
        .background(VibePalette.popoverSurface(scheme))
    }
}

// MARK: - 1. Timeline

private struct StatsTimeline: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                StatsHeadline(value: data.words.formatted(), caption: "\(data.words == 1 ? "word" : "words") \(data.titleLowercased)")
                Spacer(minLength: 16)
                ViewThatFits(in: .horizontal) {
                    StatsInlineFigures(data: data, showsMeetings: true)
                    StatsInlineFigures(data: data, showsMeetings: false)
                }
            }
            StatsDayTrack(data: data, onSelectMeeting: onSelectMeeting)
                .frame(height: data.meetings.isEmpty ? 34 : 52)
        }
    }
}

/// The day as a ruled line: hour marks, a tick for each dictation (taller for longer ones),
/// meetings as pills you can open, and the orange caret at the current minute.
private struct StatsDayTrack: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hoveredMeeting: String?

    private let inset: CGFloat = 4
    private let labelHeight: CGFloat = 11
    private let baseY: CGFloat = 32
    private let pillHeight: CGFloat = 15

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - inset * 2)
            let x: (Double) -> CGFloat = { inset + data.ratio($0) * width }
            let ink = Palette.ink(scheme)
            let nowX = x(data.nowMinute)
            let firstHour = Int(ceil(data.startMinute / 60))
            let lastHour = Int(floor(data.endMinute / 60))
            let step = (lastHour - firstHour) > 8 ? 2 : 1
            let maxWords = Double(max(1, data.maxDictationWords))

            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    // Hour rules.
                    for hour in stride(from: firstHour, through: lastHour, by: 1) {
                        let hx = x(Double(hour * 60)).rounded() + 0.25
                        var rule = Path()
                        rule.move(to: CGPoint(x: hx, y: labelHeight + 4))
                        rule.addLine(to: CGPoint(x: hx, y: baseY))
                        ctx.stroke(rule, with: .color(ink.opacity(scheme == .dark ? 0.07 : 0.06)), lineWidth: 0.5)
                    }
                    // The baseline: solid through now, dotted for what's left of the day.
                    var past = Path()
                    past.move(to: CGPoint(x: inset, y: baseY))
                    past.addLine(to: CGPoint(x: nowX, y: baseY))
                    ctx.stroke(past, with: .color(ink.opacity(scheme == .dark ? 0.22 : 0.2)), lineWidth: 1)
                    var future = Path()
                    future.move(to: CGPoint(x: nowX, y: baseY))
                    future.addLine(to: CGPoint(x: size.width - inset, y: baseY))
                    ctx.stroke(
                        future, with: .color(ink.opacity(scheme == .dark ? 0.14 : 0.12)),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))
                    // Dictations, in ink: the words are the ink, the caret is the orange.
                    for d in data.dictations {
                        let h = 5 + 13 * CGFloat((Double(d.words) / maxWords).squareRoot())
                        let rect = CGRect(x: x(d.minute) - 1, y: baseY - 2 - h, width: 2, height: h)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(ink.opacity(scheme == .dark ? 0.62 : 0.55)))
                    }
                }

                ForEach(Array(stride(from: firstHour, through: lastHour, by: step)), id: \.self) { hour in
                    let hx = x(Double(hour * 60))
                    if hx > 12, hx < geo.size.width - 12, abs(hx - nowX) > 14 {
                        Text(HomeStatsData.hourLabel(hour))
                            .font(.system(size: 9, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .position(x: hx, y: labelHeight / 2)
                    }
                }

                ForEach(data.meetings) { meeting in
                    let start = x(meeting.startMinute)
                    let w = max(8, min(x(meeting.endMinute), geo.size.width - inset) - start)
                    StatsMeetingPill(meeting: meeting, width: w, height: pillHeight, showsTitle: w >= 54) {
                        onSelectMeeting(meeting.id)
                    } onHover: { inside in
                        hoveredMeeting = inside ? meeting.id : (hoveredMeeting == meeting.id ? nil : hoveredMeeting)
                    }
                    .position(x: min(geo.size.width - inset - w / 2, start + w / 2), y: baseY + 5 + pillHeight / 2)
                }

                StatsCaret(width: 2, height: baseY - labelHeight + 1)
                    .position(x: nowX, y: (labelHeight + baseY + 1) / 2 + 0.5)

                if let id = hoveredMeeting, let meeting = data.meetings.first(where: { $0.id == id }) {
                    let mid = x((meeting.startMinute + meeting.endMinute) / 2)
                    StatsCallout(text: "\(meeting.title) · \(meeting.startLabel) · \(meeting.durationLabel)")
                        .fixedSize()
                        .frame(width: min(260, geo.size.width))
                        .position(x: min(max(mid, 130), geo.size.width - 130), y: baseY - 13)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: hoveredMeeting)
        }
    }
}

// MARK: - 2. Figures

private struct StatsFigures: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 0) {
                StatsFigure(label: "Words", value: data.words.formatted(), detail: data.title, leading: 0)
                rule
                StatsFigure(
                    label: "Dictations", value: data.dictationCount.formatted(),
                    detail: data.dictationCount > 0 ? "~\(data.words / max(1, data.dictationCount)) words each" : "None yet")
                rule
                StatsFigure(
                    label: "Avg speed", value: data.averageMs.map { "\($0)" } ?? "–",
                    unit: data.averageMs == nil ? nil : "ms", detail: "Speech to text", accent: true)
                rule
                StatsFigure(
                    label: "Meetings",
                    value: data.meetings.isEmpty ? "0" : HomeStatsData.duration(data.meetingSeconds),
                    detail: data.meetings.isEmpty ? "None today" : "\(data.meetings.count) today")
            }
            StatsActivityStrip(data: data, onSelectMeeting: onSelectMeeting)
                .frame(height: 14)
        }
    }

    private var rule: some View {
        Rectangle()
            .fill(Surface.hairline(scheme))
            .frame(width: 0.5, height: 50)
    }
}

private struct StatsFigure: View {
    let label: String
    let value: String
    var unit: String? = nil
    let detail: String
    var accent = false
    var leading: CGFloat = 14
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            StatsEyebrow(text: label)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Group {
                    if accent {
                        Text(value).foregroundStyle(Palette.accent)
                    } else {
                        Text(value).foregroundStyle(Surface.display(scheme))
                    }
                }
                .font(.system(size: 25, weight: .semibold).monospacedDigit())
                .tracking(-0.6)
                if let unit {
                    Text(unit)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.leading, leading)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A hairline version of the day: start and end hours, ink ticks, orange meeting dashes, and now.
private struct StatsActivityStrip: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            hourLabel(Int(data.startMinute / 60))
            GeometryReader { geo in
                let w = geo.size.width
                let mid = geo.size.height / 2
                let ink = Palette.ink(scheme)
                let nowX = data.ratio(data.nowMinute) * w
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: mid))
                        line.addLine(to: CGPoint(x: size.width, y: mid))
                        ctx.stroke(line, with: .color(ink.opacity(scheme == .dark ? 0.14 : 0.12)), lineWidth: 0.5)
                        for d in data.dictations {
                            let rect = CGRect(x: data.ratio(d.minute) * size.width - 0.75, y: mid - 3.5, width: 1.5, height: 7)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(ink.opacity(scheme == .dark ? 0.6 : 0.5)))
                        }
                    }
                    ForEach(data.meetings) { meeting in
                        let start = data.ratio(meeting.startMinute) * w
                        let mw = max(6, data.ratio(meeting.endMinute) * w - start)
                        Button { onSelectMeeting(meeting.id) } label: {
                            Capsule().fill(Palette.accent.opacity(0.85))
                                .frame(width: mw, height: 3)
                                .frame(height: geo.size.height)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(meeting.tooltip)
                        .position(x: min(w - mw / 2, start + mw / 2), y: mid)
                    }
                    StatsCaret(width: 1.5, height: 11, blinks: false)
                        .position(x: nowX, y: mid)
                }
            }
            hourLabel(Int(ceil(data.endMinute / 60)))
        }
    }

    private func hourLabel(_ hour: Int) -> some View {
        Text(HomeStatsData.hourLabel(hour))
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .foregroundStyle(.tertiary)
            .fixedSize()
    }
}

// MARK: - 3. Cadence

private struct StatsCadence: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 22) {
            VStack(alignment: .leading, spacing: 0) {
                StatsEyebrow(text: data.title)
                Text(data.words.formatted())
                    .font(.system(size: 30, weight: .bold).monospacedDigit())
                    .tracking(-0.9)
                    .foregroundStyle(DisplayStyle())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.top, 2)
                Text(data.words == 1 ? "word" : "words")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                HStack(spacing: 10) {
                    StatsInlineFigure(value: data.dictationCount.formatted(), label: data.dictationCount == 1 ? "dictation" : "dictations")
                    if let ms = data.averageMs {
                        StatsInlineFigure(value: "\(ms) ms", label: "avg", accent: true)
                    }
                }
            }
            .frame(width: 140, alignment: .leading)

            StatsHourBars(data: data, onSelectMeeting: onSelectMeeting)
        }
        .frame(height: 84)
    }
}

private struct StatsHourBars: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    private let barsHeight: CGFloat = 52
    private let laneHeight: CGFloat = 10

    var body: some View {
        GeometryReader { geo in
            let count = max(1, data.hours.count)
            let slot = geo.size.width / CGFloat(count)
            let labelEvery = slot >= 22 ? 1 : 2
            VStack(spacing: 4) {
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(data.hours) { hour in
                        StatsHourBar(
                            hour: hour, maxWords: data.maxHourWords, slot: slot, height: barsHeight,
                            isPeak: hour.hour == data.peakHour, isNow: hour.hour == data.currentHour)
                    }
                }
                .frame(height: barsHeight)

                meetingLane(width: geo.size.width)
                    .frame(height: laneHeight)

                HStack(spacing: 0) {
                    ForEach(Array(data.hours.enumerated()), id: \.element.id) { index, hour in
                        Text(index % labelEvery == 0 ? HomeStatsData.hourLabel(hour.hour) : "")
                            .font(.system(size: 9, weight: .medium).monospacedDigit())
                            .foregroundStyle(hour.hour == data.currentHour ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.tertiary))
                            .fixedSize()
                            .frame(width: slot)
                    }
                }
            }
        }
    }

    /// Meetings on the same clock as the bars, so a two-hour call spans two bars.
    private func meetingLane(width: CGFloat) -> some View {
        let ink = Palette.ink(scheme)
        // The bars are centred in hour slots, so the lane maps whole hours, not padded minutes.
        let first = Double((data.hours.first?.hour ?? 0) * 60)
        let span = Double(max(1, data.hours.count) * 60)
        let x: (Double) -> CGFloat = { CGFloat(min(1, max(0, ($0 - first) / span))) * width }
        return ZStack(alignment: .leading) {
            Rectangle()
                .fill(ink.opacity(scheme == .dark ? 0.1 : 0.08))
                .frame(height: 0.5)
            ForEach(data.meetings) { meeting in
                let start = x(meeting.startMinute)
                let w = max(6, x(meeting.endMinute) - start)
                StatsMeetingPill(meeting: meeting, width: w, height: 6, showsTitle: false, solid: true) {
                    onSelectMeeting(meeting.id)
                }
                .position(x: min(width - w / 2, start + w / 2), y: laneHeight / 2)
            }
        }
        .frame(width: width, height: laneHeight)
    }
}

private struct StatsHourBar: View {
    let hour: HomeStatsData.Hour
    let maxWords: Int
    let slot: CGFloat
    let height: CGFloat
    let isPeak: Bool
    let isNow: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let ink = Palette.ink(scheme)
        let barWidth = min(18, max(4, slot * 0.52))
        let fraction = maxWords > 0 ? (Double(hour.words) / Double(maxWords)).squareRoot() : 0
        let barHeight = hour.words > 0 ? max(4, (height - 4) * CGFloat(fraction)) : 2
        let base = scheme == .dark ? 0.24 : 0.17
        let fill: Color = isPeak
            ? Palette.accent.opacity(hovering ? 1 : 0.9)
            : ink.opacity((isNow ? base + 0.2 : base) + (hovering ? 0.14 : 0))

        ZStack(alignment: .bottom) {
            UnevenRoundedRectangle(
                topLeadingRadius: min(3, barWidth / 2), bottomLeadingRadius: 1,
                bottomTrailingRadius: 1, topTrailingRadius: min(3, barWidth / 2), style: .continuous)
                .fill(fill)
                .frame(width: barWidth, height: barHeight)
        }
        .frame(width: slot, height: height, alignment: .bottom)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(tooltip)
    }

    private var tooltip: String {
        var parts = ["\(HomeStatsData.hourLabel(hour.hour))–\(HomeStatsData.hourLabel(hour.hour + 1))"]
        parts.append(hour.words == 0 ? "No dictations" : "\(hour.words.formatted()) words in \(hour.dictations) \(hour.dictations == 1 ? "dictation" : "dictations")")
        if hour.meetingMinutes > 0 { parts.append("\(Int(hour.meetingMinutes.rounded()))m in meetings") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 4. Sentence

private struct StatsSentence: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        HStack(spacing: 14) {
            ViewThatFits(in: .horizontal) {
                line(long: true)
                line(long: false)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                pills(limit: 3)
                pills(limit: 2)
                pills(limit: 1)
                pills(limit: 0)
            }
        }
        .frame(height: 28)
    }

    private func line(long: Bool) -> some View {
        HStack(spacing: 2) {
            sentence(long: long)
                .font(.system(size: 13.5))
                .lineLimit(1)
                .fixedSize()
            StatsCaret(width: 2, height: 16)
                .offset(y: 0.5)
        }
    }

    private func sentence(long: Bool) -> Text {
        func figure(_ s: String) -> Text { Text(s).fontWeight(.semibold).foregroundStyle(.primary) }
        func muted(_ s: String) -> Text { Text(s).foregroundStyle(.secondary) }
        func accent(_ s: String) -> Text { Text(s).fontWeight(.semibold).foregroundStyle(Palette.accent) }

        guard data.dictationCount > 0 else {
            return muted(data.meetings.isEmpty ? "Nothing yet \(data.titleLowercased). Your first words land here" : "No dictations yet \(data.titleLowercased)")
        }
        let words = figure("\(data.words.formatted()) \(data.words == 1 ? "word" : "words")")
        let takes = figure("\(data.dictationCount) \(data.dictationCount == 1 ? "dictation" : "dictations")")
        if long {
            if let ms = data.averageMs {
                return Text("\(words)\(muted(" across "))\(takes)\(muted(" \(data.titleLowercased), each ready in "))\(accent("\(ms) ms"))")
            }
            return Text("\(words)\(muted(" across "))\(takes)\(muted(" \(data.titleLowercased)"))")
        }
        if let ms = data.averageMs {
            return Text("\(words)\(muted("  ·  "))\(takes)\(muted("  ·  "))\(accent("\(ms) ms"))")
        }
        return Text("\(words)\(muted("  ·  "))\(takes)")
    }

    private func pills(limit: Int) -> some View {
        StatsMeetingChips(meetings: data.meetings, limit: limit, onSelectMeeting: onSelectMeeting)
    }
}

// MARK: - 5. Waveform

private struct StatsWaveform: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                StatsReadout(data: data, showsMeetings: true)
                StatsReadout(data: data, showsMeetings: false)
            }
            VStack(spacing: 4) {
                StatsWaveStrip(data: data, onSelectMeeting: onSelectMeeting)
                    .frame(height: 40)
                StatsHourAxis(data: data)
            }
        }
    }
}

/// Label-and-value pairs on one line, split by hairlines, like the readout on an instrument.
private struct StatsReadout: View {
    let data: HomeStatsData
    let showsMeetings: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 14) {
            metric(data.title, data.words.formatted(), unit: data.words == 1 ? "word" : "words")
            divider
            metric("Dictations", data.dictationCount.formatted())
            divider
            metric("Avg", data.averageMs.map { "\($0)" } ?? "–", unit: data.averageMs == nil ? nil : "ms", accent: data.averageMs != nil)
            if showsMeetings {
                divider
                metric(
                    "Meetings", "\(data.meetings.count)",
                    unit: data.meetings.isEmpty ? nil : HomeStatsData.duration(data.meetingSeconds))
            }
        }
        .fixedSize()
    }

    private var divider: some View {
        Rectangle().fill(Surface.hairline(scheme)).frame(width: 0.5, height: 12)
    }

    private func metric(_ label: String, _ value: String, unit: String? = nil, accent: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            StatsEyebrow(text: label)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accent ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.primary))
                if let unit {
                    Text(unit)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .lineLimit(1)
    }
}

/// The day as a mirrored voice trace: ink where you dictated (louder for longer takes),
/// orange through meetings, a dotted hush for silence and the hours still to come.
private struct StatsWaveStrip: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let nowX = data.ratio(data.nowMinute) * w
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in draw(&ctx, size: size, nowX: nowX) }
                ForEach(data.meetings) { meeting in
                    let start = data.ratio(meeting.startMinute) * w
                    let mw = max(6, data.ratio(meeting.endMinute) * w - start)
                    StatsMeetingHitArea(meeting: meeting, width: mw, height: h) { onSelectMeeting(meeting.id) }
                        .position(x: min(w - mw / 2, start + mw / 2), y: h / 2)
                }
                StatsCaret(width: 2, height: h)
                    .position(x: nowX, y: h / 2)
            }
        }
    }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, nowX: CGFloat) {
        let ink = Palette.ink(scheme)
        let pitch: CGFloat = 3
        let mid = size.height / 2
        let count = max(1, Int(size.width / pitch))
        let sigma = max(3, data.span / 110)
        let minutes = (0..<count).map { data.startMinute + (Double($0) + 0.5) / Double(count) * data.span }
        let levels = minutes.map { data.density(at: $0, sigma: sigma) }
        let peak = max(0.000_001, levels.max() ?? 0)
        let voice = ink.opacity(scheme == .dark ? 0.72 : 0.62)
        let hush = ink.opacity(scheme == .dark ? 0.2 : 0.18)

        func dot(_ x: CGFloat, _ color: Color) {
            ctx.fill(Path(ellipseIn: CGRect(x: x - 0.75, y: mid - 0.75, width: 1.5, height: 1.5)), with: .color(color))
        }

        for i in 0..<count {
            let x = (CGFloat(i) + 0.5) * size.width / CGFloat(count)
            let minute = minutes[i]
            if x > nowX + 1.5 {
                if i % 2 == 0 { dot(x, ink.opacity(scheme == .dark ? 0.14 : 0.12)) }
                continue
            }
            let grain = StatsGrain.value(i)
            let amplitude: Double
            let color: Color
            if data.meetings.contains(where: { minute >= $0.startMinute && minute <= $0.endMinute }) {
                amplitude = 0.2 + 0.32 * grain
                color = Palette.accent.opacity(0.82)
            } else {
                let level = levels[i] / peak
                guard level > 0.015 else { dot(x, hush); continue }
                amplitude = max(0.08, level * (0.58 + 0.42 * grain))
                color = voice
            }
            let bh = max(2, CGFloat(amplitude) * (size.height - 2))
            ctx.fill(
                Path(roundedRect: CGRect(x: x - 0.75, y: mid - bh / 2, width: 1.5, height: bh), cornerRadius: 0.75),
                with: .color(color))
        }
    }
}

/// Fixed pseudo-random texture, so the trace reads as a voice and never shimmers between redraws.
private enum StatsGrain {
    static func value(_ i: Int) -> Double {
        let s = sin(Double(i) * 12.9898) * 43_758.5453
        return s - floor(s)
    }
}

// MARK: - 6. Heatmap

private struct StatsHeatmap: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        let slots = data.slots()
        let peak = slots.filter { $0.words > 0 }.max { $0.words < $1.words }
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                StatsHeadline(value: data.words.formatted(), caption: "\(data.words == 1 ? "word" : "words") \(data.titleLowercased)")
                if let ms = data.averageMs {
                    StatsHeadline(value: "\(ms)", caption: "ms avg", accent: true)
                }
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    legend(peak: peak)
                    legend(peak: nil)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            StatsHeatGrid(data: data, slots: slots, onSelectMeeting: onSelectMeeting)
        }
    }

    private func legend(peak: HomeStatsData.Slot?) -> some View {
        HStack(spacing: 5) {
            if let peak {
                Text("Peak \(HomeStatsData.clockLabel(peak.start))")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 7)
            }
            Text("Less").font(.system(size: 10)).foregroundStyle(.tertiary)
            ForEach([0.0, 0.35, 0.6, 1.0], id: \.self) { level in
                StatsHeatSwatch(level: level).frame(width: 9, height: 9)
            }
            Text("More").font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .fixedSize()
    }
}

private struct StatsHeatGrid: View {
    let data: HomeStatsData
    let slots: [HomeStatsData.Slot]
    let onSelectMeeting: (String) -> Void

    private let tileHeight: CGFloat = 20
    private let gap: CGFloat = 2.5

    var body: some View {
        let maxWords = Double(max(1, slots.map(\.words).max() ?? 0))
        VStack(spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    HStack(spacing: gap) {
                        ForEach(slots) { slot in
                            StatsHeatTile(
                                slot: slot,
                                level: (Double(slot.words) / maxWords).squareRoot(),
                                isFuture: slot.start > data.nowMinute)
                        }
                    }
                    StatsCaret(width: 2, height: tileHeight + 6)
                        .position(x: data.ratio(data.nowMinute) * geo.size.width, y: tileHeight / 2)
                }
            }
            .frame(height: tileHeight)

            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .topLeading) {
                    ForEach(data.meetings) { meeting in
                        let start = data.ratio(meeting.startMinute) * w
                        let mw = max(6, data.ratio(meeting.endMinute) * w - start)
                        StatsMeetingPill(meeting: meeting, width: mw, height: 4, showsTitle: false, solid: true) {
                            onSelectMeeting(meeting.id)
                        }
                        .position(x: min(w - mw / 2, start + mw / 2), y: 3)
                    }
                }
            }
            .frame(height: data.meetings.isEmpty ? 0 : 6)

            StatsHourAxis(data: data)
        }
    }
}

/// Ink warms with the words said; the busiest slots turn orange.
private struct StatsHeatSwatch: View {
    let level: Double
    var isFuture = false
    var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = Palette.ink(scheme)
        let shape = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
        let fill: Color
        if isFuture {
            fill = .clear
        } else if level <= 0 {
            fill = ink.opacity(scheme == .dark ? 0.07 : 0.055)
        } else if level >= 0.72 {
            fill = Palette.accent.opacity(0.4 + 0.6 * level)
        } else {
            fill = ink.opacity((scheme == .dark ? 0.15 : 0.11) + 0.4 * level)
        }
        return shape.fill(fill)
            .overlay(
                shape.strokeBorder(
                    isFuture ? ink.opacity(scheme == .dark ? 0.12 : 0.1) : ink.opacity(hovering ? 0.4 : 0),
                    lineWidth: 0.5))
    }
}

private struct StatsHeatTile: View {
    let slot: HomeStatsData.Slot
    let level: Double
    let isFuture: Bool
    @State private var hovering = false

    var body: some View {
        StatsHeatSwatch(level: slot.words > 0 ? level : 0, isFuture: isFuture, hovering: hovering)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .help(tooltip)
    }

    private var tooltip: String {
        let range = "\(HomeStatsData.clockLabel(slot.start))–\(HomeStatsData.clockLabel(slot.end))"
        if isFuture { return range }
        guard slot.dictations > 0 else { return "\(range) · Quiet" }
        return "\(range) · \(slot.words.formatted()) words in \(slot.dictations) \(slot.dictations == 1 ? "dictation" : "dictations")"
    }
}

// MARK: - 7. Rhythm

private struct StatsRhythm: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .top) {
                StatsRhythmCurve(data: data, onSelectMeeting: onSelectMeeting)
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    StatsHeadline(value: data.words.formatted(), caption: "\(data.words == 1 ? "word" : "words") \(data.titleLowercased)")
                    Spacer(minLength: 16)
                    ViewThatFits(in: .horizontal) {
                        StatsInlineFigures(data: data, showsMeetings: true)
                        StatsInlineFigures(data: data, showsMeetings: false)
                    }
                }
                .allowsHitTesting(false)
            }
            .frame(height: 82)
            StatsHourAxis(data: data)
        }
    }
}

/// Words over the day as one smooth line with a soft wash beneath, the busiest moment marked,
/// and meetings resting on the baseline.
private struct StatsRhythmCurve: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    private let curveTop: CGFloat = 38
    private let laneGap: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let base = geo.size.height - laneGap - 4
            let points = curve(width: w, base: base)
            let nowX = data.ratio(data.nowMinute) * w
            let peak = points.indices.max { points[$0].y > points[$1].y }.flatMap { base - points[$0].y > 2 ? points[$0] : nil }
            let ink = Palette.ink(scheme)

            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    var past = Path()
                    past.move(to: CGPoint(x: 0, y: base))
                    past.addLine(to: CGPoint(x: nowX, y: base))
                    ctx.stroke(past, with: .color(ink.opacity(scheme == .dark ? 0.16 : 0.14)), lineWidth: 0.5)
                    var future = Path()
                    future.move(to: CGPoint(x: nowX + 3, y: base))
                    future.addLine(to: CGPoint(x: size.width, y: base))
                    ctx.stroke(
                        future, with: .color(ink.opacity(scheme == .dark ? 0.16 : 0.14)),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))

                    guard points.count > 1, let first = points.first, let last = points.last else { return }
                    let line = Self.smooth(points)
                    var area = line
                    area.addLine(to: CGPoint(x: last.x, y: base))
                    area.addLine(to: CGPoint(x: first.x, y: base))
                    area.closeSubpath()
                    ctx.fill(
                        area,
                        with: .linearGradient(
                            Gradient(colors: [ink.opacity(scheme == .dark ? 0.2 : 0.13), ink.opacity(0)]),
                            startPoint: CGPoint(x: 0, y: curveTop), endPoint: CGPoint(x: 0, y: base)))
                    ctx.stroke(
                        line, with: .color(ink.opacity(scheme == .dark ? 0.78 : 0.68)),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))

                    if let peak {
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: peak.x - 5, y: peak.y - 5, width: 10, height: 10)),
                            with: .color(Palette.accent.opacity(0.22)))
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: peak.x - 2.75, y: peak.y - 2.75, width: 5.5, height: 5.5)),
                            with: .color(Palette.accent))
                    }
                }

                if let peak {
                    let leftSide = peak.x > w - 70
                    let minute = data.startMinute + Double(peak.x / max(1, w)) * data.span
                    Text("Peak \(HomeStatsData.clockLabel((minute / 5).rounded() * 5))")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .frame(width: 60, alignment: leftSide ? .trailing : .leading)
                        .position(x: leftSide ? peak.x - 42 : peak.x + 42, y: max(curveTop, peak.y) + 1)
                }

                ForEach(data.meetings) { meeting in
                    let start = data.ratio(meeting.startMinute) * w
                    let mw = max(6, data.ratio(meeting.endMinute) * w - start)
                    StatsMeetingPill(meeting: meeting, width: mw, height: 3.5, showsTitle: false, solid: true) {
                        onSelectMeeting(meeting.id)
                    }
                    .position(x: min(w - mw / 2, start + mw / 2), y: base + laneGap)
                }

                StatsCaret(width: 2, height: 14)
                    .position(x: nowX, y: base - 6)
            }
        }
    }

    /// Samples the day up to now. Dense enough that the smoothed line never shows a corner.
    private func curve(width: CGFloat, base: CGFloat) -> [CGPoint] {
        let end = min(data.nowMinute, data.endMinute)
        guard end > data.startMinute, width > 0 else { return [] }
        let count = max(24, Int(width / 6))
        let sigma = max(6, data.span / 34)
        let minutes = (0...count).map { data.startMinute + (end - data.startMinute) * Double($0) / Double(count) }
        let levels = minutes.map { data.density(at: $0, sigma: sigma) }
        let peak = max(0.000_001, levels.max() ?? 0)
        return zip(minutes, levels).map { minute, level in
            CGPoint(x: data.ratio(minute) * width, y: base - CGFloat(level / peak) * (base - curveTop))
        }
    }

    /// Quadratic segments through the midpoints, so the line bends without overshooting the baseline.
    private static func smooth(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for i in 1..<points.count {
            let previous = points[i - 1]
            let mid = CGPoint(x: (previous.x + points[i].x) / 2, y: (previous.y + points[i].y) / 2)
            path.addQuadCurve(to: mid, control: previous)
        }
        if let last = points.last { path.addLine(to: last) }
        return path
    }
}

// MARK: - 8. Telemetry

private struct StatsTelemetry: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 2) {
                    StatsEyebrow(text: "Speech to text")
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        if let ms = data.averageMs {
                            Text("\(ms)")
                                .font(.system(size: 28, weight: .bold).monospacedDigit())
                                .tracking(-0.8)
                                .foregroundStyle(Palette.accent)
                            Text("ms avg")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("–")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .lineLimit(1)
                    Text(caption)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .fixedSize()
                StatsLatencyStems(data: data)
                    .frame(height: 60)
            }
            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(height: 0.5)
            HStack(spacing: 14) {
                StatsInlineFigure(value: data.words.formatted(), label: "\(data.words == 1 ? "word" : "words") \(data.titleLowercased)")
                StatsInlineFigure(value: data.dictationCount.formatted(), label: data.dictationCount == 1 ? "dictation" : "dictations")
                Spacer(minLength: 12)
                ViewThatFits(in: .horizontal) {
                    StatsMeetingChips(meetings: data.meetings, limit: 3, onSelectMeeting: onSelectMeeting)
                    StatsMeetingChips(meetings: data.meetings, limit: 2, onSelectMeeting: onSelectMeeting)
                    StatsMeetingChips(meetings: data.meetings, limit: 1, onSelectMeeting: onSelectMeeting)
                    StatsMeetingChips(meetings: data.meetings, limit: 0, onSelectMeeting: onSelectMeeting)
                }
            }
            .frame(height: 22)
        }
    }

    private var caption: String {
        guard let fastest = data.fastestMs else { return "No timings yet" }
        return "Fastest \(fastest) ms · last \(data.recentLatencies.count)"
    }
}

/// Each recent take as a stem, newest on the right, against the dashed orange average.
private struct StatsLatencyStems: View {
    let data: HomeStatsData
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let values = data.recentLatencies
            if values.isEmpty {
                Text("Each dictation’s speed shows up here.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let w = geo.size.width
                let pitch = min(30, w / CGFloat(values.count))
                let top: CGFloat = 5
                let base = geo.size.height - 0.5
                let ceiling = (values.max() ?? 1) * 1.08
                let y: (Double) -> CGFloat = { base - CGFloat($0 / ceiling) * (base - top) }
                let x: (Int) -> CGFloat = { w - (CGFloat(values.count - $0) - 0.5) * pitch }
                let fastest = values.indices.min { values[$0] < values[$1] }
                let ink = Palette.ink(scheme)

                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        var baseline = Path()
                        baseline.move(to: CGPoint(x: x(0) - pitch / 2, y: base))
                        baseline.addLine(to: CGPoint(x: size.width, y: base))
                        ctx.stroke(baseline, with: .color(ink.opacity(scheme == .dark ? 0.16 : 0.14)), lineWidth: 0.5)

                        if let average = data.recentAverageMs {
                            var line = Path()
                            line.move(to: CGPoint(x: x(0) - pitch / 2, y: y(average)))
                            line.addLine(to: CGPoint(x: size.width, y: y(average)))
                            ctx.stroke(
                                line, with: .color(Palette.accent.opacity(0.7)),
                                style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [2, 3]))
                        }

                        for (i, value) in values.enumerated() {
                            let px = x(i)
                            let py = y(value)
                            var stem = Path()
                            stem.move(to: CGPoint(x: px, y: base))
                            stem.addLine(to: CGPoint(x: px, y: py))
                            ctx.stroke(stem, with: .color(ink.opacity(scheme == .dark ? 0.24 : 0.2)), lineWidth: 1)
                            if i == fastest {
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: px - 5.5, y: py - 5.5, width: 11, height: 11)),
                                    with: .color(Palette.accent.opacity(0.2)))
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: px - 3, y: py - 3, width: 6, height: 6)),
                                    with: .color(Palette.accent))
                            } else {
                                let r: CGFloat = i == values.count - 1 ? 2.75 : 2.25
                                let opacity = i == values.count - 1 ? 0.9 : (scheme == .dark ? 0.6 : 0.52)
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                    with: .color(ink.opacity(opacity)))
                            }
                        }
                    }

                    HStack(spacing: 0) {
                        ForEach(values.indices, id: \.self) { i in
                            Color.clear
                                .frame(width: pitch)
                                .contentShape(Rectangle())
                                .help(i == values.count - 1 ? "Latest · \(Int(values[i].rounded())) ms" : "\(Int(values[i].rounded())) ms")
                        }
                    }
                    .frame(width: w, height: geo.size.height, alignment: .trailing)
                }
            }
        }
    }
}

// MARK: - 9. Chapters

private struct StatsChapters: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                StatsHeadline(value: data.words.formatted(), caption: "\(data.words == 1 ? "word" : "words") \(data.titleLowercased)")
                Spacer(minLength: 16)
                ViewThatFits(in: .horizontal) {
                    legend(showsQuiet: true)
                    legend(showsQuiet: false)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                hourLabel(Int(data.startMinute / 60))
                StatsChapterRibbon(data: data, onSelectMeeting: onSelectMeeting)
                hourLabel(Int(ceil(data.endMinute / 60)))
            }
            .frame(height: 32)
        }
    }

    private func legend(showsQuiet: Bool) -> some View {
        let runs = data.chapters.filter { if case .dictation = $0.kind { return true } else { return false } }.count
        return HStack(spacing: 12) {
            if runs == 0, data.meetings.isEmpty {
                Text("Nothing yet \(data.titleLowercased)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                if runs > 0 {
                    StatsLegendItem(kind: .ink, label: "\(runs) dictation \(runs == 1 ? "run" : "runs")")
                }
                if !data.meetings.isEmpty {
                    StatsLegendItem(
                        kind: .accent,
                        label: "\(data.meetings.count) \(data.meetings.count == 1 ? "meeting" : "meetings") · \(HomeStatsData.duration(data.meetingSeconds))")
                }
                if showsQuiet { StatsLegendItem(kind: .quiet, label: "Quiet") }
            }
        }
        .fixedSize()
    }

    private func hourLabel(_ hour: Int) -> some View {
        Text(HomeStatsData.hourLabel(hour))
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .foregroundStyle(.tertiary)
            .fixedSize()
            .frame(height: 12)
    }
}

private struct StatsLegendItem: View {
    enum Kind { case ink, accent, quiet }
    let kind: Kind
    let label: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(fill)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var fill: Color {
        switch kind {
        case .ink: return Palette.ink(scheme).opacity(scheme == .dark ? 0.6 : 0.5)
        case .accent: return Palette.accent.opacity(0.85)
        case .quiet: return Palette.ink(scheme).opacity(scheme == .dark ? 0.1 : 0.08)
        }
    }
}

/// The day as a ribbon: quiet stretches faint, dictation runs in ink (darker when dense),
/// meetings in orange that open on click, each with a short label underneath where it fits.
private struct StatsChapterRibbon: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    private let ribbon: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let chapters = data.chapters
            let x: (Double) -> CGFloat = { data.ratio($0) * w }
            let nowX = x(data.nowMinute)
            let ink = Palette.ink(scheme)
            let densest = chapters.map(Self.density).max() ?? 1
            // Meetings draw last so a take dictated mid-call sits under it.
            let layered = chapters.filter { !Self.isMeeting($0) } + chapters.filter(Self.isMeeting)
            let labeled = chapters.filter { chapter in
                Self.isMeeting(chapter) || !data.meetings.contains { chapter.start < $0.endMinute && chapter.end > $0.startMinute }
            }
            let starts = labeled.map { x($0.start) }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(ink.opacity(scheme == .dark ? 0.08 : 0.06))
                    .frame(width: max(0, nowX), height: ribbon)
                Path { p in
                    p.move(to: CGPoint(x: nowX + 4, y: ribbon / 2))
                    p.addLine(to: CGPoint(x: w, y: ribbon / 2))
                }
                .stroke(ink.opacity(scheme == .dark ? 0.16 : 0.14), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))

                ForEach(layered) { chapter in
                    let start = x(chapter.start)
                    let cw = max(4, x(chapter.end) - start)
                    Group {
                        switch chapter.kind {
                        case .dictation(let count, let words):
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(ink.opacity((scheme == .dark ? 0.32 : 0.26) + 0.4 * Self.density(chapter) / max(0.001, densest)))
                                .frame(width: cw, height: ribbon)
                                .contentShape(Rectangle())
                                .help("\(HomeStatsData.clockLabel(chapter.start + 2)) · \(words.formatted()) words in \(count) \(count == 1 ? "dictation" : "dictations")")
                        case .meeting(let meeting):
                            StatsMeetingPill(meeting: meeting, width: cw, height: ribbon, showsTitle: false, solid: true) {
                                onSelectMeeting(meeting.id)
                            }
                        }
                    }
                    .position(x: min(w - cw / 2, max(cw / 2, start + cw / 2)), y: ribbon / 2)
                }

                ForEach(Array(labeled.enumerated()), id: \.element.id) { index, chapter in
                    let start = min(max(0, starts[index]), w)
                    let next = index + 1 < starts.count ? starts[index + 1] : w
                    let room = min(150, next - start - 8)
                    if room >= 14 {
                        StatsChapterLabel(chapter: chapter) {
                            if case .meeting(let meeting) = chapter.kind { onSelectMeeting(meeting.id) }
                        }
                        .frame(width: room, alignment: .leading)
                        .position(x: start + room / 2, y: ribbon + 11)
                    }
                }

                StatsCaret(width: 2, height: ribbon + 6)
                    .position(x: nowX, y: ribbon / 2)
            }
        }
    }

    private static func isMeeting(_ chapter: HomeStatsData.Chapter) -> Bool {
        if case .meeting = chapter.kind { return true }
        return false
    }

    /// Words per minute within a run; meetings sort as zero so they never set the scale.
    private static func density(_ chapter: HomeStatsData.Chapter) -> Double {
        guard case .dictation(_, let words) = chapter.kind else { return 0 }
        return Double(words) / max(1, chapter.end - chapter.start)
    }
}

private struct StatsChapterLabel: View {
    let chapter: HomeStatsData.Chapter
    let action: () -> Void

    var body: some View {
        switch chapter.kind {
        case .dictation(let count, _):
            ViewThatFits(in: .horizontal) {
                caption("\(count) \(count == 1 ? "dictation" : "dictations")")
                caption("\(count) \(count == 1 ? "take" : "takes")")
                Color.clear.frame(width: 0, height: 0)
            }
        case .meeting(let meeting):
            Button(action: action) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Text(meeting.title)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary)
                        caption(meeting.durationLabel)
                    }
                    .fixedSize()
                    caption(meeting.durationLabel)
                    Color.clear.frame(width: 0, height: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(meeting.tooltip)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - 10. Tokens

private struct StatsTokens: View {
    let data: HomeStatsData
    let onSelectMeeting: (String) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(chips: 3)
            row(chips: 2)
            row(chips: 1)
            row(chips: 0)
            row(chips: nil)
        }
        .frame(height: 28)
    }

    /// `chips: 0` shows the meeting total as a token instead; `nil` drops meetings entirely.
    private func row(chips: Int?) -> some View {
        HStack(spacing: 8) {
            StatsEyebrow(text: data.title)
                .fixedSize()
                .padding(.trailing, 2)
            tokens(showsMeetings: chips == 0)
            Spacer(minLength: 8)
            if let chips, chips > 0, !data.meetings.isEmpty {
                StatsMeetingChips(meetings: data.meetings, limit: chips, onSelectMeeting: onSelectMeeting)
                    .fixedSize()
            }
        }
    }

    private func tokens(showsMeetings: Bool) -> some View {
        HStack(spacing: 6) {
            if data.dictationCount == 0 {
                StatsToken(value: nil, label: "No dictations yet")
            } else {
                StatsToken(value: data.words.formatted(), label: data.words == 1 ? "word" : "words")
                StatsToken(value: data.dictationCount.formatted(), label: data.dictationCount == 1 ? "dictation" : "dictations")
                if let ms = data.averageMs {
                    StatsToken(value: "\(ms) ms", label: "avg", accent: true)
                }
            }
            if showsMeetings, !data.meetings.isEmpty {
                StatsToken(
                    value: HomeStatsData.duration(data.meetingSeconds),
                    label: "in \(data.meetings.count) \(data.meetings.count == 1 ? "meeting" : "meetings")")
            }
        }
        .fixedSize()
    }
}

/// A figure set in a hairline capsule. Neutral, so the orange meeting chips stay the only tinted ones.
private struct StatsToken: View {
    let value: String?
    let label: String
    var accent = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let value {
                Text(value)
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accent ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.primary))
            }
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Capsule().fill(Palette.ink(scheme).opacity(scheme == .dark ? 0.045 : 0.03)))
        .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .fixedSize()
    }
}

// MARK: - Shared pieces

/// Today's meetings as chips, newest last, with a count for the ones that don't fit.
private struct StatsMeetingChips: View {
    let meetings: [HomeStatsData.Meeting]
    let limit: Int
    let onSelectMeeting: (String) -> Void

    var body: some View {
        let shown = Array(meetings.suffix(limit))
        let hidden = meetings.count - shown.count
        HStack(spacing: 6) {
            ForEach(shown) { meeting in
                StatsMeetingChip(meeting: meeting) { onSelectMeeting(meeting.id) }
            }
            if hidden > 0 {
                Text(shown.isEmpty ? "\(hidden) \(hidden == 1 ? "meeting" : "meetings")" : "+\(hidden)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }
}

/// Hour labels under a time axis, thinned out to fit. The first and last hug the edges.
private struct StatsHourAxis: View {
    let data: HomeStatsData

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let first = Int(ceil(data.startMinute / 60))
            let last = Int(floor(data.endMinute / 60))
            let perHour = w / CGFloat(max(1, data.span / 60))
            let step = perHour >= 44 ? 1 : perHour >= 22 ? 2 : perHour >= 11 ? 4 : 6
            ZStack(alignment: .topLeading) {
                ForEach(Array(stride(from: first, through: last, by: step)), id: \.self) { hour in
                    let hx = data.ratio(Double(hour * 60)) * w
                    let anchor: Alignment = hx < 14 ? .leading : (hx > w - 14 ? .trailing : .center)
                    Text(HomeStatsData.hourLabel(hour))
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .frame(width: 40, alignment: anchor)
                        .position(x: anchor == .leading ? hx + 20 : (anchor == .trailing ? hx - 20 : hx), y: 5.5)
                }
            }
        }
        .frame(height: 11)
    }
}

/// An invisible, clickable span over a meeting on a drawn axis. Washes orange on hover.
private struct StatsMeetingHitArea: View {
    let meeting: HomeStatsData.Meeting
    let width: CGFloat
    let height: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(Palette.accent.opacity(hovering ? 0.12 : 0))
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(meeting.tooltip)
        .accessibilityLabel("Open meeting \(meeting.title), \(meeting.startLabel), \(meeting.durationLabel)")
    }
}

/// The big number with its quiet caption, in the window's silver display ink.
private struct StatsHeadline: View {
    let value: String
    let caption: String
    var accent = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(value)
                .font(.system(size: 28, weight: .bold).monospacedDigit())
                .tracking(-0.8)
                .foregroundStyle(accent ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(DisplayStyle()))
                .lineLimit(1)
            Text(caption)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

/// `Surface.display` needs the colour scheme, so this reads it for views that use it as a style.
private struct DisplayStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        Surface.display(environment.colorScheme)
    }
}

private struct StatsInlineFigures: View {
    let data: HomeStatsData
    let showsMeetings: Bool

    var body: some View {
        HStack(spacing: 14) {
            StatsInlineFigure(value: data.dictationCount.formatted(), label: data.dictationCount == 1 ? "dictation" : "dictations")
            if let ms = data.averageMs {
                StatsInlineFigure(value: "\(ms) ms", label: "avg", accent: true)
            }
            if showsMeetings, !data.meetings.isEmpty {
                StatsInlineFigure(
                    value: HomeStatsData.duration(data.meetingSeconds),
                    label: "in \(data.meetings.count) \(data.meetings.count == 1 ? "meeting" : "meetings")")
            }
        }
        .fixedSize()
    }
}

private struct StatsInlineFigure: View {
    let value: String
    let label: String
    var accent = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(accent ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.primary))
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// Matches the "Meetings" / "Recent dictations" column headings below.
private struct StatsEyebrow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

/// A meeting on a time axis. Wide ones carry their title; all of them open on click.
private struct StatsMeetingPill: View {
    let meeting: HomeStatsData.Meeting
    let width: CGFloat
    let height: CGFloat
    let showsTitle: Bool
    var solid = false
    let action: () -> Void
    var onHover: (Bool) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: min(4.5, height / 2), style: .continuous)
        let tint = solid ? (hovering ? 1 : 0.85) : (scheme == .dark ? 0.22 : 0.14) + (hovering ? 0.1 : 0)
        Button(action: action) {
            ZStack(alignment: .leading) {
                shape.fill(Palette.accent.opacity(tint))
                if !solid {
                    shape.strokeBorder(Palette.accent.opacity(hovering ? 0.75 : 0.42), lineWidth: 0.5)
                }
                if showsTitle {
                    Text(meeting.title)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Palette.ink(scheme).opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 6)
                }
            }
            .frame(width: width, height: height)
            // Thin lanes still get a comfortable target.
            .frame(height: max(height, 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            onHover(inside)
        }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(meeting.tooltip)
        .accessibilityLabel("Open meeting \(meeting.title), \(meeting.startLabel), \(meeting.durationLabel)")
    }
}

/// A meeting as a compact chip, for the one-line style.
private struct StatsMeetingChip: View {
    let meeting: HomeStatsData.Meeting
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle().fill(Palette.accent).frame(width: 5, height: 5)
                Text(meeting.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: 120, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                Text(meeting.durationLabel)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(Palette.accent.opacity((scheme == .dark ? 0.16 : 0.1) + (hovering ? 0.08 : 0))))
            .overlay(Capsule().strokeBorder(Palette.accent.opacity(hovering ? 0.55 : 0.28), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(meeting.tooltip)
        .accessibilityLabel("Open meeting \(meeting.title), \(meeting.durationLabel)")
    }
}

/// A small floating label, used for meeting hover on the timeline.
private struct StatsCallout: View {
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().fill(Surface.card(scheme)))
            .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.1), radius: 4, y: 1)
    }
}

/// Yap's orange caret marking "now". Blinks only while the window is key, unoccluded, and on the
/// active tab, and never with Reduce Motion. Uses GPU-composited CoreAnimation opacity (~0% CPU)
/// instead of a 30 Hz `TimelineView` that triggers full-window SwiftUI layout.
struct StatsCaret: View {
    var width: CGFloat = 2
    var height: CGFloat = 16
    var blinks = true
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        TabVisibilityReader { isActiveTab, windowOnScreen in
            let shouldBlink = blinks && WindowAnimationGate.shouldAnimate(
                isActiveTab: isActiveTab,
                isWindowOnScreen: windowOnScreen,
                isWindowKey: activeState == .key,
                reduceMotion: reduceMotion
            )
            Capsule()
                .fill(Palette.accent)
                .frame(width: width, height: height)
                .opacity(shouldBlink ? (dim ? 0.25 : 1.0) : 1.0)
                .frame(width: width, height: height)
                .accessibilityHidden(true)
                .onAppear { syncAnimation(active: shouldBlink) }
                .onChange(of: shouldBlink) { _, active in syncAnimation(active: active) }
                .onDisappear { syncAnimation(active: false) }
        }
    }

    private func syncAnimation(active: Bool) {
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) { dim = false }
        if active {
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                dim = true
            }
        }
    }
}

// MARK: - Settings picker

/// Miniature windows, two to a row, each showing how much room its header leaves for the lists below.
struct HomeStatsStylePicker: View {
    @Binding var selection: HomeStatsStyle

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
            alignment: .leading, spacing: 10
        ) {
            ForEach(HomeStatsStyle.allCases) { style in
                HomeStatsStyleCard(style: style, selected: selection == style) {
                    withAnimation(.snappy(duration: 0.2)) { selection = style }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Home summary style")
    }
}

private struct HomeStatsStyleCard: View {
    let style: HomeStatsStyle
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HomeStatsMiniature(style: style)
                    .frame(height: 78)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(style.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.accent)
                            .opacity(selected ? 1 : 0)
                    }
                    Text(style.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 2)
            }
            .padding(8)
            .background(shape.fill(Surface.wash(scheme).opacity(hovering && !selected ? 1 : 0)))
            .overlay(
                shape.strokeBorder(
                    selected ? Palette.accent : Surface.hairline(scheme).opacity(hovering ? 1.6 : 1),
                    lineWidth: selected ? 1.5 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 && isEnabled }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel("\(style.title). \(style.subtitle)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A drawn thumbnail of the Home window in each style: the header up top, drawn to scale,
/// over ghost Meetings and Recent Dictations columns.
private struct HomeStatsMiniature: View {
    let style: HomeStatsStyle
    @Environment(\.colorScheme) private var scheme

    /// Header height in the thumbnail, scaled from the real header.
    private var headerHeight: CGFloat {
        switch style {
        case .timeline: return 27
        case .figures: return 27
        case .cadence: return 28
        case .sentence: return 10
        case .waveform: return 29
        case .heatmap: return 25
        case .rhythm: return 29
        case .telemetry: return 29
        case .chapters: return 21
        case .tokens: return 10
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Canvas { ctx, size in
            let ink = Palette.ink(scheme)
            let faint = ink.opacity(scheme == .dark ? 0.12 : 0.1)
            let soft = ink.opacity(scheme == .dark ? 0.2 : 0.16)
            let strong = ink.opacity(scheme == .dark ? 0.55 : 0.5)
            let accent = Palette.accent
            let pad: CGFloat = 8
            let w = size.width - pad * 2
            let top: CGFloat = 7

            func bar(_ x: CGFloat, _ y: CGFloat, _ bw: CGFloat, _ bh: CGFloat, _ color: Color, r: CGFloat? = nil) {
                let rect = CGRect(x: pad + x, y: y, width: bw, height: bh)
                ctx.fill(Path(roundedRect: rect, cornerRadius: r ?? min(bw, bh) / 2), with: .color(color))
            }

            // Header.
            switch style {
            case .timeline:
                bar(0, top, 26, 6, strong, r: 1.5)
                bar(29, top + 2, 16, 3, soft)
                bar(w - 44, top + 2, 12, 3, soft)
                bar(w - 29, top + 2, 12, 3, accent.opacity(0.8))
                let base = top + 18
                bar(0, base, w * 0.68, 0.75, soft, r: 0)
                let ticks: [(CGFloat, CGFloat)] = [(0.06, 4), (0.1, 6), (0.13, 3), (0.31, 5), (0.35, 7), (0.52, 4), (0.6, 6), (0.63, 3)]
                for (x, h) in ticks { bar(w * x, base - h - 1, 1, h, strong, r: 0.5) }
                bar(w * 0.18, base + 2.5, w * 0.11, 4, accent.opacity(scheme == .dark ? 0.4 : 0.3))
                bar(w * 0.42, base + 2.5, w * 0.06, 4, accent.opacity(scheme == .dark ? 0.4 : 0.3))
                bar(w * 0.68, top + 9, 1.2, 11, accent, r: 0.6)
            case .figures:
                for i in 0..<4 {
                    let cx = CGFloat(i) * w / 4
                    if i > 0 { bar(cx - 1, top, 0.5, 18, soft, r: 0) }
                    bar(cx + (i == 0 ? 0 : 3), top, 10, 2, faint)
                    bar(cx + (i == 0 ? 0 : 3), top + 5, i == 3 ? 16 : 20, 7, i == 2 ? accent : strong, r: 1.5)
                    bar(cx + (i == 0 ? 0 : 3), top + 15, 14, 2, faint)
                }
                let strip = top + 24
                bar(0, strip, w, 0.5, soft, r: 0)
                for x in [0.08, 0.12, 0.3, 0.33, 0.5, 0.57, 0.61] as [CGFloat] { bar(w * x, strip - 2, 0.75, 4.5, strong, r: 0.4) }
                bar(w * 0.18, strip - 0.75, w * 0.09, 2, accent)
                bar(w * 0.7, strip - 3, 1, 6, accent, r: 0.5)
            case .cadence:
                bar(0, top, 10, 2, faint)
                bar(0, top + 5, 24, 8, strong, r: 1.5)
                bar(0, top + 16, 14, 2.5, soft)
                bar(0, top + 22, 20, 2.5, accent.opacity(0.8))
                let chartX: CGFloat = 36
                let heights: [CGFloat] = [3, 9, 15, 7, 2, 11, 19, 13, 5, 8, 2]
                let slot = (w - chartX) / CGFloat(heights.count)
                for (i, h) in heights.enumerated() {
                    let bx = chartX + CGFloat(i) * slot + slot * 0.22
                    bar(bx, top + 23 - h, slot * 0.56, h, i == 6 ? accent : soft, r: 1)
                }
                bar(chartX + 3 * slot, top + 25.5, slot * 1.6, 2, accent.opacity(0.85))
            case .sentence:
                let y = top + 1
                bar(0, y, 22, 4, strong, r: 1)
                bar(24, y, 16, 4, soft, r: 1)
                bar(42, y, 18, 4, strong, r: 1)
                bar(62, y, 18, 4, soft, r: 1)
                bar(82, y, 12, 4, accent.opacity(0.85), r: 1)
                bar(96, y - 1.5, 1.2, 7, accent, r: 0.6)
                bar(w - 30, y - 1, 30, 6, accent.opacity(0.18))
            case .waveform:
                for i in 0..<4 {
                    let cx = CGFloat(i) * 36
                    if i > 0 { bar(cx - 4, top - 0.5, 0.5, 6, soft, r: 0) }
                    bar(cx, top + 1.5, 9, 2, faint)
                    bar(cx + 11, top, i == 2 ? 12 : 15, 5, i == 2 ? accent : strong, r: 1)
                }
                let mid = top + 18
                let now = w * 0.72
                var x: CGFloat = 0
                var i = 0
                while x < w {
                    let f = x / w
                    if x > now {
                        if i % 2 == 0 { bar(x, mid - 0.4, 0.8, 0.8, faint) }
                    } else if (0.2...0.3).contains(f) || (0.44...0.5).contains(f) {
                        let h = 3 + 4 * CGFloat(StatsGrain.value(i))
                        bar(x, mid - h / 2, 1.1, h, accent.opacity(0.8), r: 0.55)
                    } else {
                        let bumps: [(CGFloat, CGFloat)] = [(0.06, 0.8), (0.13, 0.55), (0.36, 1), (0.57, 0.7), (0.65, 0.9)]
                        let env = bumps.reduce(CGFloat(0)) { $0 + $1.1 * exp(-pow((f - $1.0) / 0.025, 2)) }
                        let h = env * 15 * (0.55 + 0.45 * CGFloat(StatsGrain.value(i)))
                        if h < 0.8 { bar(x, mid - 0.4, 0.8, 0.8, soft) } else { bar(x, mid - h / 2, 1.1, h, strong, r: 0.55) }
                    }
                    x += 2.4
                    i += 1
                }
                bar(now, mid - 8, 1.2, 16, accent, r: 0.6)
            case .heatmap:
                bar(0, top, 26, 6, strong, r: 1.5)
                bar(30, top, 14, 6, accent, r: 1.5)
                for (i, o) in [0.06, 0.25, 0.45].enumerated() { bar(w - 24 + CGFloat(i) * 5.5, top + 1, 4, 4, ink.opacity(o), r: 1) }
                bar(w - 24 + 16.5, top + 1, 4, 4, accent, r: 1)
                let levels: [Double] = [0.3, 0.6, 0, 0.2, 0.85, 0.45, 0, 0, 0.5, 1, 0.75, 0.2, 0.4, 0.6]
                let n = 18
                let gap: CGFloat = 1.5
                let tw = (w - gap * CGFloat(n - 1)) / CGFloat(n)
                let ty = top + 11
                for i in 0..<n {
                    let tx = CGFloat(i) * (tw + gap)
                    let rect = CGRect(x: pad + tx, y: ty, width: tw, height: 8)
                    if i >= levels.count {
                        ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 1.5), with: .color(faint), lineWidth: 0.5)
                        continue
                    }
                    let l = levels[i]
                    let color = l == 0 ? faint : (l >= 0.72 ? accent.opacity(0.4 + 0.6 * l) : ink.opacity((scheme == .dark ? 0.15 : 0.11) + 0.4 * l))
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(color))
                }
                bar(3 * (tw + gap), ty + 11, 2.5 * (tw + gap), 1.5, accent.opacity(0.85))
                bar(7 * (tw + gap), ty + 11, 1.5 * (tw + gap), 1.5, accent.opacity(0.85))
                bar(CGFloat(levels.count) * (tw + gap) - gap / 2 - 0.6, ty - 2, 1.2, 12, accent, r: 0.6)
            case .rhythm:
                bar(0, top, 26, 6, strong, r: 1.5)
                bar(29, top + 2, 16, 3, soft)
                bar(w - 44, top + 2, 12, 3, soft)
                bar(w - 29, top + 2, 12, 3, accent.opacity(0.8))
                let base = top + 25
                let now = w * 0.72
                let bumps: [(CGFloat, CGFloat)] = [(0.08, 0.5), (0.2, 0.35), (0.38, 1), (0.56, 0.45), (0.66, 0.7)]
                let pts = stride(from: CGFloat(0), through: 1, by: 0.04).map { t -> CGPoint in
                    let f = t * 0.72
                    let env = min(1, bumps.reduce(CGFloat(0)) { $0 + $1.1 * exp(-pow((f - $1.0) / 0.06, 2)) })
                    return CGPoint(x: pad + f * w, y: base - env * 13)
                }
                var line = Path()
                line.move(to: pts[0])
                for j in 1..<pts.count {
                    let mid = CGPoint(x: (pts[j - 1].x + pts[j].x) / 2, y: (pts[j - 1].y + pts[j].y) / 2)
                    line.addQuadCurve(to: mid, control: pts[j - 1])
                }
                line.addLine(to: pts[pts.count - 1])
                var area = line
                area.addLine(to: CGPoint(x: pad + now, y: base))
                area.addLine(to: CGPoint(x: pad, y: base))
                area.closeSubpath()
                ctx.fill(area, with: .linearGradient(
                    Gradient(colors: [ink.opacity(scheme == .dark ? 0.2 : 0.13), ink.opacity(0)]),
                    startPoint: CGPoint(x: 0, y: base - 13), endPoint: CGPoint(x: 0, y: base)))
                ctx.stroke(line, with: .color(strong), lineWidth: 1)
                bar(0, base, now, 0.5, soft, r: 0)
                var dx = now + 3
                while dx < w { bar(dx, base - 0.25, 0.8, 0.8, soft); dx += 3 }
                let peak = pts.min { $0.y < $1.y } ?? .zero
                ctx.fill(Path(ellipseIn: CGRect(x: peak.x - 2, y: peak.y - 2, width: 4, height: 4)), with: .color(accent))
                bar(w * 0.14, base + 2, w * 0.1, 1.5, accent.opacity(0.85))
                bar(w * 0.44, base + 2, w * 0.06, 1.5, accent.opacity(0.85))
                bar(now - 0.6, base - 6, 1.2, 7, accent, r: 0.6)
            case .telemetry:
                bar(0, top, 14, 2, faint)
                bar(0, top + 4.5, 20, 8, accent, r: 1.5)
                bar(22, top + 9, 9, 2.5, soft)
                bar(0, top + 15.5, 24, 2, faint)
                let chartX: CGFloat = 44
                let values: [CGFloat] = [0.6, 0.75, 0.5, 0.9, 0.55, 0.65, 0.35, 0.7, 0.6, 0.8, 0.5, 0.58, 0.72, 0.62]
                let pitch = (w - chartX) / CGFloat(values.count)
                let base = top + 17
                bar(chartX, base, w - chartX, 0.5, soft, r: 0)
                var ax = chartX + 1
                while ax < w { bar(ax, base - 0.62 * 15 - 0.4, 1.6, 0.8, accent.opacity(0.7), r: 0.4); ax += 3.2 }
                for (j, v) in values.enumerated() {
                    let sx = chartX + (CGFloat(j) + 0.5) * pitch
                    let sy = base - v * 15
                    bar(sx - 0.3, sy, 0.6, base - sy, soft, r: 0)
                    let fastest = j == 6
                    let r: CGFloat = fastest ? 1.6 : 1.1
                    ctx.fill(Path(ellipseIn: CGRect(x: pad + sx - r, y: sy - r, width: r * 2, height: r * 2)), with: .color(fastest ? accent : strong))
                }
                bar(0, top + 21, w, 0.5, soft, r: 0)
                bar(0, top + 24.5, 20, 3, strong, r: 1)
                bar(24, top + 24.5, 14, 3, soft, r: 1)
                bar(w - 54, top + 23.5, 25, 5, accent.opacity(0.22))
                bar(w - 26, top + 23.5, 26, 5, accent.opacity(0.22))
            case .chapters:
                bar(0, top, 26, 6, strong, r: 1.5)
                bar(29, top + 2, 16, 3, soft)
                bar(w - 50, top + 1.5, 3, 3, strong, r: 0.8)
                bar(w - 45, top + 2, 14, 2.5, soft)
                bar(w - 27, top + 1.5, 3, 3, accent, r: 0.8)
                bar(w - 22, top + 2, 22, 2.5, soft)
                let ry = top + 11
                let rx: CGFloat = 7
                let rw = w - 14
                let now = rx + rw * 0.74
                bar(rx, ry, now - rx, 5, faint, r: 1.5)
                var dx = now + 3
                while dx < w - 7 { bar(dx, ry + 2.1, 0.8, 0.8, soft); dx += 3 }
                let segs: [(CGFloat, CGFloat, Bool)] = [(0.02, 0.12, false), (0.14, 0.27, true), (0.3, 0.38, false), (0.42, 0.49, true), (0.53, 0.6, false), (0.66, 0.72, false)]
                for (a, b, meeting) in segs {
                    bar(rx + rw * a, ry, rw * (b - a), 5, meeting ? accent.opacity(0.85) : strong.opacity(0.8), r: 1.2)
                    bar(rx + rw * a, ry + 8, min(rw * (b - a + 0.02) - 2, 16), 2, meeting ? soft : faint)
                }
                bar(now - 0.6, ry - 2, 1.2, 9, accent, r: 0.6)
                bar(0, ry + 1.5, 4, 2, faint)
                bar(w - 4, ry + 1.5, 4, 2, faint)
            case .tokens:
                let y = top
                bar(0, y + 2.5, 9, 2, faint)
                var tx: CGFloat = 13
                for (j, width) in ([24, 30, 24, 30] as [CGFloat]).enumerated() {
                    let rect = CGRect(x: pad + tx, y: y - 0.5, width: width, height: 8)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(ink.opacity(scheme == .dark ? 0.045 : 0.03)))
                    ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 4), with: .color(soft), lineWidth: 0.5)
                    bar(tx + 4, y + 2, width * 0.36, 3, j == 2 ? accent : strong, r: 1)
                    bar(tx + 6 + width * 0.36, y + 2.5, width * 0.3, 2, soft)
                    tx += width + 3
                }
                bar(w - 30, y - 0.5, 30, 8, accent.opacity(0.18), r: 4)
                bar(w - 27, y + 2.5, 2, 2, accent)
            }

            // Ghost lists below, so the trade-off in height is plain to see.
            let listTop = top + headerHeight + 6
            let split = w * 0.58
            bar(0, listTop, 20, 2, faint)
            var y = listTop + 6
            while y + 8 < size.height - 4 {
                bar(0, y, split * 0.75, 2.5, soft)
                bar(0, y + 4, split * 0.45, 2, faint)
                y += 11
            }
            let card = CGRect(x: pad + split + 6, y: listTop - 1, width: w - split - 6, height: size.height - listTop - 3)
            ctx.fill(Path(roundedRect: card, cornerRadius: 3), with: .color(ink.opacity(scheme == .dark ? 0.05 : 0.035)))
            ctx.stroke(Path(roundedRect: card, cornerRadius: 3), with: .color(faint), lineWidth: 0.5)
            var cy = listTop + 5
            while cy + 6 < card.maxY - 2 {
                bar(split + 10, cy, card.width * 0.7, 2, soft)
                cy += 8
            }
        }
        .background(shape.fill(scheme == .dark ? Color(white: 0.1) : Palette.paper(.light)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Surface.faintHairline(scheme), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}
