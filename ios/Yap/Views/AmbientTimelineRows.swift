import SwiftUI
import YapCore

// The Ambient timeline's pieces: the day scrubber, and the rows that hang on the rail.

/// Where things sit across a row of the rail: the time, the hairline, then what happened.
enum AmbientRailMetrics {
    /// The time gutter: "10:14a" in the monospaced face.
    static let gutter: CGFloat = 50
    /// The hairline's x, measured from the row's leading edge.
    static let railX: CGFloat = 60
    /// Where a row's content starts.
    static let contentX: CGFloat = 76
}

// MARK: - Day Scrubber

/// The day from left to right. Quiet is a dotted line, because nothing was saved in it; a
/// moment is a solid capsule, a meeting a muted one, a thing left open an ochre tick, and
/// while Yap is listening a pill marks now. Tapping a capsule brings its row up.
struct AmbientDayScrubber: View {
    /// What it is drawn from, and so when it is drawn again.
    struct Shown: Equatable {
        var day: YapAmbientDay
        var isLive: Bool
        var accent: Color
    }

    let dayKey: String
    let items: [YapAmbientTimelineItem]
    let isLive: Bool
    var accent: Color = YapEditorialPalette.accent
    let onSelect: (String) -> Void

    private static let baselineY: CGFloat = 16
    /// A capsule is 3.5 pt tall and is hit over this much.
    private static let hitHeight: CGFloat = 30

    private func range(at now: Date) -> ClosedRange<Date> {
        let calendar = Calendar.current
        let dayStart = YapVibesDates.date(fromDayKey: dayKey, calendar: calendar).map(calendar.startOfDay)
            ?? calendar.startOfDay(for: Date())
        let dayEnd = dayStart.addingTimeInterval(86_400)
        let real = items.filter { !$0.isQuiet }
        let eight = dayStart.addingTimeInterval(8 * 3600)
        var lower = min(real.map(\.start).min() ?? eight, eight)
        lower = max(dayStart, calendar.dateInterval(of: .hour, for: lower)?.start ?? lower)
        var upperBase = real.map(\.end).max() ?? dayStart.addingTimeInterval(18 * 3600)
        if calendar.isDateInToday(dayStart) {
            upperBase = max(upperBase, now)
        } else {
            upperBase = max(upperBase, dayStart.addingTimeInterval(18 * 3600))
        }
        var upper = min(calendar.dateInterval(of: .hour, for: upperBase)?.end ?? upperBase, dayEnd)
        if upper.timeIntervalSince(lower) < 3 * 3600 {
            upper = min(dayEnd, lower.addingTimeInterval(3 * 3600))
        }
        return lower...max(upper, lower.addingTimeInterval(3600))
    }

    var body: some View {
        // The scale ends with the hour it is, so while Yap listens it is drawn again as
        // the hour turns.
        YapTicker(
            anchor: Calendar.current.dateInterval(of: .hour, for: Date())?.start, interval: 3600, isRunning: isLive
        ) { now in
            scale(at: now)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("The day at a glance")
        .accessibilityIdentifier("ambient_day_scrubber")
    }

    private func scale(at now: Date) -> some View {
        GeometryReader { proxy in
            let range = range(at: now)
            let span = max(1, range.upperBound.timeIntervalSince(range.lowerBound))
            let width = proxy.size.width
            let x: (Date) -> CGFloat = { date in
                CGFloat(min(max(0, date.timeIntervalSince(range.lowerBound) / span), 1)) * width
            }
            let hours = Self.hours(in: range)
            // No more labels than fit without touching.
            let step = max(1, Int((Double(hours.count) * 34 / Double(max(1, width))).rounded(.up)))

            ZStack(alignment: .topLeading) {
                Path { path in
                    path.move(to: CGPoint(x: 0.5, y: Self.baselineY))
                    path.addLine(to: CGPoint(x: max(0.5, width - 0.5), y: Self.baselineY))
                }
                .stroke(
                    YapEditorialPalette.ink.opacity(0.28),
                    style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 4])
                )

                ForEach(Array(hours.enumerated()), id: \.offset) { index, hour in
                    let major = index % step == 0
                    Rectangle()
                        .fill(YapEditorialPalette.hairline)
                        .frame(width: 0.5, height: major ? 5 : 3)
                        .offset(x: x(hour), y: Self.baselineY + 3)
                    if major {
                        Text(YapEditorialFormat.hourLabel(hour))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .offset(x: min(max(0, x(hour) - 7), width - 22), y: Self.baselineY + 10)
                    }
                }

                ForEach(items) { item in
                    mark(item, x: x)
                }

                if isLive {
                    YapTicker(interval: 60) { now in
                        nowPill(at: x(now), width: width)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mark(_ item: YapAmbientTimelineItem, x: (Date) -> CGFloat) -> some View {
        switch item {
        case .episode(let episode):
            let from = x(episode.start)
            let width = max(4, x(episode.end) - from)
            Button {
                onSelect(item.id)
            } label: {
                Capsule(style: .continuous)
                    .fill(accent)
                    .frame(width: width, height: 3.5)
                    .frame(width: max(24, width + 8), height: Self.hitHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: from - (max(24, width + 8) - width) / 2, y: Self.baselineY - Self.hitHeight / 2)
            .accessibilityLabel("Moment at \(episode.start.formatted(date: .omitted, time: .shortened)), \(VibeFormat.duration(episode.durationSeconds))")
            .accessibilityHint("Shows it in the timeline")
            if !episode.openLoops.isEmpty {
                // Something left open in it: a tick above the line.
                Rectangle()
                    .fill(YapEditorialPalette.ochre)
                    .frame(width: 1.5, height: 5)
                    .offset(x: from + width / 2, y: Self.baselineY - 9)
                    .accessibilityHidden(true)
            }
        case .meeting(let meeting):
            let from = x(meeting.start)
            let width = max(4, x(meeting.end) - from)
            Button {
                onSelect(item.id)
            } label: {
                Capsule(style: .continuous)
                    .fill(YapEditorialPalette.ink.opacity(0.42))
                    .frame(width: width, height: 3.5)
                    .frame(width: max(24, width + 8), height: Self.hitHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: from - (max(24, width + 8) - width) / 2, y: Self.baselineY - Self.hitHeight / 2)
            .accessibilityLabel("Meeting \(meeting.title) at \(meeting.start.formatted(date: .omitted, time: .shortened))")
            .accessibilityHint("Shows it in the timeline")
        case .visual(let moment):
            Circle()
                .strokeBorder(YapEditorialPalette.ink.opacity(0.5), lineWidth: 1)
                .frame(width: 5, height: 5)
                .offset(x: x(moment.capturedAt) - 2.5, y: Self.baselineY - 9)
                .accessibilityHidden(true)
        case .bookmark, .quiet:
            EmptyView()
        }
    }

    private func nowPill(at position: CGFloat, width: CGFloat) -> some View {
        Text("Now")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(YapEditorialPalette.accentInk)
            .padding(.horizontal, 6)
            .frame(height: 16)
            .background(YapEditorialPalette.accent, in: Capsule())
            .fixedSize()
            .offset(x: min(max(0, position - 16), max(0, width - 34)), y: Self.baselineY - 26)
            .accessibilityHidden(true)
    }

    private static func hours(in range: ClosedRange<Date>) -> [Date] {
        var out: [Date] = []
        var cursor = range.lowerBound
        while cursor <= range.upperBound, out.count < 26 {
            out.append(cursor)
            cursor = cursor.addingTimeInterval(3600)
        }
        return out
    }
}

// MARK: - Rail Row

/// One thing on the rail: when it was, its mark on the hairline, and what it is.
///
/// It observes nothing: what it shows is `shown`, and it is drawn again when that changes
/// (`YapStable`). The model is only there to be asked to do things.
struct AmbientRailRow: View {
    struct Shown: Equatable {
        var item: YapAmbientTimelineItem
        var isExpanded: Bool
        var isPrivacyLocked: Bool
        /// The day's color, for the wash behind an opened moment.
        var wash: Color?
        /// The photo's text is still being read.
        var isReadingText: Bool
        /// "Real-Photo Day Covers" is on.
        var showsPhotoCovers: Bool
    }

    let shown: Shown
    let model: YapAppModel
    let onToggle: () -> Void
    let onOpenPhoto: (YapVisualMoment) -> Void
    let onOpenMeeting: (YapAmbientMeetingMarker) -> Void
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var scheme

    private var item: YapAmbientTimelineItem { shown.item }
    private var isExpanded: Bool { shown.isExpanded }
    private var isPrivacyLocked: Bool { shown.isPrivacyLocked }
    private var wash: Color? { shown.wash }
    private var visual: YapVisualCaptureService { .shared }

    var body: some View {
        switch item {
        case .episode(let episode):
            if isPrivacyLocked {
                frame(time: episode.start, mark: { lockMark }) {
                    lockedLine("Moment", detail: YapEditorialFormat.compactDuration(episode.durationSeconds))
                }
                .accessibilityIdentifier("ambient_episode_locked")
            } else {
                episodeRow(episode)
            }
        case .visual(let moment):
            if isPrivacyLocked {
                frame(time: moment.capturedAt, mark: { lockMark }) {
                    lockedLine(moment.kind.displayLabel, detail: nil)
                }
            } else {
                visualRow(moment)
            }
        case .meeting(let meeting):
            meetingRow(meeting)
        case .bookmark(let bookmark):
            bookmarkRow(bookmark)
        case .quiet(let gap):
            quietRow(gap)
        }
    }

    /// The time in the gutter, the mark centered on the rail, the content beside it.
    private func frame<Mark: View, Content: View>(
        time: Date?,
        @ViewBuilder mark: () -> Mark,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(time.map { YapEditorialFormat.railTime($0) } ?? "")
                .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.2))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: AmbientRailMetrics.gutter, alignment: .trailing)
            mark()
                .frame(width: (AmbientRailMetrics.railX - AmbientRailMetrics.gutter) * 2)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                .accessibilityHidden(true)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, AmbientRailMetrics.contentX - AmbientRailMetrics.railX * 2 + AmbientRailMetrics.gutter)
        }
        .padding(.vertical, 11)
    }

    /// A dot that hides the hairline behind it, so the rail reads as passing through.
    private func dot(_ color: Color, size: CGFloat = 7, hollow: Bool = false) -> some View {
        ZStack {
            Circle().fill(YapEditorialPalette.canvas).frame(width: size + 6, height: size + 6)
            if hollow {
                Circle().strokeBorder(color, lineWidth: 1.5).frame(width: size, height: size)
            } else {
                Circle().fill(color).frame(width: size, height: size)
            }
        }
    }

    private var lockMark: some View {
        ZStack {
            Circle().fill(YapEditorialPalette.canvas).frame(width: 16, height: 16)
            Image(systemName: "lock.fill")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func lockedLine(_ what: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Locked \(what.lowercased())")
                .font(.yap(15, .semibold, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
            Text(detail.map { "\($0) · Hidden by Privacy Lock" } ?? "Hidden by Privacy Lock")
                .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Moment

    private func episodeRow(_ episode: YapAmbientEpisode) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                frame(time: episode.start, mark: {
                    dot(episode.dominantMood.map { YapEditorialPalette.paperMood($0, scheme) } ?? Color.secondary)
                }) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(episode.headline)
                                .font(.yap(15, .semibold, relativeTo: .subheadline))
                                .tracking(-0.2)
                                .foregroundStyle(YapEditorialPalette.ink)
                                .lineLimit(isExpanded ? 4 : 2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !episode.bookmarks.isEmpty {
                                Image(systemName: "bookmark.fill")
                                    .font(.yap(11, relativeTo: .caption2, limit: 1.2))
                                    .foregroundStyle(YapEditorialPalette.ochre)
                                    .accessibilityLabel("Bookmarked")
                            }
                            Image(systemName: "chevron.down")
                                .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                                .accessibilityHidden(true)
                        }
                        Text(episode.metaLine)
                            .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !isExpanded, !episode.preview.isEmpty {
                            Text(episode.preview)
                                .font(.yap(14, relativeTo: .subheadline))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        ForEach(Array(episode.openLoops.prefix(isExpanded ? 3 : 1).enumerated()), id: \.offset) { _, loop in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Circle()
                                    .strokeBorder(YapEditorialPalette.ochre, lineWidth: 1.5)
                                    .frame(width: 9, height: 9)
                                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
                                    .accessibilityHidden(true)
                                Text(loop)
                                    .font(.yap(13, .medium, relativeTo: .footnote))
                                    .foregroundStyle(YapEditorialPalette.ochre)
                                    .lineLimit(isExpanded ? 3 : 1)
                                    .multilineTextAlignment(.leading)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Open: \(loop)")
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isExpanded ? "Closes the moment" : "Opens the moment")
            .accessibilityAddTraits(isExpanded ? .isSelected : [])
            .accessibilityIdentifier("ambient_episode_row")
            .contextMenu { episodeMenu(episode) }

            if isExpanded {
                AmbientMomentDrawer(episode: episode, wash: wash, model: model, onToast: onToast)
                    .padding(.leading, AmbientRailMetrics.contentX - 10)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func episodeMenu(_ episode: YapAmbientEpisode) -> some View {
        Button {
            model.copyToClipboard(episode.shareableText)
            onToast("Copied")
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        ShareLink(item: episode.shareableText)
        Button(role: .destructive) {
            model.deleteTurns(episode.turns)
        } label: {
            Label("Delete Moment", systemImage: "trash")
        }
    }

    // MARK: Photo

    private func visualRow(_ moment: YapVisualMoment) -> some View {
        Button {
            onOpenPhoto(moment)
        } label: {
            frame(time: moment.capturedAt, mark: {
                dot(YapEditorialPalette.ink.opacity(0.55), size: 7, hollow: true)
            }) {
                HStack(alignment: .top, spacing: 10) {
                    YapVisualThumbnail(moment: moment, side: 56, cornerRadius: 9)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            YapEditorialTag(title: moment.kind.displayLabel, systemImage: moment.kind.symbolName)
                            if moment.useAsDayCover, moment.kind != .dayCover || !shown.showsPhotoCovers {
                                YapVibesCoverMark(isShownInVibes: shown.showsPhotoCovers)
                            }
                        }
                        if let caption = moment.trimmedCaption {
                            Text(caption)
                                .font(.yap(15, relativeTo: .subheadline))
                                .foregroundStyle(YapEditorialPalette.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .accessibilityIdentifier("ambient_visual_caption")
                        }
                        if let text = moment.trimmedOCRText {
                            Text(YapVisualOCRText.preview(text))
                                .font(.yap(13, relativeTo: .footnote))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .accessibilityIdentifier("ambient_visual_ocr")
                        } else if shown.isReadingText {
                            Text("Reading text…")
                                .font(.yap(13, relativeTo: .footnote))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the photo")
        .accessibilityIdentifier("ambient_visual_row")
        .contextMenu {
            Button {
                YapHaptics.light()
                visual.setDayCover(moment, !moment.useAsDayCover)
            } label: {
                Label {
                    Text(moment.useAsDayCover ? "Remove as Vibes Cover" : "Set as Vibes Cover")
                    // The choice is kept, and Vibes does not show it while the switch is off.
                    if !shown.showsPhotoCovers, !moment.useAsDayCover {
                        Text(YapPhotoCoverCopy.offNote)
                    }
                } icon: {
                    Image(systemName: moment.useAsDayCover ? "minus.circle" : "sparkles")
                }
            }
            .accessibilityIdentifier("ambient_visual_cover_action")
            if let text = [moment.trimmedCaption, moment.trimmedOCRText].compactMap({ $0 }).joined(separator: "\n\n").nilIfEmpty {
                Button {
                    model.copyToClipboard(text)
                    onToast("Copied")
                } label: {
                    Label("Copy Text", systemImage: "doc.on.doc")
                }
            }
            Button(role: .destructive) {
                visual.delete(moment)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // MARK: Meeting

    private func meetingRow(_ meeting: YapAmbientMeetingMarker) -> some View {
        frame(time: meeting.start, mark: {
            // A bar, not a dot: this stretch of the day was a meeting.
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(meeting.isRecording ? YapEditorialPalette.accent : YapEditorialPalette.ink.opacity(0.7))
                .frame(width: 3, height: 14)
                .background(YapEditorialPalette.canvas.frame(width: 9, height: 20))
        }) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(meeting.isRecording ? "Recording meeting" : "Recorded in meeting") · \(meeting.title)")
                        .font(.yap(14, .medium, relativeTo: .subheadline))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(meeting.isRecording
                        ? "Live now"
                        : YapEditorialFormat.clock(meeting.durationSeconds))
                        .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    onOpenMeeting(meeting)
                } label: {
                    HStack(spacing: 3) {
                        Text("Open")
                        Image(systemName: "arrow.right").imageScale(.small)
                    }
                }
                .buttonStyle(YapQuietActionStyle(emphasized: true))
                .accessibilityLabel("Open \(meeting.title)")
                .accessibilityIdentifier("ambient_meeting_open")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_meeting_row")
    }

    // MARK: Mark & Quiet

    private func bookmarkRow(_ bookmark: YapMomentBookmark) -> some View {
        frame(time: bookmark.timestamp, mark: {
            ZStack {
                Circle().fill(YapEditorialPalette.canvas).frame(width: 16, height: 16)
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(YapEditorialPalette.ochre)
            }
        }) {
            Text("Marked at \(bookmark.offsetLabel)")
                .font(.yap(14, .medium, relativeTo: .subheadline).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ambient_bookmark_row")
        .contextMenu {
            Button(role: .destructive) {
                model.deleteBookmark(bookmark)
            } label: {
                Label("Remove Bookmark", systemImage: "bookmark.slash")
            }
        }
    }

    private func quietRow(_ gap: YapAmbientQuietGap) -> some View {
        frame(time: nil, mark: { Color.clear.frame(height: 1) }) {
            Text("· · ·  \(gap.label)")
                .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, -4)
        .accessibilityLabel("\(VibeFormat.duration(gap.durationSeconds)) quiet, nothing saved")
        .accessibilityIdentifier("ambient_quiet_row")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Moment Drawer

/// A moment opened where it sits on the rail: what can be done with it, its mood from start
/// to end, and every turn with who said it and when.
struct AmbientMomentDrawer: View {
    let episode: YapAmbientEpisode
    var wash: Color?
    let model: YapAppModel
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tints = YapSpeakerPalette.tints(for: episode.speakers)
        let bands = YapMoodRibbon.bands(turns: episode.turns, start: episode.start, end: episode.end)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                Button {
                    model.copyToClipboard(episode.shareableText)
                    onToast("Copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("ambient_drawer_copy")
                Button {
                    model.toggleBookmark(on: episode)
                } label: {
                    Label(
                        episode.bookmarks.isEmpty ? "Bookmark" : "Bookmarked",
                        systemImage: episode.bookmarks.isEmpty ? "bookmark" : "bookmark.fill"
                    )
                }
                .accessibilityIdentifier("ambient_drawer_bookmark")
                ShareLink(item: episode.shareableText) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Spacer(minLength: 0)
            }
            .buttonStyle(YapQuietActionStyle(emphasized: true))

            if !bands.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    YapEditorialMoodRibbon(bands: bands, height: 4, tint: .paper)
                    YapMoodLegend(moods: bands.compactMap(\.mood))
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(episode.turns.enumerated()), id: \.element.id) { index, turn in
                    if index > 0 {
                        YapHairline(faint: true)
                    }
                    turnRow(turn, tint: YapSpeakerPalette.tint(for: turn.speaker, in: tints))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 2)
        .padding(.bottom, 6)
        .background {
            shape.fill(YapEditorialPalette.stage)
            if let wash {
                shape.fill(wash.opacity(scheme == .dark ? 0.12 : 0.07))
            }
        }
        .overlay { shape.strokeBorder(YapEditorialPalette.faintHairline, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_moment_drawer")
    }

    private func turnRow(_ turn: YapTranscriptTurn, tint: YapSpeakerTint) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(tint.fillColor)
                    .frame(width: 6, height: 6)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                    .accessibilityHidden(true)
                Text(turn.speaker)
                    .font(.yap(13, .semibold, relativeTo: .footnote))
                    .foregroundStyle(tint.textColor(scheme))
                Text(YapEditorialFormat.railTime(turn.timestamp))
                    .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.25))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            Text(turn.text)
                .font(.yap(15, relativeTo: .subheadline))
                .lineSpacing(2.5)
                .foregroundStyle(YapEditorialPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if turn.moodTag != nil || !turn.soundTags.isEmpty {
                YapTurnPills(turn: turn)
                    .padding(.top, 1)
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ambient_turn_row")
        .contextMenu {
            Button {
                model.copyToClipboard(turn.text)
                onToast("Copied")
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            ShareLink(item: "\(turn.speaker): \(turn.text)")
            Button(role: .destructive) {
                model.deleteTurn(turn)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

// MARK: - Mood & Sound Pills

/// The mood read off a turn and the sounds heard with it, as small capsules under the
/// text. Deliberately quiet: a soft fill, secondary text, no color.
struct YapTurnPills: View {
    let turn: YapTranscriptTurn

    var body: some View {
        VibeFlowLayout(spacing: 6, lineSpacing: 6) {
            if let mood = turn.moodTag {
                YapEditorialTag(title: mood.displayLabel, systemImage: mood.symbolName)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(moodAccessibilityLabel(mood))
                    .accessibilityIdentifier("ambient_mood_pill")
            }
            ForEach(turn.soundTags) { tag in
                YapEditorialTag(title: tag.displayLabel, systemImage: tag.symbolName)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(tag.isAcoustic ? "Sound: \(tag.displayLabel)" : tag.displayLabel)
                    .accessibilityIdentifier(tag.isAcoustic ? "ambient_sound_pill" : "ambient_tag_pill")
            }
        }
    }

    private func moodAccessibilityLabel(_ mood: YapMoodTag) -> String {
        guard let confidence = turn.moodConfidence else { return "Mood: \(mood.displayLabel)" }
        return "Mood: \(mood.displayLabel), \(Int((confidence * 100).rounded())) percent sure"
    }
}
