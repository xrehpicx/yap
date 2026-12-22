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
    /// Moods run from calm to heated, so they are drawn as one cool-to-warm scale with a
    /// neutral middle: two blues, a gray, two reds. Each arm steps in lightness as well as
    /// hue, which keeps neighbours apart for color-blind readers, and Light and Dark each
    /// have their own steps. A mood is never shown by color alone: its name is always nearby.
    var scaleColor: Color {
        let (light, dark): (UInt32, UInt32)
        switch self {
        case .neutral: (light, dark) = (0x1B64BE, 0x84B9F3)
        case .happy: (light, dark) = (0x6AABF1, 0x2370CD)
        case .sad: (light, dark) = (0x9A9AA0, 0x6E6E73)
        case .surprised: (light, dark) = (0xF08A84, 0xB84645)
        case .angry: (light, dark) = (0xC9302F, 0xFF8D89)
        }
        return Color(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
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
        let whole = Int(max(0, seconds).rounded())
        if whole < 60 { return "\(whole) sec" }
        let minutes = Int((Double(whole) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    static func minutes(_ minutes: Double) -> String {
        duration(minutes * 60)
    }

    /// "0:50", "12:05", "1:02:30" for the ends of a mood ribbon.
    static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let rest = whole % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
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

    /// "Today, 12:30 PM" or "Jan 14, 6:30 PM", in this iPhone's time zone.
    static func momentLabel(_ meeting: YapVibesMeeting, now: Date = Date()) -> String {
        guard let date = meeting.createdDate else { return meeting.date ?? "" }
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "Today, \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday, \(time)" }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(time)"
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
    /// Drawn on the gradient while there is no cover, so a tile without art is not blank.
    var glyph: String?
    var glyphSize: CGFloat = 28
    /// A photo in `visual-moments/` to show as the cover.
    var localCoverFilename: String?

    @EnvironmentObject private var sync: YapSyncManager
    @State private var image: UIImage?
    @State private var shownID: String?

    /// A cover is drawn at most this large, like the Mac's.
    private static let localCoverPixels = YapArtworkCache.maxPixels

    private static func localID(_ filename: String) -> String {
        "photo:\(filename)"
    }

    init(
        reference: YapArtworkReference?,
        palette: YapVibesPalette,
        glyph: String? = nil,
        glyphSize: CGFloat = 28,
        localCoverFilename: String? = nil
    ) {
        self.reference = reference
        self.palette = palette
        self.glyph = glyph
        self.glyphSize = glyphSize
        self.localCoverFilename = localCoverFilename
        // A cover that is already decoded is there on the first frame, with no fade.
        if let localCoverFilename, let photo = YapVisualImageLoader.shared.memoryImage(
            filename: localCoverFilename, maxPixel: Self.localCoverPixels
        ) {
            _image = State(initialValue: photo)
            _shownID = State(initialValue: Self.localID(localCoverFilename))
        } else {
            let ready = reference.flatMap { YapArtworkCache.shared.memoryImage(for: $0.id) }
            _image = State(initialValue: ready)
            _shownID = State(initialValue: ready == nil ? nil : reference?.id)
        }
    }

    var body: some View {
        VibePaletteGradient(palette: palette)
            .overlay {
                if image == nil, let glyph {
                    Image(systemName: glyph)
                        .font(.system(size: glyphSize, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                }
            }
            .overlay {
                if let image {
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
    }

    private struct CoverID: Hashable {
        var reference: YapArtworkReference?
        var localCoverFilename: String?
    }

    private func load() async {
        // The real photo first. If its file is gone, the Mac's cover is what is left.
        if let localCoverFilename {
            let photo = await YapVisualImageLoader.shared.image(
                filename: localCoverFilename, maxPixel: Self.localCoverPixels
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
        if shownID != reference.id {
            // A different cover: never leave the last one up under a new title.
            image = cache.memoryImage(for: reference.id)
            shownID = reference.id
        }
        if image == nil, let cached = await cache.cachedImage(for: reference.id), !Task.isCancelled {
            show(cached)
        }
        if image != nil, await cache.isCurrent(reference) { return }
        let fresh = await cache.image(for: reference, policy: .ifStale, fetch: sync.artworkFetcher)
        if let fresh, !Task.isCancelled {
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

/// A square cover with rounded corners and a hairline edge, as album art is drawn.
struct VibeCover: View {
    let reference: YapArtworkReference?
    let palette: YapVibesPalette
    var glyph: String?
    var glyphSize: CGFloat = 28
    var cornerRadius: CGFloat = 12
    /// A day's real photo, shown in place of the Mac's cover.
    var localCoverFilename: String?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        YapArtworkView(
            reference: reference,
            palette: palette,
            glyph: glyph,
            glyphSize: glyphSize,
            localCoverFilename: localCoverFilename
        )
            .aspectRatio(1, contentMode: .fit)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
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

    var glyph: String {
        isAmbient ? "waveform" : "person.2.fill"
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

/// One stretch of a mood ribbon.
struct VibeMoodSegment: Identifiable, Equatable {
    let id: Int
    let mood: YapVibeMood?
    let weight: Double

    /// A meeting's moods in the order they happened, each as wide as the time it lasted.
    /// Without a timeline, the shares of the breakdown, calm first.
    static func segments(for meeting: YapVibesMeeting) -> [VibeMoodSegment] {
        let samples = meeting.moodTimeline.sorted { $0.t < $1.t }
        if !samples.isEmpty {
            let end = max(meeting.durationSeconds, samples.last?.t ?? 0)
            // The last mood lasts to the end; when the end is unknown, as long as the average.
            let tail = samples.count > 1 ? (samples.last!.t - samples.first!.t) / Double(samples.count - 1) : 1
            var runs: [(mood: YapVibeMood?, weight: Double)] = []
            for (index, sample) in samples.enumerated() {
                let next = index + 1 < samples.count ? samples[index + 1].t : max(end, sample.t + tail)
                let weight = max(0.001, next - sample.t)
                let mood = YapVibeMood(wire: sample.mood)
                if let last = runs.last, last.mood == mood {
                    runs[runs.count - 1].weight += weight
                } else {
                    runs.append((mood, weight))
                }
            }
            return runs.enumerated().map { VibeMoodSegment(id: $0.offset, mood: $0.element.mood, weight: $0.element.weight) }
        }
        return segments(for: meeting.moods)
    }

    static func segments(for shares: [YapVibesMoodShare]) -> [VibeMoodSegment] {
        YapVibeMood.scaleOrder.enumerated().compactMap { index, mood in
            guard let share = shares.first(where: { $0.vibeMood == mood }), share.fraction > 0 else { return nil }
            return VibeMoodSegment(id: index, mood: mood, weight: share.fraction)
        }
    }
}

/// A thin bar of moods, each stretch in its mood's color with a small gap between them.
struct VibeMoodRibbon: View {
    let segments: [VibeMoodSegment]
    var height: CGFloat = 6

    private static let gap: CGFloat = 2

    var body: some View {
        GeometryReader { proxy in
            let total = segments.reduce(0) { $0 + $1.weight }
            let gaps = CGFloat(max(0, segments.count - 1)) * Self.gap
            let available = max(0, proxy.size.width - gaps)
            HStack(spacing: Self.gap) {
                if segments.isEmpty || total <= 0 {
                    Capsule().fill(Color(uiColor: .quaternarySystemFill))
                } else {
                    ForEach(segments) { segment in
                        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                            .fill(segment.mood?.scaleColor ?? Color(uiColor: .quaternaryLabel))
                            .frame(width: max(1, available * CGFloat(segment.weight / total)))
                    }
                }
            }
        }
        .frame(height: height)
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
                            Capsule().fill(Color(uiColor: .quaternarySystemFill))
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

/// The moods a ribbon or a strip uses, named: a mood is never told by its color alone.
struct VibeMoodLegend: View {
    let moods: [YapVibeMood]

    var body: some View {
        VibeFlowLayout(spacing: 12, lineSpacing: 6) {
            ForEach(YapVibeMood.scaleOrder.filter(moods.contains), id: \.self) { mood in
                HStack(spacing: 5) {
                    VibeMoodDot(mood: mood, size: 7)
                    Text(mood.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Sounds

struct VibeSoundPill: View {
    let sound: YapVibesSoundTag

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: VibeFormat.symbol(for: sound))
                .symbolVariant(.none)
                .imageScale(.small)
                .foregroundStyle(.secondary)
            Text(sound.label)
            if sound.count > 1 {
                Text("\(sound.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sound.count > 1 ? "\(sound.label), heard \(sound.count) times" : sound.label)
    }
}

struct VibeSoundPills: View {
    let sounds: [YapVibesSoundTag]

    var body: some View {
        VibeFlowLayout(spacing: 8, lineSpacing: 8) {
            ForEach(sounds) { sound in
                VibeSoundPill(sound: sound)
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
                        .fill(Color.primary.opacity(total > 0 ? 0.85 : 0.12))
                        .frame(width: max(total > 0 && speakingSeconds > 0 ? 6 : 0, width * share))
                    Capsule()
                        .fill(Color(uiColor: .tertiarySystemFill))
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
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(VibeFormat.duration(value))
                .font(.subheadline.weight(.medium).monospacedDigit())
        }
    }
}

// MARK: - Containers

/// A grouped surface, as the rows of a grouped list sit on.
struct VibeCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

struct VibeSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.weight(.bold))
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
                .font(.title3.weight(.semibold).monospacedDigit())
            Text(title)
                .font(.caption)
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
