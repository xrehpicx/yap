import SwiftUI
import YapCore

// The Ambient timeline's pieces: the day ribbon, and the cards a day is made of.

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

private extension Date {
    /// `8:05 AM`, as the iPhone is set to write it.
    var journalTime: String { formatted(date: .omitted, time: .shortened) }
}

// MARK: - Day Ribbon

/// A long day from left to right, between its first hour and its last: moments in the day's color,
/// meetings in ink, photos as dots. A tap brings up the nearest of them.
struct AmbientDayScrubber: View {
    let dayKey: String
    let items: [YapAmbientTimelineItem]
    let isLive: Bool
    var accent: Color = YapEditorialPalette.accent
    let onSelect: (String) -> Void

    /// A day with fewer things in it is two swipes long, and needs no map.
    static let worthwhile = 8
    static let height: CGFloat = 44
    private static let trackHeight: CGFloat = 4

    private var range: ClosedRange<Date> {
        let calendar = Calendar.current
        let real = items.filter { !$0.isQuiet }
        let first = real.map(\.start).min() ?? Date()
        let last = max(first, real.map(\.end).max() ?? first)
        let lower = calendar.dateInterval(of: .hour, for: first)?.start ?? first
        // What went on after midnight is at the end of its day.
        let midnight = calendar.dateInterval(of: .day, for: first)?.end ?? last
        let upper = min(midnight, isLive ? max(last, Date()) : calendar.dateInterval(of: .hour, for: last)?.end ?? last)
        return lower...max(upper, lower.addingTimeInterval(3600))
    }

    var body: some View {
        let range = range
        HStack(spacing: 10) {
            label(range.lowerBound.formatted(.dateTime.hour()))
            track(range)
            if isLive {
                HStack(spacing: 4) {
                    Circle().fill(YapEditorialPalette.accent).frame(width: 6, height: 6)
                    label("Now")
                }
            } else {
                label(range.upperBound.formatted(.dateTime.hour()))
            }
        }
        .frame(height: Self.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("The day at a glance")
        .accessibilityIdentifier("ambient_day_scrubber")
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.yap(12, relativeTo: .caption1, limit: 1.4).monospacedDigit())
            .foregroundStyle(YapEditorialPalette.ink2)
            .fixedSize()
            .accessibilityHidden(true)
    }

    private func track(_ range: ClosedRange<Date>) -> some View {
        GeometryReader { proxy in
            let span = max(1, range.upperBound.timeIntervalSince(range.lowerBound))
            let width = proxy.size.width
            let x: (Date) -> CGFloat = { date in
                CGFloat(min(max(0, date.timeIntervalSince(range.lowerBound) / span), 1)) * width
            }
            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(YapEditorialPalette.ink.opacity(0.1))
                    .frame(height: Self.trackHeight)
                    .offset(y: (Self.height - Self.trackHeight) / 2)
                // Not by the items' own ids: those are the cards', and a page that scrolls to one would
                // find its mark here first, and stay where it is.
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    mark(item, x: x)
                }
            }
            .contentShape(Rectangle())
            // The marks are too thin for a finger: wherever it lands, the nearest is meant.
            .gesture(SpatialTapGesture().onEnded { tap in
                let at = range.lowerBound.addingTimeInterval(Double(tap.location.x / max(1, width)) * span)
                if let nearest = items.lazy.filter({ !$0.isQuiet }).min(by: { Self.distance($0, at) < Self.distance($1, at) }) {
                    onSelect(nearest.id)
                }
            })
        }
    }

    private static func distance(_ item: YapAmbientTimelineItem, _ date: Date) -> TimeInterval {
        max(0, item.start.timeIntervalSince(date), date.timeIntervalSince(item.end))
    }

    @ViewBuilder
    private func mark(_ item: YapAmbientTimelineItem, x: (Date) -> CGFloat) -> some View {
        switch item {
        case .episode(let episode):
            stretch(item, x: x, color: accent)
                .accessibilityLabel("Moment at \(episode.start.journalTime), \(VibeFormat.duration(episode.durationSeconds))")
        case .meeting(let meeting):
            stretch(item, x: x, color: YapEditorialPalette.ink.opacity(0.45))
                .accessibilityLabel("Meeting \(meeting.title) at \(meeting.start.journalTime)")
        case .visual, .saved:
            Circle()
                .fill(YapEditorialPalette.ink.opacity(0.7))
                .frame(width: Self.trackHeight, height: Self.trackHeight)
                .offset(x: x(item.start) - Self.trackHeight / 2, y: (Self.height - Self.trackHeight) / 2)
                .accessibilityHidden(true)
        case .bookmark, .quiet:
            EmptyView()
        }
    }

    private func stretch(_ item: YapAmbientTimelineItem, x: (Date) -> CGFloat, color: Color) -> some View {
        let from = x(item.start)
        return Capsule()
            .fill(color)
            .frame(width: max(Self.trackHeight, x(item.end) - from), height: Self.trackHeight)
            .frame(height: Self.height)
            .offset(x: from)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Shows it in the timeline")
            .accessibilityAction { onSelect(item.id) }
    }
}

// MARK: - Block

/// One block of the day. The page passes nothing private under Privacy Lock, and this refuses it all
/// the same: of what it is given then, only a meeting is drawn.
struct AmbientRailRow: View {
    let block: YapAmbientJournalBlock
    let isExpanded: Bool
    let isPrivacyLocked: Bool
    /// The day's color, for the wash over an opened moment.
    var wash: Color?
    /// `While at Office · Xcode · MediaViewer.swift`, when Trace knows. Never under Privacy Lock.
    var context: String?
    let onToggle: () -> Void
    let onOpenPhoto: (YapVisualMoment) -> Void
    let onOpenSaved: (YapShareTimelineCard) -> Void
    let onOpenMeeting: (YapAmbientMeetingMarker) -> Void
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        switch block {
        case .interlude(let interlude):
            if !isPrivacyLocked {
                AmbientInterludeView(interlude: interlude)
                    .accessibilityIdentifier(interlude.isQuiet ? "ambient_quiet_row" : "ambient_gap_row")
                    .padding(.top, 4)
                    .padding(.bottom, 14)
            }
        case .trace(let row):
            if !isPrivacyLocked { AmbientTraceRowView(row: row) }
        case .photos(let moments) where moments.count > 1:
            if !isPrivacyLocked { photos(moments) }
        case .moment, .photos, .meeting, .saved, .mark:
            if let item = block.item { card(item) }
        }
    }

    @ViewBuilder
    private func card(_ item: YapAmbientTimelineItem) -> some View {
        switch item {
        case .episode(let episode):
            if isPrivacyLocked {
                EmptyView()
            } else {
                AmbientMomentCard(
                    episode: episode, isExpanded: isExpanded, wash: wash, context: context, onToggle: onToggle, onToast: onToast
                )
                .padding(.bottom, 10)
            }
        case .visual(let moment):
            if isPrivacyLocked {
                EmptyView()
            } else {
                visualRow(moment)
            }
        case .saved(let card):
            if isPrivacyLocked || card.isRedacted {
                EmptyView()
            } else {
                savedRow(card)
            }
        case .meeting(let meeting):
            AmbientMeetingCard(meeting: meeting, isPrivacyLocked: isPrivacyLocked) { onOpenMeeting(meeting) }
                .padding(.bottom, 10)
        case .bookmark(let bookmark):
            if isPrivacyLocked {
                EmptyView()
            } else {
                bookmarkRow(bookmark)
            }
        // In an interlude, when it is worth saying.
        case .quiet:
            EmptyView()
        }
    }

    private func visualRow(_ moment: YapVisualMoment) -> some View { photos([moment]) }

    private func photos(_ moments: [YapVisualMoment]) -> some View {
        AmbientPhotosCard(moments: moments, onOpen: onOpenPhoto, onToast: onToast)
            .padding(.bottom, 10)
    }

    // MARK: Shared

    /// A photo, a link, a text or a PDF from another app (`YapSavedMomentDetailView`).
    private func savedRow(_ card: YapShareTimelineCard) -> some View {
        Button {
            onOpenSaved(card)
        } label: {
            YapSavedMomentRowContent(card: card)
                .padding(16)
                .ambientJournalCard()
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
                    if model.copyUnlessLocked(text) { onToast("Copied") }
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
        .padding(.bottom, 10)
    }

    // MARK: Mark

    /// A mark with nothing said around it.
    private func bookmarkRow(_ bookmark: YapMomentBookmark) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "bookmark.fill")
                .foregroundStyle(YapEditorialPalette.ochre)
                .accessibilityHidden(true)
            Text("Marked at \(bookmark.timestamp.journalTime)")
                .foregroundStyle(YapEditorialPalette.ink2)
        }
        .font(YapJournalType.meta)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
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
        .padding(.bottom, 10)
    }
}

// MARK: - Meeting

/// A meeting is recorded, read and played on pages of its own. This leads to it.
private struct AmbientMeetingCard: View {
    let meeting: YapAmbientMeetingMarker
    let isPrivacyLocked: Bool
    let onOpen: () -> Void

    @EnvironmentObject private var library: YapEditorialLibraryModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    if !isPrivacyLocked, !typeSize.isAccessibilitySize {
                        if let entry = library.entry(meeting.id) {
                            YapEditorialCoverSleeve(meeting: entry, style: .crispThumb)
                        } else {
                            YapEditorialCoverSleeve(seed: meeting.id, title: meeting.title, glyph: "person.2.fill")
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(meeting.title)
                            .font(YapJournalType.headline)
                            .tracking(-0.2)
                            .foregroundStyle(YapEditorialPalette.ink)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        HStack(spacing: 6) {
                            if meeting.isRecording { YapPulsingDot(size: 6) }
                            Text(meeting.isRecording
                                ? "Recording now"
                                : "Meeting · \(YapEditorialFormat.duration(meeting.durationSeconds)) · \(meeting.start.journalTime)")
                                .font(YapJournalType.meta)
                                .foregroundStyle(YapEditorialPalette.ink2)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.4))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(16)
                .ambientJournalCard()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the meeting")
            .accessibilityIdentifier("ambient_meeting_open")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_meeting_row")
    }
}

// MARK: - Photos

/// Photos and clips taken close together: the pictures as wide as the page, and under them what there
/// is to say. Their shapes are fixed (`YapPhotoCollage`).
private struct AmbientPhotosCard: View {
    /// Oldest first, never empty.
    let moments: [YapVisualMoment]
    let onOpen: (YapVisualMoment) -> Void
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AmbientMediaFrame(aspect: YapPhotoCollage.aspect(count: moments.count)) {
                GeometryReader { proxy in
                    let tiles = YapPhotoCollage.tiles(count: moments.count, in: proxy.size)
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(zip(moments, tiles).enumerated()), id: \.element.0.id) { index, tile in
                            AmbientPhotoTile(
                                moment: tile.0, size: tile.1.size, position: (index + 1, moments.count),
                                hidden: index == tiles.count - 1 ? Array(moments.dropFirst(tiles.count)) : [],
                                onOpen: onOpen, onToast: onToast
                            )
                            .offset(x: tile.1.minX, y: tile.1.minY)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: AmbientJournalCard.radius - 4, style: .continuous))
            .padding(4)
            words
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
        .ambientJournalCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_photos")
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let caption {
                Text(caption)
                    .font(YapJournalType.excerpt)
                    .lineSpacing(2)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
                    .accessibilityIdentifier("ambient_visual_caption")
            } else if let text {
                Text(text)
                    .font(YapJournalType.excerpt)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    .accessibilityIdentifier("ambient_visual_ocr")
            } else if moments.count == 1, visual.readingIDs.contains(moments[0].id) {
                Text("Reading text…")
                    .font(YapJournalType.excerpt)
                    .foregroundStyle(YapEditorialPalette.ink2)
            }
            VibeFlowLayout(spacing: 5, lineSpacing: 2) {
                Text(time)
                if let kind { Text("· \(kind)") }
                if let status = moments.lazy.compactMap({ $0.syncStatus(isPaired: model.sync.isPaired) }).first {
                    Text("· \(status)")
                        .accessibilityIdentifier("ambient_visual_sync")
                }
                if hasCover {
                    HStack(spacing: 4) {
                        Text("·")
                        Image(systemName: model.settings.useRealPhotoDayCovers ? "sparkles" : "eye.slash").imageScale(.small)
                        Text(YapPhotoCoverCopy.mark(useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers))
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(YapPhotoCoverCopy.markAccessibilityLabel(useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers))
                    .accessibilityIdentifier("visual_cover_mark")
                }
            }
            .font(YapJournalType.meta)
            .foregroundStyle(YapEditorialPalette.ink2)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Of a group only when one photo has one: two would not say which is whose.
    private var caption: String? {
        let captions = moments.filter { !$0.isLocked }.compactMap(\.trimmedCaption)
        return captions.count == 1 ? captions[0] : nil
    }

    /// The first line of a whiteboard or a slide.
    private var text: String? {
        guard moments.count == 1, !moments[0].isLocked, moments[0].kind.isMeetingMaterial else { return nil }
        return moments[0].trimmedOCRText.map { YapVisualOCRText.preview($0, lines: 1) }
    }

    private var time: String {
        guard let first = moments.first?.capturedAt, let last = moments.last?.capturedAt else { return "" }
        guard first < last, first.journalTime != last.journalTime else { return first.journalTime }
        return (first..<last).formatted(date: .omitted, time: .shortened)
    }

    /// Only when it says more than the picture does, and is true of all of them.
    private var kind: String? {
        guard let kind = moments.first?.kind, kind.isMeetingMaterial, moments.allSatisfy({ $0.kind == kind && !$0.isLocked }) else { return nil }
        return kind.displayLabel
    }

    private var hasCover: Bool {
        moments.contains { $0.useAsDayCover && ($0.kind != .dayCover || !model.settings.useRealPhotoDayCovers) }
    }
}

/// As wide as the page and as high as `aspect` makes it, up to what still leaves some of the page to be
/// seen on an iPad.
private struct AmbientMediaFrame: Layout {
    let aspect: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 350, height: 0)).width
        guard width.isFinite else { return CGSize(width: 350, height: 350 / aspect) }
        return CGSize(width: width, height: min(width / aspect, 480))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// One photo of a group: a button of its own, with its own menu, that the viewer grows out of.
private struct AmbientPhotoTile: View {
    let moment: YapVisualMoment
    let size: CGSize
    /// Which it is, and of how many.
    let position: (Int, Int)
    /// The ones there is no room for. They grow out of this one and go back into it.
    let hidden: [YapVisualMoment]
    let onOpen: (YapVisualMoment) -> Void
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var deleteFailed = false

    var body: some View {
        Button {
            onOpen(moment)
        } label: {
            YapDeckVisualThumb(moment: moment, width: size.width, height: size.height, radius: 0, showsDuration: false, isJournal: true)
                .overlay(alignment: .bottomTrailing) {
                    if hidden.isEmpty, !moment.isLocked, let video = moment.video { duration(video) }
                }
                .overlay {
                    if !hidden.isEmpty {
                        Color.black.opacity(0.45)
                        Text("+\(hidden.count)")
                            .font(.yap(22, .semibold, relativeTo: .title2, limit: 1.6))
                            .foregroundStyle(.white)
                    }
                }
                .yapMediaZoomSource(moment.id, group: "ambient", cornerRadius: position.1 == 1 ? AmbientJournalCard.radius - 4 : 0)
                .background {
                    ForEach(hidden) { Color.clear.yapMediaZoomSource($0.id, group: "ambient", cornerRadius: 0) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(moment.isVideo ? "Shows the clip" : "Shows the photo")
        .accessibilityIdentifier("ambient_visual_row")
        .contextMenu { menu }
        .yapDeleteFailure($deleteFailed) { visual.delete(moment) }
    }

    private func duration(_ video: YapVisualVideo) -> some View {
        HStack(spacing: 4) {
            Image(systemName: video.hasAudio ? "play.fill" : "speaker.slash.fill").font(.system(size: 9, weight: .bold))
            Text(video.durationLabel).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.6), in: Capsule())
        .padding(8)
    }

    /// "Photo 2 of 5, 8:07 AM, *caption*".
    private var label: String {
        var parts = [position.1 > 1 ? "\(moment.displayLabel) \(position.0) of \(position.1)" : moment.displayLabel, moment.capturedAt.journalTime]
        if moment.isLocked {
            parts.append("Locked")
        } else {
            if let video = moment.video { parts.append(video.durationLabel) }
            if let caption = moment.trimmedCaption { parts.append(caption) }
        }
        if !hidden.isEmpty { parts.append("\(hidden.count) more") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var menu: some View {
        // A day's cover is a picture, and not one behind a lock.
        if !moment.isLocked, !moment.isVideo {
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
        }
        let text = moment.isLocked ? "" : [moment.trimmedCaption, moment.trimmedOCRText].compactMap { $0 }.joined(separator: "\n\n")
        if !text.isEmpty {
            Button {
                if model.copyUnlessLocked(text) { onToast("Copied") }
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
}

// MARK: - Moment

/// What was said in one stretch. Closed, its headline and who was there; a tap on it opens the
/// transcript in the same card, and what can be done with it at the foot.
struct AmbientMomentCard: View {
    let episode: YapAmbientEpisode
    let isExpanded: Bool
    var wash: Color?
    var context: String?
    let onToggle: () -> Void
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isMarked: Bool { !episode.bookmarks.isEmpty }
    private var isLarge: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                header
                    .padding(16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(isMarked ? "Bookmarked" : "")
            .accessibilityHint(isExpanded ? "Closes the moment" : "Opens the moment")
            .accessibilityAddTraits(isExpanded ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, onToggle)
            .accessibilityAction(named: isMarked ? "Remove Bookmark" : "Bookmark") { model.toggleBookmark(on: episode) }
            .accessibilityIdentifier("ambient_episode_row")
            .contextMenu { menu }
            .overlay(alignment: isLarge ? .topLeading : .topTrailing) {
                if isMarked { removeMark.padding(16) }
            }

            if isExpanded {
                AmbientMomentTranscript(episode: episode, context: context, onToast: onToast)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
            }
        }
        .ambientJournalCard(wash: isExpanded ? wash : nil)
    }

    // MARK: Closed

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isLarge {
                time.padding(.bottom, 4)
                headline
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    headline
                    time
                }
            }
            if !isExpanded, !episode.preview.isEmpty {
                Text(episode.preview)
                    .font(YapJournalType.excerpt)
                    .lineSpacing(2)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .lineLimit(isLarge ? 4 : 2)
                    .padding(.top, 4)
            }
            Text(episode.journalMeta)
                .font(YapJournalType.meta)
                .foregroundStyle(YapEditorialPalette.ink2)
                .lineLimit(isLarge ? nil : 1)
                .padding(.top, 8)
            if let loop = episode.openLoops.first {
                openLoop(loop).padding(.top, 6)
            }
        }
        .multilineTextAlignment(.leading)
    }

    private var headline: some View {
        Text(episode.headline)
            .font(YapJournalType.headline)
            .tracking(-0.2)
            .foregroundStyle(YapEditorialPalette.ink)
            .lineLimit(isExpanded || isLarge ? nil : 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The time, and before it room for the mark when there is one: the mark is a button of its own, and
    /// lies over this one (`removeMark`).
    private var time: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if isMarked { markGlyph.hidden() }
            Text(episode.start.journalTime)
                .font(YapJournalType.meta)
                .foregroundStyle(YapEditorialPalette.ink2)
                .fixedSize()
        }
    }

    private var markGlyph: some View {
        Image(systemName: "bookmark.fill")
            .font(YapJournalType.meta)
            .foregroundStyle(YapEditorialPalette.ochre)
    }

    /// In the very place `time` keeps for it. Its 44 pt reach past what is seen of it.
    private var removeMark: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button {
                YapHaptics.light()
                model.toggleBookmark(on: episode)
            } label: {
                markGlyph
                    .padding(16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-16)
            .accessibilityLabel("Remove Bookmark")
            .accessibilityIdentifier("ambient_row_bookmark")
            if !isLarge {
                Text(episode.start.journalTime)
                    .font(YapJournalType.meta)
                    .fixedSize()
                    .hidden()
            }
        }
        // The headline's first line is taller than the time's.
        .padding(.top, isLarge ? 0 : headlineDrop)
    }

    /// How far under the top of the headline the time begins: both stand on one baseline.
    private var headlineDrop: CGFloat {
        let headline = UIFont.systemFont(ofSize: UIFontMetrics(forTextStyle: .headline).scaledValue(for: 17), weight: .semibold)
        let meta = UIFont.systemFont(ofSize: UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 13))
        return max(0, headline.ascender - meta.ascender)
    }

    private func openLoop(_ loop: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .strokeBorder(YapEditorialPalette.ochre, lineWidth: 1.5)
                .frame(width: 9, height: 9)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
            Text(loop)
                .font(YapJournalType.notice)
                .foregroundStyle(YapEditorialPalette.ochreInk)
                .lineLimit(isLarge ? 3 : 1)
        }
    }

    private var label: String {
        var parts = [episode.start.journalTime, episode.headline]
        if !isExpanded, !episode.preview.isEmpty { parts.append(episode.preview) }
        parts.append(episode.journalMeta)
        if let loop = episode.openLoops.first { parts.append("Open: \(loop)") }
        return parts.joined(separator: ". ")
    }

    @ViewBuilder
    private var menu: some View {
        Button {
            model.toggleBookmark(on: episode)
        } label: {
            Label(isMarked ? "Remove Bookmark" : "Bookmark", systemImage: isMarked ? "bookmark.slash" : "bookmark")
        }
        Button {
            if model.copyUnlessLocked(episode.shareableText) { onToast("Copied") }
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
}

// MARK: - Transcript

/// An opened moment: its mood from start to end, what everybody said under their names, and at the
/// foot, where the reading ends, what can be done with it.
private struct AmbientMomentTranscript: View {
    let episode: YapAmbientEpisode
    var context: String?
    let onToast: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.yapFoundTurn) private var foundTurn
    @ObservedObject private var tagger = YapShelfTaggerService.shared
    @State private var showsAll = false

    /// An hour and a half of talk is not laid out before somebody wants to read it.
    private static let firstRuns = 12

    var body: some View {
        let tints = YapSpeakerPalette.tints(for: episode.speakers)
        let topics = tagger.shelf.tags(for: episode.id)?.topics ?? []
        let bands = YapMoodRibbon.bands(turns: episode.turns, start: episode.start, end: episode.end)
        let runs = YapAmbientJournal.speakerRuns(of: episode.turns)
        // A line that was searched for may be past the first ones.
        let isWhole = showsAll || runs.count <= Self.firstRuns || holdsFoundTurn
        VStack(alignment: .leading, spacing: 0) {
            if !bands.isEmpty {
                YapEditorialMoodRibbon(bands: bands, height: 3, tint: .paper)
                    .padding(.bottom, 12)
            }
            if let context {
                Text(context)
                    .font(YapJournalType.meta)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .padding(.bottom, 12)
                    .accessibilityIdentifier("ambient_trace_context")
            }
            VStack(alignment: .leading, spacing: 16) {
                ForEach(isWhole ? runs : Array(runs.prefix(Self.firstRuns))) { run in
                    speakerRun(run, tint: YapSpeakerPalette.tint(for: run.speaker, in: tints))
                }
            }
            if !isWhole {
                Button {
                    showsAll = true
                } label: {
                    Text("Show All \(episode.turns.count) Turns")
                        .font(YapJournalType.speaker)
                        .foregroundStyle(YapEditorialPalette.ink)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
                .accessibilityIdentifier("ambient_show_all_turns")
            }
            if !bands.isEmpty {
                YapMoodLegend(moods: bands.compactMap(\.mood), ink: YapEditorialPalette.ink2)
                    .padding(.top, 16)
            }
            YapHairline().padding(.top, 14)
            actions
            if !topics.isEmpty {
                Text(topics.joined(separator: " · "))
                    .font(YapJournalType.meta)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .padding(.bottom, 14)
                    .accessibilityLabel("About \(topics.joined(separator: ", "))")
                    .accessibilityIdentifier("ambient_moment_tags")
            }
        }
        // Still whole once the line is no longer marked.
        .onChange(of: foundTurn) { _, _ in if holdsFoundTurn { showsAll = true } }
        .onAppear { if holdsFoundTurn { showsAll = true } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_moment_drawer")
    }

    private var holdsFoundTurn: Bool {
        foundTurn.map { found in episode.turns.contains { $0.id == found } } ?? false
    }

    private var actions: some View {
        HStack(spacing: 0) {
            Button {
                if model.copyUnlessLocked(episode.shareableText) { onToast("Copied") }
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

    // MARK: Turns

    private func speakerRun(_ run: YapAmbientSpeakerRun, tint: YapSpeakerTint) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Somebody who has gone on for ten turns is only a new paragraph, until there is a time to say.
            if !run.goesOn || run.time != nil {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(run.speaker)
                        .font(YapJournalType.speaker)
                        .foregroundStyle(nameColor(tint))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let time = run.time {
                        Text(time.journalTime)
                            .font(YapJournalType.whisper)
                            .foregroundStyle(YapEditorialPalette.ink2)
                            .fixedSize()
                    }
                }
                .padding(.bottom, -3)
                .accessibilityElement(children: .combine)
            }
            ForEach(run.turns) { turnRow($0) }
        }
    }

    /// Orange is too faint for words on paper, "You" included.
    private func nameColor(_ tint: YapSpeakerTint) -> Color {
        tint == YapSpeakerPalette.you && scheme == .light ? Color(hex: 0xB23A0C) : tint.textColor(scheme)
    }

    private func turnRow(_ turn: YapTranscriptTurn) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(turn.text)
                .font(YapJournalType.reading)
                .lineSpacing(3)
                .foregroundStyle(YapEditorialPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .yapSubtitle(for: turn, ink: YapEditorialPalette.ink2)
            if !turn.soundTags.isEmpty {
                Text(turn.soundTags.map(\.displayLabel).joined(separator: ", "))
                    .font(YapJournalType.whisper)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .accessibilityIdentifier("ambient_turn_sounds")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // The line that was searched for, for a moment.
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(YapEditorialPalette.accent.opacity(foundTurn == turn.id ? 0.16 : 0))
                .padding(.horizontal, -8)
                .padding(.vertical, -3)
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
        .accessibilityValue(mood(of: turn))
        .accessibilityIdentifier("ambient_turn_row")
        .contextMenu {
            Button {
                if model.copyUnlessLocked(turn.text) { onToast("Copied") }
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

    /// The ribbon shows it to whoever can see the ribbon.
    private func mood(of turn: YapTranscriptTurn) -> String {
        guard let mood = turn.moodTag else { return "" }
        guard let confidence = turn.moodConfidence else { return "Mood: \(mood.displayLabel)" }
        return "Mood: \(mood.displayLabel), \(Int((confidence * 100).rounded())) percent sure"
    }
}
