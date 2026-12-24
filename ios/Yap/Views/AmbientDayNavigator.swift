import SwiftUI
import YapCore

// The ways from one day of the Ambient timeline to another: the week under its date, and the month
// that a tap on the date opens, where a day is known by its photo.

// MARK: - Week

/// What the strip is drawn from, kept while it is the same. The page is drawn again many times a minute
/// while Yap is listening, and neither the weeks nor the covers are different for that.
@MainActor
private final class AmbientWeekPages {
    private var span: YapAmbientDaySpan?
    private var calendar: Calendar?
    private var weeks: [YapAmbientWeek] = []
    private var days: [YapVibesDay] = []
    private var accents: [String: Color] = [:]

    func weeks(in span: YapAmbientDaySpan, calendar: Calendar) -> [YapAmbientWeek] {
        if span != self.span || calendar != self.calendar {
            self.span = span
            self.calendar = calendar
            weeks = YapAmbientWeek.weeks(in: span, calendar: calendar)
        }
        return weeks
    }

    /// The color of each day that has a cover.
    func accents(of days: [YapVibesDay]) -> [String: Color] {
        if days != self.days {
            self.days = days
            accents = Dictionary(days.compactMap { day in day.coverAccent.map { (day.date, $0) } }, uniquingKeysWith: { first, _ in first })
        }
        return accents
    }
}

/// One week to a page, today's last. Swiping only looks; a tap picks the day. Under Privacy Lock no day
/// says whether there is anything in it: only today and the days with a meeting, which the page shows
/// then, can be picked, and the weeks go back no further than they do.
struct AmbientWeekStrip: View {
    /// The timeline's days. It is only asked about the weeks that are on the screen.
    let timeline: YapAmbientTimelineSnapshot
    let selected: String
    let today: String
    /// For the dot of a day in the color of its cover.
    let vibesDays: [YapVibesDay]
    let isPrivacyLocked: Bool
    let onSelect: (String) -> Void

    @State private var shownWeek: String?
    @State private var pages = AmbientWeekPages()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    static let height: CGFloat = 54

    init(
        timeline: YapAmbientTimelineSnapshot, selected: String, today: String, vibesDays: [YapVibesDay], isPrivacyLocked: Bool,
        onSelect: @escaping (String) -> Void
    ) {
        self.timeline = timeline
        self.selected = selected
        self.today = today
        self.vibesDays = vibesDays
        self.isPrivacyLocked = isPrivacyLocked
        self.onSelect = onSelect
        _shownWeek = State(initialValue: timeline.span(today: today).week(showing: selected, today: today))
    }

    var body: some View {
        let span = timeline.span(today: today)
        let accents = isPrivacyLocked ? [:] : pages.accents(of: vibesDays)
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(pages.weeks(in: span, calendar: .current)) { week in
                    HStack(spacing: 0) {
                        ForEach(week.days, id: \.self) { cell($0, accent: accents[$0]) }
                    }
                    .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $shownWeek, anchor: .leading)
        .scrollIndicators(.never)
        .frame(height: Self.height)
        .onChange(of: selected) { _, day in
            let week = span.week(showing: day, today: today)
            guard week != shownWeek else { return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { shownWeek = week }
        }
        // The week that was looked at may be one the lock takes away.
        .onChange(of: isPrivacyLocked) { _, _ in shownWeek = span.week(showing: selected, today: today) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Week")
        .accessibilityIdentifier("ambient_week_strip")
    }

    private func cell(_ day: String, accent: Color?) -> some View {
        let isSelected = day == selected
        let canShow = timeline.canShow(day, today: today)
        let date = YapVibesDates.date(fromDayKey: day, calendar: .current) ?? Date()
        let hasSomething = !isPrivacyLocked && timeline.hasSomething(on: day)
        return Button {
            YapHaptics.light()
            onSelect(day)
        } label: {
            VStack(spacing: 2) {
                if !typeSize.isAccessibilitySize {
                    Text(date.formatted(.dateTime.weekday(.narrow)))
                        .font(.yap(12, relativeTo: .caption1, limit: 1.2))
                        .foregroundStyle(isSelected ? YapEditorialPalette.canvas.opacity(0.8) : YapEditorialPalette.ink2)
                }
                Text(date.formatted(.dateTime.day()))
                    .font(.yap(17, .semibold, relativeTo: .headline, limit: typeSize.isAccessibilitySize ? 1.5 : 1.2).monospacedDigit())
                    .foregroundStyle(isSelected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                    .minimumScaleFactor(0.7)
                Circle()
                    .fill(dot(day, isSelected: isSelected, hasSomething: hasSomething, accent: accent))
                    .frame(width: 4, height: 4)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(YapEditorialPalette.ink)
                        .padding(.horizontal, 2)
                }
            }
            .opacity(canShow ? 1 : 0.32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canShow)
        .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
        .accessibilityValue(day == today ? "Today" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHidden(!canShow)
        .accessibilityIdentifier("ambient_week_day_\(day)")
    }

    private func dot(_ day: String, isSelected: Bool, hasSomething: Bool, accent: Color?) -> Color {
        guard !isPrivacyLocked else { return .clear }
        if isSelected { return hasSomething ? YapEditorialPalette.canvas : .clear }
        if day == today { return YapEditorialPalette.accent }
        guard hasSomething else { return .clear }
        return accent ?? YapEditorialPalette.ink.opacity(0.5)
    }
}

extension YapVibesDay {
    /// The day's own color, when it has a cover to have one from.
    var coverAccent: Color? {
        guard artwork != nil || localCoverFilename != nil else { return nil }
        return palette?.accent.color
    }
}

// MARK: - Month

/// The months, each day with its own photo. A tap goes to the day.
///
/// It is not opened under Privacy Lock, and lets go of everything on it in the turn the lock comes on in.
struct AmbientMonthSheet: View {
    let timeline: YapAmbientTimelineSnapshot
    let selected: String
    let today: String
    let onSelect: (String) -> Void

    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var months: [YapAmbientMonth] = []
    /// Worked out as the sheet opens, not while it is drawn.
    @State private var photos: [String: YapVisualMoment] = [:]
    @State private var isLocked = false

    private static let gap: CGFloat = 4

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let side = max(1, (proxy.size.width - 2 * YapEditorialPalette.margin - 6 * Self.gap) / 7)
                if isLocked || visual.isPrivacyLocked {
                    Color.clear
                } else {
                    ScrollViewReader { scroller in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 28) {
                                ForEach(months) { month in
                                    monthView(month, side: side)
                                        .id(month.id)
                                }
                            }
                            .padding(.horizontal, YapEditorialPalette.margin)
                            .padding(.bottom, 24)
                        }
                        // As it opens, and not when another month comes while it is open.
                        .onChange(of: months.isEmpty) { _, isEmpty in
                            guard !isEmpty else { return }
                            scroller.scrollTo(YapAmbientMonth.id(holding: selected), anchor: .top)
                        }
                    }
                }
            }
            .background(YapEditorialPalette.canvas.ignoresSafeArea())
            .safeAreaInset(edge: .top, spacing: 0) { weekdays }
            .navigationTitle("Days")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Today") { pick(today) }
                        .accessibilityIdentifier("ambient_month_today")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear(perform: fill)
        // What was heard while it is open may be the first of a new day, or month.
        .onChange(of: timeline.span(today: today)) { _, _ in fill() }
        .onReceive(visual.$moments.dropFirst()) { _ in Task { @MainActor in fill() } }
        .onReceive(visual.$isPrivacyLocked) { if $0 { letGo() } }
        .accessibilityIdentifier("ambient_month_sheet")
    }

    private func fill() {
        guard !visual.isLockedNow() else { return letGo() }
        photos = YapAmbientJournal.dayPhotos(visual.moments, calendar: .current)
        let next = timeline.months(today: today)
        if next != months { months = next }
    }

    private func letGo() {
        isLocked = true
        photos = [:]
        months = []
        dismiss()
    }

    private func pick(_ day: String) {
        guard !visual.isLockedNow() else { return letGo() }
        YapHaptics.light()
        onSelect(day)
        dismiss()
    }

    private var weekdays: some View {
        let calendar = Calendar.current
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        return HStack(spacing: Self.gap) {
            ForEach(0..<7, id: \.self) { index in
                Text(symbols[(index + calendar.firstWeekday - 1) % 7])
                    .font(.yap(12, relativeTo: .caption1, limit: 1.5))
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.vertical, 6)
        .background(YapEditorialPalette.canvas)
        .accessibilityHidden(true)
    }

    private func monthView(_ month: YapAmbientMonth, side: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(month.start.formatted(.dateTime.month(.wide).year()))
                .font(YapJournalType.headline)
                .foregroundStyle(YapEditorialPalette.ink)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Self.gap) {
                ForEach(Array(month.weeks.enumerated()), id: \.offset) { _, week in
                    HStack(spacing: Self.gap) {
                        ForEach(Array(week.enumerated()), id: \.offset) { _, day in
                            if let day {
                                cell(day, side: side)
                            } else {
                                Color.clear.frame(width: side, height: side)
                            }
                        }
                    }
                }
            }
        }
    }

    private func cell(_ day: String, side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let photo = photos[day]
        let canShow = timeline.canShow(day, today: today)
        let hasWords = photo == nil && timeline.hasSomething(on: day)
        let date = YapVibesDates.date(fromDayKey: day, calendar: .current) ?? Date()
        return Button { pick(day) } label: {
            ZStack {
                if let photo {
                    YapVisualThumbnail(moment: photo, side: side, cornerRadius: 10, showsDuration: false, detail: 2)
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: UnitPoint(x: 0.5, y: 0.4), endPoint: .bottom)
                        .clipShape(shape)
                } else if hasWords {
                    shape.fill(YapEditorialPalette.stage)
                }
            }
            .frame(width: side, height: side)
            .overlay(alignment: photo == nil ? .center : .bottomTrailing) {
                VStack(spacing: 3) {
                    Text(date.formatted(.dateTime.day()))
                        .font(.yap(photo == nil ? 15 : 13, .semibold, relativeTo: .subheadline, limit: 1.4).monospacedDigit())
                        .foregroundStyle(photo == nil ? YapEditorialPalette.ink : .white)
                    if hasWords {
                        Circle().fill(YapEditorialPalette.ink.opacity(0.5)).frame(width: 4, height: 4)
                    }
                }
                .padding(photo == nil ? 0 : 5)
            }
            .overlay {
                if day == selected {
                    shape.strokeBorder(YapEditorialPalette.ink, lineWidth: 2)
                } else if day == today {
                    shape.strokeBorder(YapEditorialPalette.accent, lineWidth: 1.5)
                }
            }
            .opacity(canShow ? 1 : 0.36)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!canShow)
        .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
        .accessibilityValue([day == today ? "Today" : nil, photo != nil ? "Has photos" : hasWords ? "Has moments" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(day == selected ? .isSelected : [])
        .accessibilityHidden(!canShow)
        .accessibilityIdentifier("ambient_month_day_\(day)")
    }
}
