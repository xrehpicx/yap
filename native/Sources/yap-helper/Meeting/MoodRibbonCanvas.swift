import SwiftUI

// MARK: - Shared Mood ribbon

/// One-Canvas Mood ribbon: ~3 pt columns over a faint track, each tinted by its dominant mood.
/// Shared by the meeting multitrack (8 pt lane) and the Ambient Timeline's 4 pt seek strip, so
/// both read their columns from `MeetingMoodTimeline.bins`.
struct MoodRibbonCanvas: View, Equatable {
    /// Which mood colors to paint with. Each surface keeps the palette its mood dots already use.
    enum Tint: Equatable {
        /// Saturated meeting-review moods (`MeetingMoodPalette`).
        case meeting
        /// Muted paper moods used by Vibes, History and the Ambient Timeline (`VibePalette`).
        case paper

        func color(_ mood: MeetingEmotion, _ scheme: ColorScheme) -> Color {
            switch self {
            case .meeting: return MeetingMoodPalette.color(mood, scheme: scheme)
            case .paper: return VibePalette.mood(mood, scheme)
            }
        }
    }

    let contentKey: String
    let segments: [MeetingSegment]
    let viewStart: Double
    let viewSpan: Double
    let scheme: ColorScheme
    var trackHeight: CGFloat = 8
    var tint: Tint = .meeting
    /// Calm (neutral) turns are painted faintly. Off leaves them to the track underneath.
    var paintsCalm = true

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contentKey == rhs.contentKey
            && lhs.viewStart == rhs.viewStart
            && lhs.viewSpan == rhs.viewSpan
            && lhs.scheme == rhs.scheme
            && lhs.trackHeight == rhs.trackHeight
            && lhs.tint == rhs.tint
            && lhs.paintsCalm == rhs.paintsCalm
    }

    var body: some View {
        Canvas { ctx, size in
            let track = CGRect(x: 0, y: (size.height - trackHeight) / 2, width: size.width, height: trackHeight)
            let trackPath = Path(roundedRect: track, cornerRadius: trackHeight / 2)
            ctx.fill(trackPath, with: .color((scheme == .dark ? Color.white : Color.black).opacity(0.04)))
            let binCount = max(1, Int(size.width / 3))
            let bins = MeetingMoodTimeline.bins(
                segments: segments, viewStart: viewStart, viewSpan: viewSpan, binCount: binCount)
            let binWidth = size.width / CGFloat(binCount)
            ctx.clip(to: trackPath)
            func opacity(_ bin: MeetingMoodBin) -> Double {
                bin.emotion.isExpressive
                    ? 0.22 + 0.73 * bin.intensity
                    : (scheme == .dark ? 0.08 : 0.06) + 0.06 * bin.intensity
            }
            // Merge neighbouring columns of the same mood and (quantized) strength into one rect,
            // so a turn reads as one smooth band instead of hairline-seamed columns.
            var i = 0
            while i < bins.count {
                guard let bin = bins[i], paintsCalm || bin.emotion.isExpressive else { i += 1; continue }
                let level = (opacity(bin) * 20).rounded()
                var j = i + 1
                while j < bins.count, let next = bins[j], next.emotion == bin.emotion, (opacity(next) * 20).rounded() == level {
                    j += 1
                }
                let rect = CGRect(
                    x: CGFloat(i) * binWidth, y: track.minY, width: CGFloat(j - i) * binWidth, height: trackHeight)
                ctx.fill(Path(rect), with: .color(tint.color(bin.emotion, scheme).opacity(level / 20)))
                i = j
            }
        }
        .allowsHitTesting(false)
    }
}
