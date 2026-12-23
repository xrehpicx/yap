import SwiftUI
import UIKit
import YapCore

// The pieces the Vibes tab and its detail pages are built from: cover art with a palette
// gradient behind it, the mood scale and its ribbon, sound pills, and how times are written.

// MARK: - Colors

extension YapVibesRGBColor {
    var color: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

extension YapVibeMood {
    /// Five hues that are told apart at a glance, muted to sit on paper and on charcoal: the
    /// same ones the Ambient timeline and Yap for Mac use. A mood is never shown by color
    /// alone: its name is always nearby.
    var scaleColor: Color {
        Color(uiColor: UIColor { traits in
            UIColor(YapEditorialPalette.paperMood(self, traits.userInterfaceStyle == .dark ? .dark : .light))
        })
    }

    /// Calm first, heated last: the order of the scale, and of every legend.
    static let scaleOrder: [YapVibeMood] = [.neutral, .happy, .sad, .surprised, .angry]
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - Formatting

enum VibeFormat {
    /// "48 sec", "12 min", "1 hr 5 min".
    static func duration(_ seconds: Double) -> String {
        YapEditorialFormat.duration(seconds)
    }

    static func minutes(_ minutes: Double) -> String {
        duration(minutes * 60)
    }

    static func count(_ value: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(value) \(value == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// The calendar a snapshot's days are counted in: the Mac's time zone when it named one.
    static func calendar(for snapshot: YapVibesSnapshot) -> Calendar {
        var calendar = Calendar.current
        if let zone = TimeZone(identifier: snapshot.timeZone) {
            calendar.timeZone = zone
        }
        return calendar
    }

    /// "Today", "Yesterday", or "Fri, Jan 15".
    static func dayLabel(_ key: String, in snapshot: YapVibesSnapshot, now: Date = Date()) -> String {
        let calendar = calendar(for: snapshot)
        if key == YapVibesDates.dayKey(for: now, calendar: calendar) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           key == YapVibesDates.dayKey(for: yesterday, calendar: calendar) {
            return "Yesterday"
        }
        guard let date = YapVibesDates.date(fromDayKey: key, calendar: calendar) else { return key }
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// The symbol for a sound the Mac or the iPhone heard.
    static func symbol(for sound: YapVibesSoundTag) -> String {
        if let tag = YapSoundTag.allCases.first(where: {
            $0.isAcoustic && $0.displayLabel.caseInsensitiveCompare(sound.label) == .orderedSame
        }) {
            return tag.symbolName
        }
        switch sound.category.lowercased() {
        case "reaction": return "face.smiling"
        case "music": return "music.note"
        case "alert": return "bell"
        case "animal": return "pawprint"
        case "speech": return "bubble.left"
        default: return "waveform"
        }
    }
}

// MARK: - Cover Art

/// A soft gradient in a cover's own colors: what is shown until the cover arrives, and
/// instead of one for a day or a moment that has none.
struct VibePaletteGradient: View {
    let palette: YapVibesPalette

    var body: some View {
        let dominant = palette.dominant.color
        let secondary = palette.secondary.color
        let accent = palette.accent.color
        if #available(iOS 18.0, *) {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0, 0], [0.5, 0], [1, 0],
                    [0, 0.5], [0.62, 0.42], [1, 0.5],
                    [0, 1], [0.5, 1], [1, 1],
                ],
                colors: [
                    accent, dominant, dominant,
                    dominant, dominant, secondary,
                    dominant, secondary, secondary,
                ]
            )
        } else {
            LinearGradient(
                colors: [accent, dominant, secondary],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

/// A cover from the paired Mac, or a photo taken on this iPhone and chosen as a day's cover.
/// Fills whatever frame it is given; clip it to a shape outside.
///
/// The palette gradient is there at once, and the cover fades in over it: from memory with
/// no wait, from disk a moment later, and from the Mac when the copy on disk is not the
/// version the Vibes named. A real photo (`localCoverFilename`) is on this iPhone already,
/// so it shows without the Mac, and it is shown in place of the Mac's cover.
struct YapArtworkView: View {
    let reference: YapArtworkReference?
    let palette: YapVibesPalette
    /// A photo in `visual-moments/` to show as the cover.
    var localCoverFilename: String?
    /// The cover is decoded no larger than this is drawn: one of `YapArtworkCache.thumbnailSizes`.
    private let maxPixel: Int

    @EnvironmentObject private var sync: YapSyncManager
    @State private var image: UIImage?
    @State private var shownID: String?

    private static func localID(_ filename: String) -> String {
        "photo:\(filename)"
    }

    /// The version is part of it: the Mac calls a day's cover the same whatever is on it.
    private static func coverID(_ reference: YapArtworkReference) -> String {
        "\(reference.id)@\(reference.etag ?? "")"
    }

    /// Whether the picture that is up is one this view was given, and not one of a cover it was
    /// given before.
    private var isShowingItsOwn: Bool {
        guard let shownID else { return false }
        return shownID == localCoverFilename.map(Self.localID) || shownID == reference.map(Self.coverID)
    }

    init(
        reference: YapArtworkReference?,
        palette: YapVibesPalette,
        localCoverFilename: String? = nil,
        maxPixel: Int = YapArtworkCache.maxPixels
    ) {
        let maxPixel = YapArtworkCache.thumbnailSize(for: maxPixel)
        self.reference = reference
        self.palette = palette
        self.localCoverFilename = localCoverFilename
        self.maxPixel = maxPixel
        // A cover that is already decoded is there on the first frame, with no fade.
        if let localCoverFilename, let photo = YapVisualImageLoader.shared.memoryImage(
            filename: localCoverFilename, maxPixel: maxPixel
        ) {
            _image = State(initialValue: photo)
            _shownID = State(initialValue: Self.localID(localCoverFilename))
        } else {
            let ready = reference.flatMap { YapArtworkCache.shared.memoryThumbnail(for: $0, maxPixel: maxPixel) }
            _image = State(initialValue: ready)
            _shownID = State(initialValue: ready == nil ? nil : reference.map(Self.coverID))
        }
    }

    var body: some View {
        VibePaletteGradient(palette: palette)
            .overlay {
                if let image, isShowingItsOwn {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: CoverID(reference: reference, localCoverFilename: localCoverFilename)) {
                await load()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: YapArtworkCache.artworkGone).receive(on: DispatchQueue.main)
            ) { note in
                // The Mac has taken it back: it does not stay up here either.
                guard let reference, note.object as? String == reference.id,
                      shownID == Self.coverID(reference) else { return }
                withAnimation(.easeInOut(duration: 0.35)) { image = nil }
            }
    }

    private struct CoverID: Hashable {
        var reference: YapArtworkReference?
        var localCoverFilename: String?
    }

    private func load() async {
        // The real photo first. If its file is gone, the Mac's cover is what is left.
        if let localCoverFilename {
            let photo = await YapVisualImageLoader.shared.image(
                filename: localCoverFilename, maxPixel: maxPixel
            )
            if Task.isCancelled { return }
            if let photo {
                let id = Self.localID(localCoverFilename)
                if shownID != id {
                    image = nil
                    shownID = id
                }
                show(photo)
                return
            }
        }
        guard let reference else {
            image = nil
            shownID = nil
            return
        }
        let cache = sync.artwork
        let id = Self.coverID(reference)
        if shownID != id {
            // A different cover, or another version of it: never leave the last one up under a
            // new title.
            image = cache.memoryThumbnail(for: reference, maxPixel: maxPixel)
            shownID = id
        }
        // What is on this iPhone first.
        if let cached = await cache.thumbnail(for: reference, maxPixel: maxPixel, fetch: nil), !Task.isCancelled {
            show(cached)
        }
        if image != nil, await cache.isCurrent(reference) { return }
        _ = await cache.prefetch(reference, fetch: sync.artworkFetcher)
        if let fresh = await cache.thumbnail(for: reference, maxPixel: maxPixel, fetch: nil), !Task.isCancelled {
            show(fresh)
        }
    }

    private func show(_ next: UIImage) {
        guard next !== image else { return }
        withAnimation(.easeInOut(duration: 0.35)) {
            image = next
        }
    }
}

/// The tile a locked moment gets in place of a cover.
struct VibeLockedTile: View {
    var cornerRadius: CGFloat = 12
    var glyphSize: CGFloat = 18

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(uiColor: .tertiarySystemFill))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Image(systemName: "lock.fill")
                    .font(.system(size: glyphSize, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
    }
}

extension YapVibesDay {
    var artwork: YapArtworkReference? {
        artworkId.map { YapArtworkReference(id: $0, etag: artworkEtag) }
    }

    /// The Mac's palette, or one in the day's mood when the day has none.
    var displayPalette: YapVibesPalette {
        palette ?? YapLocalVibesBuilder.palette(for: vibeMood, seed: date)
    }

    var glyph: String {
        vibeMood?.symbolName ?? (lockedCount > 0 ? "lock.fill" : "waveform")
    }
}

extension YapVibesMeeting {
    var artwork: YapArtworkReference? {
        artworkId.map { YapArtworkReference(id: $0, etag: artworkEtag) }
    }

    var displayPalette: YapVibesPalette {
        palette ?? YapLocalVibesBuilder.palette(for: vibeMood, seed: id)
    }
}

extension YapVibesPersona {
    var artwork: YapArtworkReference? {
        artworkId.map { YapArtworkReference(id: $0, etag: artworkEtag) }
    }

    var displayPalette: YapVibesPalette {
        palette ?? YapLocalVibesBuilder.palette(for: .neutral, seed: title)
    }
}

// MARK: - Moods

struct VibeMoodDot: View {
    let mood: YapVibeMood?
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(mood?.scaleColor ?? Color(uiColor: .quaternaryLabel))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A mood breakdown: one row a mood, calm first, with its name and share beside its bar.
struct VibeMoodBreakdown: View {
    let shares: [YapVibesMoodShare]

    private var rows: [YapVibesMoodShare] {
        YapVibeMood.scaleOrder.compactMap { mood in shares.first { $0.vibeMood == mood } }
            + shares.filter { $0.vibeMood == nil }
    }

    var body: some View {
        VStack(spacing: 12) {
            ForEach(rows) { share in
                HStack(spacing: 10) {
                    VibeMoodDot(mood: share.vibeMood)
                    Text(share.label)
                        .font(.subheadline)
                        .frame(width: 84, alignment: .leading)
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(YapEditorialPalette.control)
                            Capsule()
                                .fill(share.vibeMood?.scaleColor ?? Color(uiColor: .tertiaryLabel))
                                .frame(width: max(6, proxy.size.width * CGFloat(share.fraction)))
                        }
                    }
                    .frame(height: 6)
                    Text(share.fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(share.label)
                .accessibilityValue(share.fraction.formatted(.percent.precision(.fractionLength(0))))
            }
        }
    }
}

// MARK: - Sounds

/// Every sound once, with its name: "Dog 4".
struct VibeSoundPills: View {
    let sounds: [YapVibesSoundTag]
    var limit = Int.max

    var body: some View {
        VibeFlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(YapVibesPresentation.sounds(sounds).prefix(limit)) { sound in
                YapEditorialTag(
                    title: sound.count > 1 ? "\(sound.label) \(sound.count)" : sound.label,
                    systemImage: VibeFormat.symbol(for: sound)
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(sound.count > 1 ? "\(sound.label), heard \(sound.count) times" : sound.label)
            }
        }
    }
}

/// Lays its children out in rows, wrapping to a new one when a row is full.
struct VibeFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews, in: width)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let widest = rows.map(\.width).max() ?? 0
        return CGSize(width: width.isFinite ? width : widest, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, in: bounds.width) {
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: bounds.minX + item.x, y: bounds.minY + row.y),
                    proposal: ProposedViewSize(item.size)
                )
            }
        }
    }

    private struct Row {
        var items: [(index: Int, x: CGFloat, size: CGSize)] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, in width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let x = row.items.isEmpty ? 0 : row.width + spacing
            if !row.items.isEmpty, x + size.width > width {
                rows.append(row)
                row = Row(y: row.y + row.height + lineSpacing)
                row.items.append((index, 0, size))
                row.width = size.width
            } else {
                row.items.append((index, x, size))
                row.width = x + size.width
            }
            row.height = max(row.height, size.height)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

// MARK: - Talking and Listening

/// How the time split between speaking and listening: one bar, both ends named.
struct VibeTalkBalance: View {
    let speakingSeconds: Double
    let listeningSeconds: Double

    var body: some View {
        let total = speakingSeconds + listeningSeconds
        VStack(spacing: 8) {
            GeometryReader { proxy in
                let share = total > 0 ? CGFloat(speakingSeconds / total) : 0.5
                let width = max(0, proxy.size.width - 2)
                HStack(spacing: 2) {
                    Capsule()
                        .fill(YapEditorialPalette.ink.opacity(total > 0 ? 0.85 : 0.12))
                        .frame(width: max(total > 0 && speakingSeconds > 0 ? 6 : 0, width * share))
                    Capsule()
                        .fill(YapEditorialPalette.control)
                }
            }
            .frame(height: 6)
            HStack {
                label("Speaking", value: speakingSeconds, alignment: .leading)
                Spacer(minLength: 12)
                label("Listening", value: listeningSeconds, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speaking \(VibeFormat.duration(speakingSeconds)), listening \(VibeFormat.duration(listeningSeconds))")
    }

    private func label(_ title: String, value: Double, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 1) {
            Text(title)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
            Text(VibeFormat.duration(value))
                .font(.yap(14, .medium, mono: true, relativeTo: .subheadline))
        }
    }
}

// MARK: - Containers

/// A card on the canvas.
struct VibeCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yapEditorialCard(radius: 18)
    }
}

struct VibeSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.yap(20, .bold, relativeTo: .title3, limit: 1.3))
                .tracking(-0.4)
                .foregroundStyle(YapEditorialPalette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            trailing
        }
    }
}

extension VibeSectionHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// A number with its name under it.
struct VibeStatTile: View {
    let value: String
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.yap(19, .semibold, mono: true, relativeTo: .title3, limit: 1.3))
                .foregroundStyle(YapEditorialPalette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

// MARK: - Rhythm and Speed

/// The heatmap's own scale: Yap's orange in four steps, faint to strong. Light and Dark each
/// have their own, and the faintest can still be told from the card in both.
enum VibeHeatScale {
    private static let light: [UInt32] = [0xF59A6A, 0xE8713A, 0xC4501B, 0x8F3510]
    private static let dark: [UInt32] = [0x86421F, 0xB25428, 0xDF6F38, 0xFFAE88]

    /// - Parameter level: from `YapVibesHeatmapGrid.level`. 0 is a time with nothing in it.
    static func color(level: Int) -> Color {
        guard level > 0 else { return Color(uiColor: .quaternarySystemFill) }
        let step = min(level, light.count) - 1
        return Color(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark[step] : light[step])
        })
    }
}

extension VibeFormat {
    /// "8.4 sec", "48 sec", "1 min 12 sec": how long from starting a dictation to sending it.
    static func latency(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "–" }
        if seconds < 9.95 { return String(format: "%.1f sec", seconds) }
        let whole = Int(seconds.rounded())
        guard whole >= 60 else { return "\(whole) sec" }
        return whole % 60 == 0 ? "\(whole / 60) min" : "\(whole / 60) min \(whole % 60) sec"
    }
}

/// The week as a grid: a row for each day, a column for each hour, darker where the user is
/// sharper. A tap names the hour under it.
struct VibeHeatmapView: View {
    let heatmap: YapCircadianHeatmap
    var rowHeight: CGFloat = 14
    /// Whether an hour can be picked, and is named over the grid.
    var isInteractive = false

    @State private var selected: Cell?

    private struct Cell: Equatable {
        var row: Int
        var hour: Int
    }

    private static let gap: CGFloat = 2
    private static let labelWidth: CGFloat = 18
    private static let hourMarks = [0, 6, 12, 18]

    var body: some View {
        let grid = YapVibesHeatmapGrid(heatmap)
        VStack(alignment: .leading, spacing: 8) {
            if isInteractive {
                Text(caption(in: grid))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }
            HStack(alignment: .top, spacing: 4) {
                VStack(spacing: Self.gap) {
                    ForEach(grid.rows) { row in
                        Text(row.shortName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: Self.labelWidth, height: rowHeight, alignment: .leading)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    cells(grid)
                    hourAxis
                }
            }
            legend
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("When you are sharpest, by day and hour")
        .accessibilityValue(spoken(grid))
    }

    /// Drawn in one pass: 168 cells are not 168 views.
    private func cells(_ grid: YapVibesHeatmapGrid) -> some View {
        let hours = YapCircadianHeatmap.hourCount
        let height = CGFloat(grid.rows.count) * (rowHeight + Self.gap) - Self.gap
        return GeometryReader { proxy in
            let step = (proxy.size.width + Self.gap) / CGFloat(hours)
            Canvas { context, _ in
                for (index, row) in grid.rows.enumerated() {
                    for hour in 0..<hours {
                        let cell = CGRect(
                            x: CGFloat(hour) * step, y: CGFloat(index) * (rowHeight + Self.gap),
                            width: step - Self.gap, height: rowHeight
                        )
                        let shape = Path(roundedRect: cell, cornerRadius: 2.5, style: .continuous)
                        let level = YapVibesHeatmapGrid.level(row.hours[hour])
                        context.fill(shape, with: .color(VibeHeatScale.color(level: level)))
                        if selected == Cell(row: index, hour: hour) {
                            context.stroke(shape, with: .color(.primary), lineWidth: 1.5)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            // A tap and not a drag: a finger that starts here to scroll the page scrolls it.
            .gesture(
                SpatialTapGesture().onEnded { tap in
                    selected = Cell(
                        row: min(max(Int(tap.location.y / (rowHeight + Self.gap)), 0), grid.rows.count - 1),
                        hour: min(max(Int(tap.location.x / step), 0), hours - 1)
                    )
                },
                including: isInteractive ? .all : .none
            )
        }
        .frame(height: height)
    }

    private var hourAxis: some View {
        GeometryReader { proxy in
            ForEach(Self.hourMarks, id: \.self) { hour in
                Text(YapVibesHeatmapGrid.hourLabel(hour))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: proxy.size.width * CGFloat(hour) / CGFloat(YapCircadianHeatmap.hourCount))
            }
        }
        .frame(height: 14)
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Text("Quieter")
            ForEach(0..<YapVibesHeatmapGrid.levelCount, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(VibeHeatScale.color(level: level))
                    .frame(width: 11, height: 11)
            }
            Text("Sharper")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func caption(in grid: YapVibesHeatmapGrid) -> String {
        guard let selected, grid.rows.indices.contains(selected.row) else { return "Tap an hour to see it" }
        let row = grid.rows[selected.row]
        let value = row.hours[selected.hour]
        let time = "\(row.name), \(YapVibesHeatmapGrid.hourLabel(selected.hour))"
        guard YapVibesHeatmapGrid.level(value) > 0 else { return "\(time) · Quiet" }
        return "\(time) · \(value.formatted(.percent.precision(.fractionLength(0)))) of your best hour"
    }

    private func spoken(_ grid: YapVibesHeatmapGrid) -> String {
        grid.rows.map { row in
            guard let peak = row.peakHour else { return "\(row.name): quiet" }
            return "\(row.name): sharpest at \(YapVibesHeatmapGrid.hourLabel(peak))"
        }.joined(separator: ". ")
    }
}

/// The rhythm in one line, with the heatmap under it once there is one.
struct VibeRhythmSummary: View {
    let result: YapCircadianHeatmapResult
    var rowHeight: CGFloat = 12
    var isInteractive = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch result {
            case .locked:
                Label(result.summary, systemImage: "lock.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .calibrating(let collected, let required):
                Text(result.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    ForEach(0..<max(required, 1), id: \.self) { day in
                        Capsule()
                            .fill(VibeHeatScale.color(level: day < collected ? 2 : 0))
                            .frame(height: 6)
                    }
                }
                .accessibilityHidden(true)
            case .ready(let heatmap):
                Text(heatmap.summary)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                VibeHeatmapView(heatmap: heatmap, rowHeight: rowHeight, isInteractive: isInteractive)
            }
        }
        .accessibilityIdentifier("vibes_rhythm_summary")
    }
}

/// Speaking, typing, and start to send, side by side. One that was not measured is a dash.
struct VibeSpeedRow: View {
    let speeds: YapVibesInsights.Speeds

    var body: some View {
        if speeds.isEmpty {
            Text("Dictate and type with Yap Keyboard to see how fast your words come.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .top, spacing: 12) {
                VibeStatTile(value: pace(speeds.speaking), title: "Speaking, words/min")
                VibeStatTile(value: pace(speeds.typing), title: "Typing, words/min")
                VibeStatTile(
                    value: speeds.startToSend.medianStartToSendSeconds.map(VibeFormat.latency) ?? "–",
                    title: "Start to send"
                )
            }
            .accessibilityIdentifier("vibes_speed_row")
        }
    }

    private func pace(_ pace: YapVibesPace?) -> String {
        pace.map { "\($0.wordsPerMinute)" } ?? "–"
    }
}
