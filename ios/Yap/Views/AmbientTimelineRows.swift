import SwiftUI
import YapCore

// The Ambient timeline's pieces: the day scrubber, and the rows that hang on the rail.

private struct YapFoundTurnKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// The line a search led to, while it is marked.
    var yapFoundTurn: UUID? {
        get { self[YapFoundTurnKey.self] }
        set { self[YapFoundTurnKey.self] = newValue }
    }
}

/// Where the marked line is on its day, from the top of the date down, so that the page knows what of
/// the day there is room for above it. `nil` with nothing marked, or not drawn yet.
struct YapFoundTurnPlaceKey: PreferenceKey {
    /// The coordinate space of the day.
    static let day = "ambient-day"
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = value ?? nextValue()
    }
}

/// Where things sit across a row of the rail: the time, the hairline, then what happened.
enum AmbientRailMetrics {
    /// The time gutter: "10:14a" in the monospaced face.
    static let gutter: CGFloat = 44
    /// The hairline's x, measured from the row's leading edge.
    static let railX: CGFloat = 52
    /// Where a row's content starts.
    static let contentX: CGFloat = 64
}

// MARK: - Day Scrubber

/// The day from left to right. Quiet is a dotted line, because nothing was saved in it; a
/// moment is a solid capsule, a meeting a muted one, a thing left open an ochre tick, and
/// while Yap is listening a pill marks now. Tapping a capsule brings its row up.
struct AmbientDayScrubber: View {
    let dayKey: String
    let items: [YapAmbientTimelineItem]
    let isLive: Bool
    var accent: Color = YapEditorialPalette.accent
    let onSelect: (String) -> Void

    /// How tall the strip is: the pill that marks now, the line, and the hours under it.
    static let height: CGFloat = 56
    private static let baselineY: CGFloat = 28
    private static let markHeight: CGFloat = 6
    /// A capsule is `markHeight` tall and is hit over this much.
    private static let hitHeight: CGFloat = 44

    private var range: ClosedRange<Date> {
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
            upperBase = max(upperBase, Date())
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
        GeometryReader { proxy in
            let range = range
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
                        .offset(x: x(hour), y: Self.baselineY + 5)
                    if major {
                        Text(YapEditorialFormat.hourLabel(hour))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .offset(x: min(max(0, x(hour) - 7), width - 22), y: Self.baselineY + 12)
                    }
                }

                // Not by the items' own ids: those are the rows' on the rail, and a page that scrolls to
                // one would find its mark here first, and stay where it is.
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    mark(item, x: x)
                }

                if isLive {
                    TimelineView(.everyMinute) { context in
                        nowPill(at: x(context.date), width: width)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("The day at a glance")
        .accessibilityIdentifier("ambient_day_scrubber")
    }

    @ViewBuilder
    private func mark(_ item: YapAmbientTimelineItem, x: (Date) -> CGFloat) -> some View {
        switch item {
        case .episode(let episode):
            let from = x(episode.start)
            let width = max(Self.markHeight, x(episode.end) - from)
            Button {
                onSelect(item.id)
            } label: {
                Capsule(style: .continuous)
                    .fill(accent)
                    .frame(width: width, height: Self.markHeight)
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
                    .offset(x: from + width / 2, y: Self.baselineY - 10)
                    .accessibilityHidden(true)
            }
        case .meeting(let meeting):
            let from = x(meeting.start)
            let width = max(Self.markHeight, x(meeting.end) - from)
            Button {
                onSelect(item.id)
            } label: {
                Capsule(style: .continuous)
                    .fill(YapEditorialPalette.ink.opacity(0.42))
                    .frame(width: width, height: Self.markHeight)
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
                .frame(width: Self.markHeight, height: Self.markHeight)
                .offset(x: x(moment.capturedAt) - Self.markHeight / 2, y: Self.baselineY - 11)
                .accessibilityHidden(true)
        case .saved(let card):
            // A square, where a photo taken in Yap is a circle.
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .strokeBorder(YapEditorialPalette.ink.opacity(0.5), lineWidth: 1)
                .frame(width: Self.markHeight, height: Self.markHeight)
                .offset(x: x(card.savedAt) - Self.markHeight / 2, y: Self.baselineY - 11)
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
struct AmbientRailRow: View {
    let item: YapAmbientTimelineItem
    let isExpanded: Bool
    let isPrivacyLocked: Bool
    /// The day's color, for the wash behind an opened moment.
    var wash: Color?
    /// `While at Office · Xcode · MediaViewer.swift`, when Trace knows. Never under Privacy Lock.
    var context: String?
    let onToggle: () -> Void
    let onOpenPhoto: (YapVisualMoment) -> Void
    let onOpenSaved: (YapShareTimelineCard) -> Void
    let onOpenMeeting: (YapAmbientMeetingMarker) -> Void
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.colorScheme) private var scheme
    @State private var deleteFailed = false

    var body: some View {
        switch item {
        case .episode(let episode):
            if isPrivacyLocked {
                frame(time: episode.start, mark: { lockMark }) {
                    lockedLine("Moment", detail: YapEditorialFormat.compactDuration(episode.durationSeconds))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("ambient_episode_locked")
            } else {
                episodeRow(episode)
            }
        case .visual(let moment):
            if isPrivacyLocked {
                frame(time: moment.capturedAt, mark: { lockMark }) {
                    lockedLine(moment.kind.displayLabel, detail: nil)
                }
                .accessibilityElement(children: .combine)
            } else {
                visualRow(moment)
            }
        case .saved(let card):
            if isPrivacyLocked || card.isRedacted {
                frame(time: card.savedAt, mark: { lockMark }) {
                    lockedLine(card.mediaKind.displayLabel, detail: nil)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("ambient_saved_locked")
            } else {
                savedRow(card)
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

    /// "Locked moment · 4m", after its time in the gutter. What locked it is said once, over
    /// the rail.
    private func lockedLine(_ what: String, detail: String?) -> some View {
        Text(["Locked \(what.lowercased())", detail].compactMap { $0 }.joined(separator: " · "))
            .font(.yap(14, relativeTo: .subheadline).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    // MARK: Moment

    private func episodeRow(_ episode: YapAmbientEpisode) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                frame(time: episode.start, mark: {
                    dot(episode.dominantMood.map { YapEditorialPalette.paperMood($0, scheme) } ?? Color.secondary)
                }) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(episode.headline)
                            .font(.yap(16, .semibold, relativeTo: .callout))
                            .tracking(-0.2)
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(isExpanded ? 4 : 2)
                            .multilineTextAlignment(.leading)
                            // Clear of the bookmark, which is a button of its own.
                            .padding(.trailing, 30)
                        if !isExpanded, !episode.preview.isEmpty {
                            Text(episode.preview)
                                .font(.yap(15, relativeTo: .subheadline))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        metaLine(episode)
                        if let context {
                            Text(context)
                                .font(.yap(12, relativeTo: .caption1))
                                .foregroundStyle(.tertiary)
                                .lineLimit(isExpanded ? 2 : 1)
                                .truncationMode(.middle)
                                .accessibilityIdentifier("ambient_trace_context")
                        }
                        ForEach(Array(episode.openLoops.prefix(isExpanded ? 3 : 1).enumerated()), id: \.offset) { _, loop in
                            openLoop(loop)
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
            .overlay(alignment: .topTrailing) { bookmarkToggle(episode) }

            if isExpanded {
                AmbientMomentDrawer(episode: episode, wash: wash, onToast: onToast)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
    }

    /// Whose voices, as dots of their colors, and how long: `●●● 4m · 3 speakers · Maya, You`.
    private func metaLine(_ episode: YapAmbientEpisode) -> some View {
        let tints = YapSpeakerPalette.tints(for: episode.speakers)
        return HStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(Array(episode.speakers.prefix(3).enumerated()), id: \.offset) { _, speaker in
                    Circle()
                        .fill(YapSpeakerPalette.tint(for: speaker, in: tints).fillColor)
                        .frame(width: 6, height: 6)
                }
            }
            .accessibilityHidden(true)
            Text(episode.metaLine)
                .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func openLoop(_ loop: String) -> some View {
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

    /// Bookmarked or not, and the way to change it, without opening the moment.
    private func bookmarkToggle(_ episode: YapAmbientEpisode) -> some View {
        let isBookmarked = !episode.bookmarks.isEmpty
        return Button {
            model.toggleBookmark(on: episode)
        } label: {
            Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                .font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.2))
                .foregroundStyle(isBookmarked ? AnyShapeStyle(YapEditorialPalette.ochre) : AnyShapeStyle(.tertiary))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The glyph, not its 44 pt, is what lines up with the page's margin.
        .padding(.trailing, -14)
        .accessibilityLabel("Bookmark")
        .accessibilityValue(isBookmarked ? "On" : "Off")
        .accessibilityAddTraits(isBookmarked ? .isSelected : [])
        .accessibilityIdentifier("ambient_row_bookmark")
    }

    @ViewBuilder
    private func episodeMenu(_ episode: YapAmbientEpisode) -> some View {
        Button {
            model.toggleBookmark(on: episode)
        } label: {
            Label(
                episode.bookmarks.isEmpty ? "Bookmark" : "Remove Bookmark",
                systemImage: episode.bookmarks.isEmpty ? "bookmark" : "bookmark.slash"
            )
        }
        Button {
            model.copyToClipboard(episode.shareableText)
            onToast("Copied")
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        ShareLink(item: episode.shareableText)
        YapSendInChatButton { await $0.draft(moment: episode) }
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
                    // A clip says on its picture how long it is.
                    YapDeckVisualThumb(moment: moment, width: 132, height: 99, radius: 9)
                        .yapMediaZoomSource(moment.id, group: "ambient", cornerRadius: 9)
                    VStack(alignment: .leading, spacing: 4) {
                        VibeFlowLayout(spacing: 6, lineSpacing: 4) {
                            YapEditorialTag(title: moment.kind.displayLabel, systemImage: moment.kind.symbolName)
                            if moment.useAsDayCover, moment.kind != .dayCover || !model.settings.useRealPhotoDayCovers {
                                YapVibesCoverMark(isShownInVibes: model.settings.useRealPhotoDayCovers)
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
                        } else if visual.readingIDs.contains(moment.id) {
                            Text("Reading text…")
                                .font(.yap(13, relativeTo: .footnote))
                                .foregroundStyle(.secondary)
                        }
                        if let status = moment.syncStatus(isPaired: model.sync.isPaired) {
                            Text(status)
                                .font(.yap(12, relativeTo: .caption1))
                                .foregroundStyle(.tertiary)
                                .accessibilityIdentifier("ambient_visual_sync")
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
                    if !model.settings.useRealPhotoDayCovers, !moment.useAsDayCover {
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
            if !moment.isLocked, !moment.isVideo {
                YapSendInChatButton { await $0.draft(visual: moment) }
            }
            Button(role: .destructive) {
                deleteFailed = !visual.delete(moment)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .yapDeleteFailure($deleteFailed) { visual.delete(moment) }
    }

    // MARK: Shared

    /// A photo, a link, a text or a PDF from another app (`YapSavedMomentDetailView`).
    private func savedRow(_ card: YapShareTimelineCard) -> some View {
        Button {
            onOpenSaved(card)
        } label: {
            frame(time: card.savedAt, mark: {
                dot(YapEditorialPalette.ink.opacity(0.55), size: 7, hollow: true)
            }) {
                YapSavedMomentRowContent(card: card)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows what was shared")
        .accessibilityIdentifier("ambient_saved_row")
        .contextMenu {
            if let url = card.url {
                Link(destination: url) {
                    Label("Open Link", systemImage: "arrow.up.right")
                }
            }
            if let text = card.copyText {
                Button {
                    model.copyToClipboard(text)
                    onToast("Copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            Button(role: .destructive) {
                if !YapShareInboxCoordinator.shared.delete(card.id) { onToast("Couldn't delete. Try again.") }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // MARK: Meeting

    /// The whole row leads to the meeting.
    private func meetingRow(_ meeting: YapAmbientMeetingMarker) -> some View {
        VStack(spacing: 0) {
            Button {
                onOpenMeeting(meeting)
            } label: {
                frame(time: meeting.start, mark: {
                    // A bar, not a dot: this stretch of the day was a meeting.
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(meeting.isRecording ? YapEditorialPalette.accent : YapEditorialPalette.ink.opacity(0.7))
                        .frame(width: 3, height: 14)
                        .background(YapEditorialPalette.canvas.frame(width: 9, height: 20))
                }) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(meeting.isRecording ? "Recording meeting" : "Recorded in meeting") · \(meeting.title)")
                                .font(.yap(15, .medium, relativeTo: .subheadline))
                                .foregroundStyle(YapEditorialPalette.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            HStack(spacing: 6) {
                                if meeting.isRecording {
                                    YapPulsingDot(size: 6)
                                }
                                Text(meeting.isRecording ? "Live now" : YapEditorialFormat.clock(meeting.durationSeconds))
                                    .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right")
                            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.2))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the meeting")
            .accessibilityIdentifier("ambient_meeting_open")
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
        AmbientRailBreak(time: gap.start) {
            AmbientQuietRule(label: gap.label)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(VibeFormat.duration(gap.durationSeconds)) quiet, nothing saved")
        .accessibilityIdentifier("ambient_quiet_row")
    }
}

// MARK: - Breaks in the Rail

/// A stretch with nothing in it, set into the rail where it began: its time in the gutter,
/// and what it was on a rule across the rest.
struct AmbientRailBreak<Rule: View>: View {
    let time: Date
    @ViewBuilder var rule: Rule

    var body: some View {
        HStack(spacing: 0) {
            Text(YapEditorialFormat.railTime(time))
                .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.2))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: AmbientRailMetrics.gutter, alignment: .trailing)
            rule
                .padding(.leading, AmbientRailMetrics.contentX - AmbientRailMetrics.gutter)
        }
    }
}

/// `──── 42m quiet · nothing saved ────`, drawn as `YapTimelineGapHairlineView` draws a gap
/// that Yap knows the reason for.
struct AmbientQuietRule: View {
    let label: String

    var body: some View {
        HStack(spacing: 10) {
            hairline
            Text(label)
                .font(.yap(11, relativeTo: .caption2, limit: 1.4).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)
            hairline
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var hairline: some View {
        Rectangle()
            .fill(YapEditorialPalette.hairline)
            .frame(minWidth: 12)
            .frame(height: 0.5)
    }
}

/// Why nothing was recorded for a while, set into the rail where it began.
struct AmbientRailGapRow: View {
    let gap: YapTimelineGapSpan

    var body: some View {
        AmbientRailBreak(time: gap.startDate) {
            YapTimelineGapHairlineView(gap: gap)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ambient_gap_row")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Moment Drawer

/// A moment opened where it sits on the rail, from margin to margin: its mood from start to
/// end along the top edge, every turn with who said it and when, and at the foot, where the
/// reading ends, what can be done with it.
struct AmbientMomentDrawer: View {
    let episode: YapAmbientEpisode
    var wash: Color?
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var tagger = YapShelfTaggerService.shared
    @Environment(\.yapFoundTurn) private var foundTurn

    var body: some View {
        let tints = YapSpeakerPalette.tints(for: episode.speakers)
        let topics = tagger.shelf.tags(for: episode.id)?.topics ?? []
        let bands = YapMoodRibbon.bands(turns: episode.turns, start: episode.start, end: episode.end)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(episode.turns.enumerated()), id: \.element.id) { index, turn in
                if index > 0 {
                    YapHairline(faint: true)
                }
                turnRow(turn, tint: YapSpeakerPalette.tint(for: turn.speaker, in: tints))
            }
            if !bands.isEmpty {
                YapMoodLegend(moods: bands.compactMap(\.mood))
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            }
            if !topics.isEmpty {
                VibeFlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(topics, id: \.self) { YapEditorialTag(title: $0) }
                }
                .padding(.top, 4)
                .padding(.bottom, 10)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("About \(topics.joined(separator: ", "))")
                .accessibilityIdentifier("ambient_moment_tags")
            }
            YapHairline()
            actions
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .background {
            // Opaque under its tint: the rail runs behind the card, and is not seen through it.
            shape.fill(YapEditorialPalette.canvas)
            shape.fill(YapEditorialPalette.stage)
            if let wash {
                shape.fill(wash.opacity(scheme == .dark ? 0.12 : 0.07))
            }
        }
        .overlay(alignment: .top) {
            if !bands.isEmpty {
                YapEditorialMoodRibbon(bands: bands, height: 3, tint: .paper)
            }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(YapEditorialPalette.faintHairline, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_moment_drawer")
    }

    private var actions: some View {
        HStack(spacing: 0) {
            Button {
                model.copyToClipboard(episode.shareableText)
                onToast("Copied")
            } label: {
                action("Copy", "doc.on.doc")
            }
            .accessibilityIdentifier("ambient_drawer_copy")
            Button {
                model.toggleBookmark(on: episode)
            } label: {
                action(
                    episode.bookmarks.isEmpty ? "Bookmark" : "Bookmarked",
                    episode.bookmarks.isEmpty ? "bookmark" : "bookmark.fill"
                )
            }
            .accessibilityIdentifier("ambient_drawer_bookmark")
            ShareLink(item: episode.shareableText) {
                action("Share", "square.and.arrow.up")
            }
            .accessibilityIdentifier("ambient_drawer_share")
        }
        .buttonStyle(YapQuietActionStyle(emphasized: true))
    }

    /// A third of the card's width and 44 pt tall, all of it the button.
    private func action(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 44)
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
                .font(.yap(16, relativeTo: .callout))
                .lineSpacing(2.5)
                .foregroundStyle(YapEditorialPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .yapSubtitle(for: turn)
            if turn.moodTag != nil || !turn.soundTags.isEmpty {
                YapTurnPills(turn: turn)
                    .padding(.top, 1)
            }
        }
        .padding(.vertical, 9)
        .background {
            // The line that was searched for, for a moment.
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(YapEditorialPalette.accent.opacity(foundTurn == turn.id ? 0.16 : 0))
                .padding(.horizontal, -6)
                .padding(.vertical, 2)
        }
        .background {
            if foundTurn == turn.id {
                GeometryReader { line in
                    Color.clear.preference(
                        key: YapFoundTurnPlaceKey.self, value: line.frame(in: .named(YapFoundTurnPlaceKey.day)).midY)
                }
            }
        }
        .id(turn.id)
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
