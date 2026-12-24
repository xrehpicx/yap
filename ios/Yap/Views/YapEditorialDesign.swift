import SwiftUI
import UIKit
import YapCore

// The pieces the Meetings and Ambient tabs are drawn with, brought over from Yap for Mac:
// the warm paper and charcoal canvas, cards with a hairline, the cover sleeve and the wash
// of a cover behind the navigation bar, the mood ribbon, and the few buttons that carry the
// caret orange. Orange means "you", "live", "now" and the one thing that starts a recording.
// Nothing else is orange.

// MARK: - Type

extension Font {
    /// The system face at a size of Yap's own, growing with Dynamic Type like the text
    /// style it stands beside. It grows no further than `limit` times its size, so a
    /// timestamp in the gutter cannot push the column it sits in off the screen.
    static func yap(
        _ size: CGFloat,
        _ weight: Font.Weight = .regular,
        mono: Bool = false,
        relativeTo style: UIFont.TextStyle = .body,
        limit: CGFloat = 1.4
    ) -> Font {
        let scaled = min(UIFontMetrics(forTextStyle: style).scaledValue(for: size), size * limit)
        return .system(size: scaled, weight: weight, design: mono ? .monospaced : .default)
    }
}

/// The type of the Ambient timeline: one voice, nothing under 12 pt, and large enough for the largest
/// text sizes, which `Font.yap` alone stops well short of.
enum YapJournalType {
    static var dayStrong: Font { .yap(28, .bold, relativeTo: .title1, limit: 1.5) }
    static var dayLight: Font { .yap(28, relativeTo: .title1, limit: 1.5) }
    static var summary: Font { .yap(15, relativeTo: .subheadline, limit: 2) }
    static var summaryStrong: Font { .yap(15, .medium, relativeTo: .subheadline, limit: 2) }
    static var headline: Font { .yap(17, .semibold, relativeTo: .headline, limit: 2.4) }
    static var reading: Font { .yap(16, relativeTo: .callout, limit: 2.4) }
    static var excerpt: Font { .yap(15, relativeTo: .subheadline, limit: 2.4) }
    static var meta: Font { .yap(13, relativeTo: .footnote, limit: 2).monospacedDigit() }
    static var notice: Font { .yap(13, .medium, relativeTo: .footnote, limit: 2) }
    static var speaker: Font { .yap(13, .semibold, relativeTo: .footnote, limit: 2) }
    static var whisper: Font { .yap(12, relativeTo: .caption1, limit: 2).monospacedDigit() }
}

// MARK: - Palette

enum YapEditorialPalette {
    /// `#FF5A1F`, the caret orange.
    static let accent = Color(red: 1, green: 0.353, blue: 0.122)
    /// `#121212`: what is written on the orange. White on it is too faint to read small.
    static let accentInk = Color(red: 0.071, green: 0.071, blue: 0.071)

    /// Warm paper `#F7F3EA` in Light, deep charcoal `#131315` in Dark.
    static let canvas = dynamic(light: UIColor(red: 0.969, green: 0.953, blue: 0.918, alpha: 1),
                                dark: UIColor(red: 0.075, green: 0.075, blue: 0.082, alpha: 1))
    /// A card that sits on the canvas: `#FEFEFE` and `#1D1D1F`.
    static let card = dynamic(light: UIColor(white: 0.995, alpha: 1),
                              dark: UIColor(red: 0.114, green: 0.114, blue: 0.122, alpha: 1))
    /// A recessed well in a card or on the canvas.
    static let stage = dynamic(light: UIColor(white: 0, alpha: 0.035), dark: UIColor(white: 1, alpha: 0.05))
    /// A control resting on a card.
    static let control = dynamic(light: UIColor(white: 0, alpha: 0.055), dark: UIColor(white: 1, alpha: 0.10))
    static let hairline = dynamic(light: UIColor(white: 0, alpha: 0.08), dark: UIColor(white: 1, alpha: 0.10))
    static let faintHairline = dynamic(light: UIColor(white: 0, alpha: 0.06), dark: UIColor(white: 1, alpha: 0.06))
    /// `#121212` on paper, near white on charcoal.
    static let ink = dynamic(light: UIColor(red: 0.071, green: 0.071, blue: 0.071, alpha: 1),
                             dark: UIColor(white: 0.96, alpha: 1))
    /// Everything written under or beside `ink`. The system's secondary is 3.3:1 on paper; this is 6.7:1.
    static let ink2 = dynamic(light: UIColor(red: 0.071, green: 0.071, blue: 0.071, alpha: 0.7),
                              dark: UIColor(white: 0.96, alpha: 0.7))
    /// The ochre for words. On paper `ochre` itself is for glyphs and rings only.
    static let ochreInk = dynamic(light: UIColor(red: 0.498, green: 0.353, blue: 0.122, alpha: 1),
                                  dark: UIColor(red: 0.847, green: 0.690, blue: 0.416, alpha: 1))
    /// The quiet ochre of something left open: a thing to do, a question nobody answered.
    static let ochre = dynamic(light: UIColor(red: 0.604, green: 0.443, blue: 0.188, alpha: 1),
                               dark: UIColor(red: 0.847, green: 0.690, blue: 0.416, alpha: 1))
    /// The red a recording is stopped with.
    static let stop = Color(uiColor: .systemRed)

    static let cardRadius: CGFloat = 14
    /// How far the page's content sits from the screen's edges.
    static let margin: CGFloat = 18

    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    /// The muted tones a mood has on paper, as Yap for Mac draws Vibes and the Ambient timeline.
    static func paperMood(_ mood: YapVibeMood, _ scheme: ColorScheme) -> Color {
        let hex: UInt32
        switch (mood, scheme == .dark) {
        case (.neutral, true): hex = 0x8EB1C7
        case (.happy, true): hex = 0xA3BE8C
        case (.surprised, true): hex = 0xD8B06A
        case (.sad, true): hex = 0xA99CCB
        case (.angry, true): hex = 0xC97566
        case (.neutral, false): hex = 0x4F7A94
        case (.happy, false): hex = 0x5E7F4A
        case (.surprised, false): hex = 0x9A7130
        case (.sad, false): hex = 0x6C5E98
        case (.angry, false): hex = 0xA2493A
        }
        return Color(hex: hex)
    }

    /// The saturated tones of a meeting under review.
    static func meetingMood(_ mood: YapVibeMood, _ scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        switch mood {
        case .happy: return dark ? Color(red: 0.96, green: 0.72, blue: 0.27) : Color(red: 0.84, green: 0.55, blue: 0.06)
        case .surprised: return dark ? Color(red: 0.30, green: 0.80, blue: 0.58) : Color(red: 0.10, green: 0.60, blue: 0.40)
        case .angry: return dark ? Color(red: 0.95, green: 0.38, blue: 0.45) : Color(red: 0.80, green: 0.18, blue: 0.28)
        case .sad: return dark ? Color(red: 0.55, green: 0.60, blue: 0.98) : Color(red: 0.33, green: 0.38, blue: 0.86)
        case .neutral: return dark ? .white : .black
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension YapSpeakerTint {
    var fillColor: Color { fill.color }

    /// The speaker's name. "You" stays exactly the caret orange; everyone else is pulled
    /// towards ink until it reads at 12 pt.
    func textColor(_ scheme: ColorScheme) -> Color {
        if self == YapSpeakerPalette.you { return YapEditorialPalette.accent }
        return (scheme == .dark ? textOnCharcoal : textOnPaper).color
    }
}

// MARK: - Surfaces

/// The warm paper or charcoal page everything on these tabs sits on.
struct YapEditorialCanvas: ViewModifier {
    func body(content: Content) -> some View {
        content.background(YapEditorialPalette.canvas.ignoresSafeArea())
    }
}

/// A card: the elevated surface, a continuous 14 pt corner and a half-point rim.
struct YapEditorialCard: ViewModifier {
    var radius: CGFloat = YapEditorialPalette.cardRadius
    /// A cover's color washed over the card, for the deck under a meeting's hero.
    var wash: Color? = nil

    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape.fill(YapEditorialPalette.card)
                if let wash {
                    shape.fill(wash.opacity(scheme == .dark ? 0.14 : 0.08))
                }
            }
            .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
            .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.05), radius: 5, y: 2)
    }
}

/// A card of the Ambient timeline: 20 pt corners and a soft shadow on paper, its own tone alone on
/// charcoal. It has an edge only for whoever asked for more contrast.
struct AmbientJournalCard: ViewModifier {
    static let radius: CGFloat = 20
    /// The day's color, over an opened moment.
    var wash: Color? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(shape)
            .background {
                shape.fill(YapEditorialPalette.card)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.05), radius: 8, y: 2)
                if let wash { shape.fill(wash.opacity(scheme == .dark ? 0.08 : 0.05)) }
            }
            .overlay {
                if contrast == .increased { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 1) }
            }
            .contentShape(.contextMenuPreview, shape)
    }
}

/// Glass under a control that floats over the page, and the regular material before there was any.
private struct YapFloatingGlass: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            material(content)
        }
        #else
        material(content)
        #endif
    }

    private func material(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
    }
}

extension View {
    func ambientJournalCard(wash: Color? = nil) -> some View {
        modifier(AmbientJournalCard(wash: wash))
    }

    func yapEditorialCanvas() -> some View {
        modifier(YapEditorialCanvas())
    }

    func yapEditorialCard(radius: CGFloat = YapEditorialPalette.cardRadius, wash: Color? = nil) -> some View {
        modifier(YapEditorialCard(radius: radius, wash: wash))
    }

    /// For a `ScrollView` whose page ends under the floating tab bar: the last row comes to
    /// rest clear of the bar, and what goes under the bar fades there instead of being cut.
    func yapFloatingBarClearance() -> some View {
        modifier(YapFloatingBarClearance())
    }
}

private struct YapFloatingBarClearance: ViewModifier {
    func body(content: Content) -> some View {
        let clear = content.contentMargins(.bottom, 24, for: .scrollContent)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            clear.scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            clear
        }
        #else
        clear
        #endif
    }
}

/// A half-point rule.
struct YapHairline: View {
    var faint = false

    var body: some View {
        Rectangle()
            .fill(faint ? YapEditorialPalette.faintHairline : YapEditorialPalette.hairline)
            .frame(height: 0.5)
            .accessibilityHidden(true)
    }
}

// MARK: - Buttons

/// A quiet button on a card: a soft fill and a hairline, the label in ink. `tint` colors
/// the label only, for Stop.
struct YapMatteButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var height: CGFloat = 36

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        configuration.label
            .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.2))
            .foregroundStyle(tint ?? YapEditorialPalette.ink)
            .lineLimit(1)
            // Three of these share a row on a narrow iPhone: a word shrinks before it is cut.
            .minimumScaleFactor(0.82)
            .padding(.horizontal, 10)
            .frame(minHeight: height)
            .background(shape.fill(YapEditorialPalette.control))
            .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(shape)
    }
}

/// A filter chip: orange-tinted when it is the one chosen.
struct YapChipButtonStyle: ButtonStyle {
    var selected: Bool

    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .font(.yap(13, .medium, relativeTo: .footnote, limit: 1.25))
            // The orange itself is too light for 13 pt on paper: its ink-ward shade there.
            .foregroundStyle(selected ? selectedLabel : YapEditorialPalette.ink.opacity(0.85))
            .lineLimit(1)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(
                shape.fill(selected
                    ? YapEditorialPalette.accent.opacity(scheme == .dark ? 0.2 : 0.14)
                    : YapEditorialPalette.control)
            )
            .overlay {
                shape.strokeBorder(
                    selected ? YapEditorialPalette.accent.opacity(0.55) : YapEditorialPalette.hairline,
                    lineWidth: 0.5
                )
            }
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(shape)
    }

    private var selectedLabel: Color {
        scheme == .dark ? YapEditorialPalette.accent : Color(hex: 0xB23A0C)
    }
}

/// Plain words that can be tapped, as the Mac's timeline has them: "Copy", "Bookmark",
/// "Open →". No fill and no border.
struct YapQuietActionStyle: ButtonStyle {
    var emphasized = false
    var destructive = false

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.yap(13, .medium, relativeTo: .footnote, limit: 1.25))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(color)
            .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.4)
            // Tall enough to be hit with a thumb, however small the word.
            .frame(minHeight: 34)
            .contentShape(Rectangle())
    }

    private var color: Color {
        if destructive { return YapEditorialPalette.stop }
        return emphasized ? YapEditorialPalette.ink : Color.secondary
    }
}

/// "All   Bookmarked 3   Visuals 2": a filter in plain words. The chosen one is ink with a
/// 1.5 pt rule under it.
struct YapTextFilterTab: View {
    let title: String
    var count: Int? = nil
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.yap(14, selected ? .semibold : .medium, relativeTo: .subheadline, limit: 1.25))
                if let count {
                    Text("\(count)")
                        .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.25))
                        .opacity(0.75)
                }
            }
            .foregroundStyle(selected ? YapEditorialPalette.ink : Color.secondary)
            .padding(.bottom, 5)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(selected ? YapEditorialPalette.ink : Color.clear)
                    .frame(height: 1.5)
            }
            .frame(minHeight: 36, alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Search Field

/// A search field that sits on the canvas: a recessed well, no chrome.
struct YapEditorialSearchField: View {
    let prompt: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var onCancel: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.2))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(prompt, text: $text)
                    .font(.yap(15, relativeTo: .subheadline))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused(isFocused)
                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 11)
            .frame(minHeight: 38)
            .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(YapEditorialPalette.faintHairline, lineWidth: 0.5)
            }
            if let onCancel {
                Button("Cancel", action: onCancel)
                    .buttonStyle(YapQuietActionStyle(emphasized: true))
            }
        }
    }
}

// MARK: - Cover Sleeve

/// A cover as a record sleeve: a continuous rounded square with a light catch along its top
/// edge and a glass rim. It shows the cover the paired Mac painted, or a photo chosen as a
/// day's cover; until there is one, one of ten dark-grounded gradients picked by the id.
struct YapEditorialCoverSleeve: View {
    enum Style {
        /// 46 pt, in a row of the Meetings list. No glow: a halo behind a thumbnail is a smudge.
        case crispThumb
        /// 44 pt, beside the Ambient tab's date.
        case ambientSmall
        /// 56 pt, in a row of Vibes.
        case vibesRow
        /// 92 pt, where there is nothing to list yet.
        case heroMedium
        /// 132 pt, today at the top of Vibes.
        case vibesHero
        /// 148 pt, a day in Vibes.
        case vibesCard
        /// 200 pt, centered at the top of a meeting's page.
        case heroLarge

        var side: CGFloat {
            switch self {
            case .crispThumb: return 46
            case .ambientSmall: return 44
            case .vibesRow: return 56
            case .heroMedium: return 92
            case .vibesHero: return 132
            case .vibesCard: return 148
            case .heroLarge: return 200
            }
        }

        var radius: CGFloat {
            switch self {
            case .crispThumb, .ambientSmall: return 8
            case .vibesRow: return 10
            case .heroMedium: return 14
            case .vibesHero, .vibesCard: return 16
            case .heroLarge: return 22
            }
        }

        var bloomRadius: CGFloat {
            switch self {
            case .crispThumb, .vibesRow: return 0
            case .ambientSmall: return 11
            case .vibesCard: return 12
            case .heroMedium: return 18
            case .vibesHero: return 24
            case .heroLarge: return 34
            }
        }

        var bloomY: CGFloat {
            switch self {
            case .crispThumb, .vibesRow: return 0
            case .ambientSmall: return 5
            case .vibesCard: return 6
            case .heroMedium: return 8
            case .vibesHero: return 12
            case .heroLarge: return 18
            }
        }

        /// How large the cover is decoded: three pixels a point and no more.
        var pixels: Int {
            Int(side * 3)
        }
    }

    /// The meeting's or the day's id: which gradient it gets.
    let seed: String
    var title: String = ""
    var reference: YapArtworkReference? = nil
    /// The cover's own colors, for the glow. The gradient's are used without one.
    var palette: YapVibesPalette? = nil
    var localCoverFilename: String? = nil
    /// The cover Yap composed for a meeting on this iPhone.
    var generated: YapGeneratedCover? = nil
    var style: Style = .crispThumb
    /// Drawn on the gradient while there is no cover.
    var glyph: String? = nil
    var isLocked = false

    @Environment(\.colorScheme) private var scheme

    private var hasCover: Bool {
        reference != nil || localCoverFilename != nil || generated != nil
    }

    var body: some View {
        let side = style.side
        let shape = RoundedRectangle(cornerRadius: style.radius, style: .continuous)
        let triad = YapCuratedCovers.triad(forID: seed, title: title)
        let bloom = (hasCover ? palette?.dominant : nil)?.color ?? triad.body.color

        ZStack {
            if isLocked {
                YapEditorialPalette.stage
                Image(systemName: "lock.fill")
                    .font(.system(size: side * 0.3, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                LinearGradient(
                    colors: [triad.ground.color, triad.body.color],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [triad.glow.color.opacity(0.46), .clear],
                    center: UnitPoint(x: 0.78, y: 0.24),
                    startRadius: 1,
                    endRadius: side * 0.88
                )
                if hasCover {
                    YapCoverPicture(
                        reference: reference,
                        palette: palette ?? triad.palette,
                        localCoverFilename: localCoverFilename,
                        generated: generated,
                        pixels: style.pixels
                    )
                } else if let glyph {
                    Image(systemName: glyph)
                        .font(.system(size: side * (style == .heroLarge ? 0.22 : 0.32), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
            // The light catching the top edge.
            VStack(spacing: 0) {
                LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 1)
                Spacer(minLength: 0)
            }
            .allowsHitTesting(false)
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(scheme == .dark ? 0.30 : 0.42), location: 0),
                        .init(color: .white.opacity(0.14), location: 0.35),
                        .init(color: .white.opacity(scheme == .dark ? 0.18 : 0.10), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: style == .heroLarge ? 1 : 0.5
            )
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0.34 : 0.16), radius: 1.5, y: 1)
        .shadow(
            color: .black.opacity(style == .heroLarge ? (scheme == .dark ? 0.4 : 0.2) : 0),
            radius: 16, y: 10
        )
        .shadow(
            color: bloom.opacity(isLocked || style.bloomRadius == 0 ? 0 : (scheme == .dark ? 0.34 : 0.18)),
            radius: style.bloomRadius,
            y: style.bloomY
        )
        .accessibilityHidden(true)
    }
}

// MARK: - Covers Composed Here

/// A cover Yap composed on this iPhone: its file, and the recipe it was made from. When a
/// meeting gets another cover the file keeps its name, so the recipe is what tells a view
/// that the picture is a new one.
struct YapGeneratedCover: Equatable, Hashable {
    var url: URL
    var signature: String
}

extension YapMeetingCover {
    var generatedCover: YapGeneratedCover? {
        guard source == .generated, let localCoverURL, let signature else { return nil }
        return YapGeneratedCover(url: localCoverURL, signature: signature)
    }
}

/// The picture of a cover, whichever kind it is: one composed here, a photo, or the one
/// the paired Mac painted. Whatever it is drawn over shows until it is there.
struct YapCoverPicture: View {
    var reference: YapArtworkReference? = nil
    var palette: YapVibesPalette
    var localCoverFilename: String? = nil
    var generated: YapGeneratedCover? = nil
    /// No cover is decoded larger than this on a side.
    var pixels: Int = 600

    var body: some View {
        // A photo the user picked comes before anything else.
        if localCoverFilename == nil, let generated {
            YapGeneratedCoverImage(cover: generated, pixels: pixels)
        } else {
            YapArtworkView(
                reference: reference, palette: palette, localCoverFilename: localCoverFilename, maxPixel: pixels
            )
        }
    }
}

/// A cover composed here, read from `Caches/meeting-covers/`: from memory with no wait,
/// from disk a moment later, fading in over what is under it.
struct YapGeneratedCoverImage: View {
    let cover: YapGeneratedCover
    let pixels: Int

    @State private var image: UIImage?
    @State private var shown: YapGeneratedCover?

    init(cover: YapGeneratedCover, pixels: Int) {
        self.cover = cover
        self.pixels = pixels
        // A cover that is already decoded is there on the first frame, with no fade.
        let ready = YapMeetingArtworkGenerator.shared.memoryImage(at: cover.url, signature: cover.signature, maxPixel: pixels)
        _image = State(initialValue: ready)
        _shown = State(initialValue: ready == nil ? nil : cover)
    }

    var body: some View {
        Color.clear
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
            .task(id: cover) {
                if shown == cover, image != nil { return }
                let loaded = await YapMeetingArtworkGenerator.shared.image(
                    at: cover.url, signature: cover.signature, maxPixel: pixels
                )
                guard !Task.isCancelled, let loaded else { return }
                // The first cover fades in over the gradient; a new one over the old.
                withAnimation(.easeOut(duration: 0.35)) {
                    image = loaded
                    shown = cover
                }
            }
    }
}

extension YapEditorialCoverSleeve {
    /// The sleeve of a meeting in the library, with whichever cover it shows.
    init(meeting entry: YapMeetingLibraryEntry, style: Style, glyph: String? = nil) {
        self.init(
            seed: entry.id,
            title: entry.title,
            reference: entry.cover.reference,
            palette: entry.cover.palette,
            localCoverFilename: entry.cover.photoFilename,
            generated: entry.cover.generatedCover,
            style: style,
            glyph: glyph,
            isLocked: entry.isLocked || entry.cover.source == .hidden
        )
    }
}

extension YapCoverCrownBackdrop {
    /// The wash behind a meeting's page, from whichever cover it shows.
    init(meeting entry: YapMeetingLibraryEntry, height: CGFloat = 340) {
        self.init(
            seed: entry.id,
            title: entry.title,
            reference: entry.cover.reference,
            palette: entry.cover.palette,
            localCoverFilename: entry.cover.photoFilename,
            generated: entry.cover.generatedCover,
            height: height
        )
    }
}

// MARK: - Cover Crown

/// The cover as weather: a blurred wash of it across the top of the page, behind the
/// navigation bar, fading into the canvas with no edge. Without a cover it is the same
/// gradient the sleeve wears.
struct YapCoverCrownBackdrop: View {
    let seed: String
    var title: String = ""
    var reference: YapArtworkReference? = nil
    var palette: YapVibesPalette? = nil
    var localCoverFilename: String? = nil
    /// The cover Yap composed for a meeting on this iPhone.
    var generated: YapGeneratedCover? = nil
    var height: CGFloat = 340
    /// Comes up out of the canvas instead of starting at full strength: for a page where
    /// something else ends above it, and not the navigation bar.
    var risesFromCanvas = false
    /// How strong it is, where more than a title is written over it.
    var strength: Double? = nil

    @Environment(\.colorScheme) private var scheme

    private var hasCover: Bool {
        reference != nil || localCoverFilename != nil || generated != nil
    }

    var body: some View {
        let triad = YapCuratedCovers.triad(forID: seed, title: title)
        // Never so strong that the title over it is hard to read, in either appearance.
        let strength = self.strength ?? (scheme == .dark ? 0.52 : 0.30)
        ZStack {
            if hasCover {
                ZStack {
                    // Under a cover composed here, until it is decoded: its own colors.
                    VibePaletteGradient(palette: palette ?? triad.palette)
                    YapCoverPicture(
                        reference: reference,
                        palette: palette ?? triad.palette,
                        localCoverFilename: localCoverFilename,
                        generated: generated,
                        // It is about to be blurred: the size of a row's will do.
                        pixels: 168
                    )
                }
                .scaleEffect(1.16)
                .blur(radius: 46, opaque: true)
                .opacity(strength)
            } else {
                // The same gradient the sleeve wears, so the page and its cover agree.
                let top = triad.body.color
                let side = triad.glow.color
                LinearGradient(
                    colors: [top.opacity(strength * 0.92), side.opacity(strength * 0.5), .clear],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [side.opacity(strength * 0.55), .clear],
                    center: UnitPoint(x: 0.8, y: 0.16),
                    startRadius: 10,
                    endRadius: 300
                )
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipped()
        // A straight fade of the alpha: full under the bar, nothing where the page begins.
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(risesFromCanvas ? 0 : 1), location: 0),
                    .init(color: .black.opacity(0.86), location: 0.3),
                    .init(color: .black.opacity(0.4), location: 0.68),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Mood Ribbon

/// One canvas of mood: bands over a faint track, each in its mood's color, neighbours of
/// the same mood drawn as one. 8 pt on a meeting's page, 4 pt on the Ambient timeline.
struct YapEditorialMoodRibbon: View {
    enum Tint: Equatable {
        /// The muted tones of the Ambient timeline and Vibes.
        case paper
        /// The saturated tones of a meeting under review.
        case meeting
        /// The cover's two main colors, start to end, so the deck goes with the sleeve.
        case cover(YapVibesPalette)
    }

    let bands: [YapMoodBand]
    var height: CGFloat = 8
    var tint: Tint = .paper

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            let track = CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
            let trackPath = Path(roundedRect: track, cornerRadius: height / 2)
            context.fill(trackPath, with: .color((scheme == .dark ? Color.white : Color.black).opacity(0.06)))
            context.clip(to: trackPath)
            for band in bands {
                guard let mood = band.mood else { continue }
                let rect = CGRect(
                    x: track.minX + CGFloat(band.start) * size.width,
                    y: track.minY,
                    width: max(1, CGFloat(band.end - band.start) * size.width),
                    height: height
                )
                context.fill(Path(rect), with: .color(color(mood, at: (band.start + band.end) / 2)))
            }
        }
        .frame(height: max(height, 4))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func color(_ mood: YapVibeMood, at fraction: Double) -> Color {
        let isCalm = mood == .neutral
        switch tint {
        case .paper:
            return YapEditorialPalette.paperMood(mood, scheme).opacity(isCalm ? 0.5 : 0.92)
        case .meeting:
            // Calm is ink, and faint: the track with a little more weight.
            return YapEditorialPalette.meetingMood(mood, scheme).opacity(isCalm ? 0.14 : 0.9)
        case .cover(let palette):
            let from = palette.dominant
            let to = palette.accent
            let blended = Color(
                .sRGB,
                red: from.r + (to.r - from.r) * fraction,
                green: from.g + (to.g - from.g) * fraction,
                blue: from.b + (to.b - from.b) * fraction,
                opacity: 1
            )
            return blended.opacity(isCalm ? 0.5 : 0.92)
        }
    }
}

/// Which moods a ribbon shows, named: a mood is never told by its color alone.
struct YapMoodLegend: View {
    let moods: [YapVibeMood]
    var tint: YapEditorialMoodRibbon.Tint = .paper
    var ink: Color = .secondary

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VibeFlowLayout(spacing: 12, lineSpacing: 4) {
            ForEach(YapVibeMood.scaleOrder.filter(moods.contains), id: \.self) { mood in
                HStack(spacing: 5) {
                    Circle()
                        .fill(dot(mood))
                        .frame(width: 6, height: 6)
                    Text(mood.label)
                        .font(.yap(12, relativeTo: .caption1))
                        .foregroundStyle(ink)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Moods: " + YapVibeMood.scaleOrder.filter(moods.contains).map(\.label).joined(separator: ", "))
    }

    private func dot(_ mood: YapVibeMood) -> Color {
        tint == .meeting
            ? YapEditorialPalette.meetingMood(mood, scheme).opacity(mood == .neutral ? 0.3 : 1)
            : YapEditorialPalette.paperMood(mood, scheme)
    }
}

// MARK: - Live Marks

/// The 2 by 12 caret of the app icon, blinking while Yap is listening.
struct YapAmbientCaret: View {
    var animate = true
    var height: CGFloat = 12

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDim = false

    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(YapEditorialPalette.accent)
            .frame(width: 2, height: height)
            .opacity(animate && !reduceMotion && isDim ? 0.15 : 1)
            .onAppear { sync() }
            .onChange(of: animate) { _, _ in sync() }
            .accessibilityHidden(true)
    }

    private func sync() {
        var still = Transaction(animation: nil)
        still.disablesAnimations = true
        withTransaction(still) { isDim = false }
        guard animate, !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
            isDim = true
        }
    }
}

/// A dot that breathes while something is being recorded.
struct YapPulsingDot: View {
    var color: Color = YapEditorialPalette.accent
    var size: CGFloat = 8
    var isActive = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(isActive ? (isDim && !reduceMotion ? 0.35 : 1) : 0.35)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    isDim = true
                }
            }
            .accessibilityHidden(true)
    }
}

/// The microphone's level as a row of segments, lit from the left.
struct YapLiveLevelBar: View {
    var level: Double
    var isActive: Bool
    var segments = 14
    var tint: Color = YapEditorialPalette.accent

    var body: some View {
        let lit = isActive ? Int((min(1, max(0, level * 1.25 + 0.08)) * Double(segments)).rounded()) : 0
        HStack(spacing: 2) {
            ForEach(0..<segments, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(index < lit ? tint : YapEditorialPalette.control)
                    .frame(width: 3, height: 12)
            }
        }
        .animation(.linear(duration: 0.12), value: lit)
        .accessibilityHidden(true)
    }
}

// MARK: - Small Parts

/// A count set in the monospaced face beside a heading: "Meetings 12".
struct YapCountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.yap(12, .medium, mono: true, relativeTo: .caption1, limit: 1.25))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityLabel("\(count)")
    }
}

/// The people of a conversation, each with the dot of their color.
struct YapSpeakerLegend: View {
    let speakers: [String]
    let tints: [String: YapSpeakerTint]

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VibeFlowLayout(spacing: 12, lineSpacing: 4) {
            ForEach(speakers, id: \.self) { speaker in
                let tint = YapSpeakerPalette.tint(for: speaker, in: tints)
                HStack(spacing: 5) {
                    Circle()
                        .fill(tint.fillColor)
                        .frame(width: 6, height: 6)
                    Text(speaker)
                        .font(.yap(13, .medium, relativeTo: .footnote))
                        .foregroundStyle(tint.textColor(scheme))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speakers: " + speakers.joined(separator: ", "))
    }
}

/// A small capsule that names something: a mood, a kind, a tag.
struct YapEditorialTag: View {
    let title: String
    var systemImage: String? = nil
    var dot: Color? = nil
    var tint: Color? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let dot {
                Circle().fill(dot).frame(width: 6, height: 6)
            }
            if let systemImage {
                Image(systemName: systemImage)
                    .imageScale(.small)
            }
            Text(title)
                .lineLimit(1)
        }
        .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.25))
        .foregroundStyle(tint ?? Color.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background((tint ?? YapEditorialPalette.ink).opacity(tint == nil ? 0.055 : 0.12), in: Capsule())
    }
}

/// A heading inside a page: small, semibold, in the secondary color, with a count.
struct YapEditorialSectionHeader: View {
    let title: String
    var count: Int? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.4)
            if let count {
                Text("\(count)")
                    .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A caption shown for a moment over the page: "Copied".
struct YapEditorialToast: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.yap(13, .medium, relativeTo: .footnote))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .modifier(YapFloatingGlass())
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}
