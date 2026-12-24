import SwiftUI
#if canImport(YapCore)
import YapCore
#endif

/// A Day Chord in the journal: when the day was busy, as bars, over the colours of its photos. Quiet,
/// without a label, and the same on iPhone and Mac: this file is in both, byte for byte.
public struct YapDayChordStrip: View {
    private let chord: YapDayChord
    private let ink: Color
    private let mood: (String) -> Color?
    private let band: CGFloat

    /// - Parameters:
    ///   - ink: for what nobody knows the mood of.
    ///   - mood: the tone of a mood on this page, by its name on the wire.
    public init(_ chord: YapDayChord, ink: Color, band: CGFloat = 5, mood: @escaping (String) -> Color?) {
        self.chord = chord
        self.ink = ink
        self.band = band
        self.mood = mood
    }

    public var body: some View {
        Canvas { context, size in
            let hasTones = !chord.tones.isEmpty
            let room = hasTones ? size.height - band - 5 : size.height
            if !chord.beats.isEmpty, room > 0 {
                let step = size.width / CGFloat(chord.beats.count), thick = min(5, max(2, step * 0.42))
                for (place, beat) in chord.beats.enumerated() {
                    let isQuiet = beat.level <= 0
                    let wide = isQuiet ? 2 : thick
                    let tall = isQuiet ? 2 : max(thick, room * CGFloat(beat.level))
                    let frame = CGRect(x: (CGFloat(place) + 0.5) * step - wide / 2, y: room - tall, width: wide, height: tall)
                    let color = isQuiet ? ink.opacity(0.16) : beat.mood.flatMap(mood) ?? ink.opacity(0.42)
                    context.fill(Path(roundedRect: frame, cornerRadius: wide / 2), with: .color(color))
                }
            }
            guard hasTones else { return }
            let strip = CGRect(x: 0, y: size.height - band, width: size.width, height: band)
            context.clip(to: Path(roundedRect: strip, cornerRadius: band / 2))
            var x: CGFloat = 0
            for share in YapCardGrid.shares(chord.tones.map(\.weight)) {
                let tone = chord.tones[share.offset], width = size.width * CGFloat(share.width)
                let color = Color(.sRGB, red: Double(tone.red) / 255, green: Double(tone.green) / 255, blue: Double(tone.blue) / 255)
                context.fill(Path(CGRect(x: x, y: strip.minY, width: width + 1, height: band)), with: .color(color))
                x += width
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Day Chord")
        .accessibilityValue(chord.spoken())
    }
}
