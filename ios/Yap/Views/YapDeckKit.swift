import SwiftUI
import YapCore

// The hardware decks' parts: the three housings' colours, and the lamps, keys, screens and
// dials they are built from. The camera, the Ambient tab, a live meeting and a saved
// conversation are all drawn with these, in the style chosen in Settings
// (`YapHardwareDeckStyle`).
//
// A housing is what it is in Light and in Dark alike: the Monolith is anodised black and
// the Alabaster is matte white whatever the system is set to. What follows the system is
// everything around a deck. So that nothing on a deck is ever drawn for the wrong
// background, a deck sets the colour scheme of what is inside it (`yapDeckSurface`), and
// every colour on it comes from its `YapDeck`.

// MARK: - Housing

/// One hardware look: every colour a deck uses.
struct YapDeck: Equatable {
    let style: YapHardwareDeckStyle
    let dark: Bool
    let chassisTop: Color
    let chassisBottom: Color
    /// The recessed pane a transcript sits in.
    let panel: Color
    let card: Color
    let cardStroke: Color
    let seamDark: Color
    let seamLight: Color
    let ink: Color
    let ink2: Color
    let ink3: Color
    /// The pocket a key sits in.
    let well: Color
    let keyTop: Color
    let keyBottom: Color
    let keyInk: Color
    /// Silk-screened legends on the chassis.
    let engrave: Color

    var chassis: LinearGradient {
        LinearGradient(colors: [chassisTop, chassisBottom], startPoint: .top, endPoint: .bottom)
    }

    /// Where the housing turns away under itself.
    var lipShade: Color {
        switch style {
        case .monolith: return Color(hex: 0x0E0E10)
        case .teComposer: return Color(hex: 0x1F2225)
        case .alabaster: return Color(hex: 0xC9CAC8)
        }
    }

    /// The scheme everything on the deck is drawn for, whatever the system is set to.
    var scheme: ColorScheme {
        dark ? .dark : .light
    }

    /// A faint fill of the deck's own ink: a pressed-in strip, a quiet button.
    func tint(_ strength: Double = 1) -> Color {
        ink.opacity((dark ? 0.09 : 0.06) * strength)
    }

    init(_ style: YapHardwareDeckStyle) {
        self.style = style
        switch style {
        case .teComposer:
            // The dark slate sampler.
            dark = true
            chassisTop = Color(hex: 0x2E3235)
            chassisBottom = Color(hex: 0x272A2D)
            panel = Color(hex: 0x1D2023)
            card = Color(hex: 0x2A2E31)
            cardStroke = Color.white.opacity(0.07)
            seamDark = Color(hex: 0x15171A)
            seamLight = Color.white.opacity(0.07)
            ink = Color(hex: 0xECEAE4)
            ink2 = Color(hex: 0xECEAE4).opacity(0.64)
            ink3 = Color(hex: 0xECEAE4).opacity(0.4)
            well = Color(hex: 0x17191B)
            keyTop = Color(hex: 0x383C40)
            keyBottom = Color(hex: 0x2C3033)
            keyInk = Color(hex: 0xDCDAD4)
            engrave = Color(hex: 0x9FA3A6)
        case .alabaster:
            // Matte white with frosted panels.
            dark = false
            chassisTop = Color(hex: 0xE3E4E2)
            chassisBottom = Color(hex: 0xDADBD9)
            panel = Color(hex: 0xF6F6F4)
            card = Color.white
            cardStroke = Color.black.opacity(0.08)
            seamDark = Color.black.opacity(0.13)
            seamLight = Color.white.opacity(0.95)
            ink = Color(hex: 0x141414)
            ink2 = Color(hex: 0x141414).opacity(0.62)
            ink3 = Color(hex: 0x141414).opacity(0.42)
            well = Color(hex: 0xC6C7C5)
            keyTop = Color.white
            keyBottom = Color(hex: 0xEFEFED)
            keyInk = Color(hex: 0x1C1C1C)
            engrave = Color(hex: 0x6A6B69)
        case .monolith:
            // The anodised black disc deck.
            dark = true
            chassisTop = Color(hex: 0x18181B)
            chassisBottom = Color(hex: 0x141416)
            panel = Color(hex: 0x0F0F11)
            card = Color(hex: 0x1F1F22)
            cardStroke = Color.white.opacity(0.07)
            seamDark = Color(hex: 0x09090A)
            seamLight = Color.white.opacity(0.06)
            ink = Color(hex: 0xEDEDEA)
            ink2 = Color(hex: 0xEDEDEA).opacity(0.62)
            ink3 = Color(hex: 0xEDEDEA).opacity(0.4)
            well = Color(hex: 0x0A0A0B)
            keyTop = Color(hex: 0x29292C)
            keyBottom = Color(hex: 0x1F1F22)
            keyInk = Color(hex: 0xD8D8D5)
            engrave = Color(hex: 0x95958F)
        }
    }

    /// A speaker's name on this housing: "You" in the caret orange, everyone else in
    /// their own colour, tuned to read on a dark chassis or a white one.
    func voice(_ tint: YapSpeakerTint) -> Color {
        if tint == YapSpeakerPalette.you {
            return dark ? YapDeckInk.orange : YapDeckInk.orangeDeep
        }
        return (dark ? tint.textOnCharcoal : tint.textOnPaper).color
    }
}

/// The colours that are the same on every housing: the lamps and the black glass.
enum YapDeckInk {
    /// The caret orange of the app icon.
    static let orange = Color(red: 1, green: 0.353, blue: 0.122)
    static let orangeDeep = Color(red: 0.80, green: 0.25, blue: 0.05)
    static let amber = Color(red: 1, green: 0.66, blue: 0.2)
    static let red = Color(red: 0.95, green: 0.22, blue: 0.2)
    static let oled = Color(red: 0.02, green: 0.02, blue: 0.025)
    /// What is lit on black glass.
    static let glass = Color(hex: 0xF4F2EC)
    static let lamp = Color(hex: 0xF2F2EE)
    static let keyInkDark = Color(hex: 0x1C1C1C)
}

extension Font {
    /// A deck's lettering, at the size it is engraved: it does not grow with Dynamic
    /// Type, as what is printed on a device does not. What a deck says in sentences
    /// (a transcript, a caption) is set in `Font.yap` and does grow.
    static func deckUI(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func deckMono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension View {
    /// Puts what is inside a deck in the deck's own colour scheme: system colours, glass
    /// and materials in there are drawn for the housing, not for the system's appearance.
    func yapDeckSurface(_ deck: YapDeck) -> some View {
        environment(\.colorScheme, deck.scheme)
    }

    /// The bars round a deck that fills its screen are the housing's as well: the
    /// navigation bar is the top of the chassis, with the status bar readable on it.
    func yapDeckBars(_ deck: YapDeck) -> some View {
        toolbarBackground(deck.chassisTop, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(deck.scheme, for: .navigationBar)
    }

    /// The bars of a page that opens on a deck and scrolls on past it: the housing's while
    /// the deck is against them, the system's own once it is not. For a `ScrollView`.
    ///
    /// - Parameter holdsTabBar: the page has keys of the housing pinned at its foot, so the
    ///   tab bar under them is the housing's however far the page is scrolled.
    /// - Parameter holdsTop: something is pinned under the navigation bar in the deck's place, and
    ///   the bar stays the housing's over it.
    func yapDeckScrollBars(
        _ deck: YapDeck, holdsTop: Bool = false, viewport: CGFloat, deckHeight: CGFloat, holdsTabBar: Bool = false
    ) -> some View {
        modifier(YapDeckScrollBars(
            deck: deck, holdsTop: holdsTop, viewport: viewport, deckHeight: deckHeight, holdsTabBar: holdsTabBar))
    }

    /// More of the housing above a deck at the top of a page, seen where the page is pulled
    /// down. It goes with the deck: scrolled away, none of it is left behind the page.
    func yapDeckPullDown(_ deck: YapDeck) -> some View {
        background(alignment: .top) {
            deck.chassisTop
                .frame(height: 600)
                .offset(y: -600)
                .accessibilityHidden(true)
        }
    }

    /// A page that opens on a deck has the tab bar over it: the bar is the housing's too,
    /// or its labels are dark on dark.
    func yapDeckTabBar(_ deck: YapDeck) -> some View {
        modifier(YapDeckTabBar(deck: deck))
    }
}

extension EnvironmentValues {
    /// Whether the tab a view is in is the one on screen. Set by `YapRootView`.
    @Entry var yapIsTabShown = true
    /// Whether the navigation bar is still the housing's over the deck of this page. Set by
    /// `yapDeckScrollBars`.
    @Entry var yapIsDeckShown = true
}

private struct YapDeckTabBar: ViewModifier {
    let deck: YapDeck

    @Environment(\.yapIsTabShown) private var isShown

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // The foot of the housing, behind the bar's glass: what scrolls under it is
                // not seen through it, as at the top.
                YapDeckSeam(deck: deck)
                    .background(deck.chassisBottom, ignoresSafeAreaEdges: .bottom)
            }
            // Only from the tab on screen. The one bar is shared: another housing chosen in
            // Settings changed the bar from behind it, and the selected tab lost its color.
            .toolbarColorScheme(isShown ? deck.scheme : nil, for: .tabBar)
    }
}

/// See `yapDeckScrollBars`. What it keeps is two booleans (`YapDeckEdges`): the page is
/// drawn again when a bar changes hands, and never for a scroll in between.
private struct YapDeckScrollBars: ViewModifier {
    let deck: YapDeck
    let holdsTop: Bool
    let viewport: CGFloat
    let deckHeight: CGFloat
    let holdsTabBar: Bool

    @Environment(\.yapIsTabShown) private var isShown
    @State private var edges = YapDeckEdges()

    private var coversTop: Bool { holdsTop || edges.coversTop }
    private var coversBottom: Bool { holdsTabBar || edges.coversBottom }

    func body(content: Content) -> some View {
        tracked(content)
            .environment(\.yapIsDeckShown, coversTop)
            .modifier(YapDeckScrollEdgeEffects(coversTop: coversTop, coversBottom: coversBottom))
            // Both plates are the page's own and fade: a bar's background cannot be
            // animated, and one that is set never goes back to being the system's glass.
            .overlay(alignment: .top) {
                Color.clear
                    .frame(height: 1)
                    .frame(maxWidth: .infinity)
                    .background(deck.chassisTop, ignoresSafeAreaEdges: .top)
                    .opacity(coversTop ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Always there, seen or not, so that the page never changes its height.
                YapDeckSeam(deck: deck)
                    .background(deck.chassisBottom, ignoresSafeAreaEdges: .bottom)
                    .opacity(coversBottom ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .animation(.easeInOut(duration: 0.2), value: YapDeckEdges(coversTop: coversTop, coversBottom: coversBottom))
            .toolbarBackground(coversTop ? .hidden : .automatic, for: .navigationBar)
            .toolbarColorScheme(coversTop ? deck.scheme : nil, for: .navigationBar)
            // Only from the tab on screen: the one bar is shared (`YapDeckTabBar`).
            .toolbarColorScheme(isShown && coversBottom ? deck.scheme : nil, for: .tabBar)
    }

    @ViewBuilder
    private func tracked(_ content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: YapDeckEdges.self) { [viewport, deckHeight] geometry in
                Self.edges(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    viewport: viewport, deckHeight: deckHeight
                )
            } action: { _, next in
                edges = next
            }
        } else {
            content.onPreferenceChange(YapDeckOffsetKey.self) { offset in
                let next = Self.edges(offset: offset, viewport: viewport, deckHeight: deckHeight)
                if next != edges { edges = next }
            }
        }
    }

    private static func edges(offset: CGFloat, viewport: CGFloat, deckHeight: CGFloat) -> YapDeckEdges {
        YapDeckEdges(
            offset: Double(offset), viewport: Double(viewport), deckHeight: Double(deckHeight),
            lip: Double(YapDeckLip.height)
        )
    }
}

/// iOS 26 blurs and dims a page where it goes under a bar. Under the housing there is
/// nothing to see through: its plates are opaque, and the effect would only smear their edge.
/// Once the housing is off the navigation bar, the page's own text goes under that bar, and
/// is cut off there cleanly.
private struct YapDeckScrollEdgeEffects: ViewModifier {
    let coversTop: Bool
    let coversBottom: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .scrollEdgeEffectStyle(.hard, for: .top)
                .scrollEdgeEffectHidden(coversTop, for: .top)
                .scrollEdgeEffectHidden(coversBottom, for: .bottom)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// How far the page is scrolled, for iOS 17, which has no `onScrollGeometryChange`. The
/// deck says so while it is on the page; with it gone, the page is past it.
struct YapDeckOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

/// The foot of a housing that a page carries on under: the chassis turns down over rounded
/// corners, with a lit edge, and stands a little above the page.
struct YapDeckLip: View {
    static let height: CGFloat = 24
    static let radius: CGFloat = 26

    let deck: YapDeck

    @Environment(\.colorScheme) private var scheme

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(bottomLeadingRadius: Self.radius, bottomTrailingRadius: Self.radius, style: .continuous)
    }

    var body: some View {
        shape
            .fill(LinearGradient(
                colors: [deck.chassisBottom, deck.lipShade], startPoint: .center, endPoint: .bottom))
            // The edge that catches the light, on the turn and not along the sides.
            .overlay {
                shape
                    .strokeBorder(deck.dark ? Color.white.opacity(0.13) : Color.black.opacity(0.14), lineWidth: 0.75)
                    .mask(LinearGradient(
                        stops: [.init(color: .clear, location: 0.35), .init(color: .black, location: 1)],
                        startPoint: .top, endPoint: .bottom))
            }
            // Taller than what is seen of it, so that its corners have a side to turn from.
            .frame(height: Self.height + Self.radius)
            .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.2), radius: 12, y: 7)
            .frame(height: Self.height, alignment: .bottom)
            .accessibilityHidden(true)
    }
}

/// The beat of every running clock on a deck. They all change on the same instant: two
/// clocks of one recording that start their own second each show different times.
enum YapDeckTick {
    static var second: PeriodicTimelineSchedule {
        .init(from: Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down)), by: 1)
    }
}

// MARK: - Lettering and Lamps

/// What is printed on a deck: a key's name, a reading. A word or two in the system face, as
/// they are written, with figures that do not jump about as they count.
///
/// It is as wide as its words. One that may be short of room is `fitted`: it takes the room
/// it is given and grows smaller before it is ever cut short.
struct YapDeckLegend: View {
    let text: String
    var size: CGFloat = 11.5
    var color: Color
    var weight: Font.Weight = .medium
    var fitted = false

    init(_ text: String, size: CGFloat = 11.5, color: Color, weight: Font.Weight = .medium, fitted: Bool = false) {
        self.text = text
        self.size = size
        self.color = color
        self.weight = weight
        self.fitted = fitted
    }

    var body: some View {
        let label = Text(text)
            .font(.deckUI(size, weight).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
        if fitted {
            // Smaller for want of width only: its height is its own, or a page short of
            // room would shrink it to nothing with the width to spare.
            label.minimumScaleFactor(0.75).fixedSize(horizontal: false, vertical: true)
        } else {
            label.fixedSize()
        }
    }
}

/// An engraved hairline: a dark cut with a lit far lip.
struct YapDeckSeam: View {
    let deck: YapDeck

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(deck.seamDark).frame(height: 1)
            Rectangle().fill(deck.seamLight).frame(height: 0.5)
        }
        .accessibilityHidden(true)
    }
}

/// A lamp. It is lit for something that is so right now (recording, listening, paused, the
/// mode in use) and is never there for decoration: a key with nothing to say has none.
struct YapDeckLED: View {
    let deck: YapDeck
    var color: Color = YapDeckInk.orange
    var on = true
    var size: CGFloat = 5

    var body: some View {
        Circle()
            .fill(on ? color : (deck.dark ? Color.white.opacity(0.17) : Color.black.opacity(0.17)))
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .fill(Color.white.opacity(on ? 0.6 : 0))
                    .frame(width: size * 0.34, height: size * 0.34)
                    .offset(x: -size * 0.13, y: -size * 0.13)
            )
            .shadow(color: on ? color.opacity(0.95) : .clear, radius: size * 0.6)
            .shadow(color: on ? color.opacity(0.5) : .clear, radius: size * 1.5)
            .accessibilityHidden(true)
    }
}

/// A perforated speaker grille: round holes on a square pitch, each with a lit lower lip.
struct YapDeckGrille: View {
    let deck: YapDeck
    var pitch: CGFloat = 6
    var dot: CGFloat = 3.2

    var body: some View {
        Canvas { ctx, size in
            let cols = max(1, Int((size.width - dot) / pitch) + 1)
            let rows = max(1, Int((size.height - dot) / pitch) + 1)
            let ox = (size.width - (CGFloat(cols - 1) * pitch + dot)) / 2
            let oy = (size.height - (CGFloat(rows - 1) * pitch + dot)) / 2
            let hole = deck.dark ? Color.black.opacity(0.66) : Color.black.opacity(0.26)
            for r in 0..<rows {
                for c in 0..<cols {
                    let rect = CGRect(x: ox + CGFloat(c) * pitch, y: oy + CGFloat(r) * pitch, width: dot, height: dot)
                    ctx.fill(Path(ellipseIn: rect.offsetBy(dx: 0, dy: 0.7)), with: .color(deck.seamLight))
                    ctx.fill(Path(ellipseIn: rect), with: .color(hole))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Keys

enum YapDeckKeyTone {
    case plain, ivory, orange

    func cap(_ deck: YapDeck) -> [Color] {
        switch self {
        case .plain: return [deck.keyTop, deck.keyBottom]
        case .ivory: return [Color(hex: 0xF3F0E8), Color(hex: 0xDEDAD0)]
        case .orange: return [Color(red: 1, green: 0.42, blue: 0.19), Color(red: 0.93, green: 0.3, blue: 0.08)]
        }
    }

    func ink(_ deck: YapDeck) -> Color {
        switch self {
        case .plain: return deck.keyInk
        case .ivory: return YapDeckInk.keyInkDark
        case .orange: return .white
        }
    }
}

/// What one key of a deck is and does.
struct YapDeckKey: Identifiable {
    let id: String
    /// What is printed on it, or under it on a round key.
    var label: String
    var symbol: String
    var tone: YapDeckKeyTone = .plain
    /// The symbol's own colour on a round key, when it is not the key's ink.
    var tint: Color?
    /// Lit while what the key stands for is going on. `nil` the rest of the time, and on
    /// a key that only does something.
    var lamp: Color?
    var isEnabled = true
    var accessibilityLabel: String
    /// What the key does not print: how many marks there are, that something is ready.
    var accessibilityValue = ""
    var accessibilityHint = ""
    var action: () -> Void
    /// Pressing and holding, when the key does something else then.
    var holdAction: (() -> Void)?
    /// What holding it does, in words, for VoiceOver's actions.
    var holdLabel = "Record Clip"
}

/// A key goes down a little when it is pressed.
struct YapDeckPressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.955 : 1)
            .brightness(configuration.isPressed ? -0.05 : 0)
            .opacity(isEnabled ? 1 : 0.42)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

/// A key as a button. One that does something else when it is held does that after a
/// moment's hold, and then not what a press does as well when the finger comes up.
private struct YapDeckKeyButton<Label: View>: View {
    let key: YapDeckKey
    @ViewBuilder var label: Label

    @State private var wasHeld = false

    var body: some View {
        Button {
            if wasHeld {
                wasHeld = false
                return
            }
            YapHaptics.light()
            key.action()
        } label: {
            label
        }
        .buttonStyle(YapDeckPressStyle())
        .disabled(!key.isEnabled)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                guard key.isEnabled, let hold = key.holdAction else { return }
                wasHeld = true
                YapHaptics.medium()
                hold()
            }
        )
        .accessibilityLabel(key.accessibilityLabel)
        .accessibilityValue(key.accessibilityValue)
        .accessibilityHint(key.accessibilityHint)
        .accessibilityActions {
            if let hold = key.holdAction, key.isEnabled {
                Button(key.holdLabel, action: hold)
            }
        }
        .accessibilityIdentifier(key.id)
    }
}

/// A square key in its pocket, with its name and its symbol on it.
struct YapDeckPad: View {
    let deck: YapDeck
    let key: YapDeckKey
    var height: CGFloat = 78
    var legendSize: CGFloat = 12
    var symbolSize: CGFloat = 16
    /// The name is under the pad, as on a round key: for one too narrow to have it on it.
    var isLegendBelow = false

    var body: some View {
        YapDeckKeyButton(key: key) {
            if isLegendBelow {
                VStack(spacing: 7) {
                    keycap
                    YapDeckLegend(key.label, color: deck.ink2, fitted: true)
                }
                .contentShape(Rectangle())
            } else {
                keycap.contentShape(Rectangle())
            }
        }
    }

    private var keycap: some View {
        let cap = key.tone.cap(deck)
        let ink = key.tone.ink(deck)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(deck.well)
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(LinearGradient(colors: cap, startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(deck.dark ? 0.2 : 0.9), Color.white.opacity(0)],
                                startPoint: .top, endPoint: .center),
                            lineWidth: 1)
                )
                .shadow(color: .black.opacity(deck.dark ? 0.6 : 0.2), radius: 1.2, y: 1.6)
                .padding(3)
            if isLegendBelow {
                Image(systemName: key.symbol)
                    .font(.system(size: symbolSize, weight: .medium))
                    .foregroundStyle(ink.opacity(0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let lamp = key.lamp {
                    YapDeckLED(deck: deck, color: lamp).padding(9)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    YapDeckLegend(key.label, size: legendSize, color: ink, weight: .semibold, fitted: true)
                    Spacer(minLength: 0)
                    HStack {
                        if let lamp = key.lamp {
                            YapDeckLED(deck: deck, color: lamp)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: key.symbol)
                            .font(.system(size: symbolSize, weight: .medium))
                            .foregroundStyle(ink.opacity(0.82))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 9)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }
}

/// A round matte key in a recessed pocket, legend beneath.
struct YapDeckRoundKey: View {
    let deck: YapDeck
    let key: YapDeckKey
    var size: CGFloat = 54

    var body: some View {
        YapDeckKeyButton(key: key) {
            cap.contentShape(Rectangle())
        }
    }

    private var cap: some View {
        VStack(spacing: 7) {
            ZStack {
                Circle()
                    .fill(deck.well)
                    .frame(width: size + 10, height: size + 10)
                    .overlay(
                        Circle().strokeBorder(
                            LinearGradient(
                                colors: [Color.black.opacity(deck.dark ? 0.7 : 0.22), Color.white.opacity(deck.dark ? 0.1 : 0.9)],
                                startPoint: .top, endPoint: .bottom),
                            lineWidth: 1)
                    )
                Circle()
                    .fill(LinearGradient(colors: key.tone.cap(deck), startPoint: .top, endPoint: .bottom))
                    .frame(width: size, height: size)
                    .overlay(
                        Circle().strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(deck.dark && key.tone == .plain ? 0.16 : 0.9), Color.white.opacity(0)],
                                startPoint: .top, endPoint: .center),
                            lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(deck.dark ? 0.6 : 0.2), radius: 2, y: 2)
                Image(systemName: key.symbol)
                    .font(.system(size: size * 0.32, weight: .medium))
                    .foregroundStyle(key.tint ?? key.tone.ink(deck))
            }
            if !key.label.isEmpty {
                HStack(spacing: 5) {
                    if let lamp = key.lamp {
                        YapDeckLED(deck: deck, color: lamp, size: 4.5)
                    }
                    YapDeckLegend(key.label, color: deck.ink2)
                }
            }
        }
    }
}

/// Square keys side by side.
struct YapDeckPadRow: View {
    let deck: YapDeck
    let keys: [YapDeckKey]
    var height: CGFloat = 78

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(keys) { key in
                YapDeckPad(deck: deck, key: key, height: height)
            }
        }
    }
}

/// Round keys in their pockets, spread across the width.
struct YapDeckRoundRow: View {
    let deck: YapDeck
    let keys: [YapDeckKey]
    var size: CGFloat = 54

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(keys) { key in
                YapDeckRoundKey(deck: deck, key: key, size: size)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

/// A row of a deck's keys, as its housing has them: square pads on the sampler, round
/// keys on the other two.
struct YapDeckKeyRow: View {
    let deck: YapDeck
    let keys: [YapDeckKey]

    var body: some View {
        switch deck.style {
        case .teComposer:
            YapDeckPadRow(deck: deck, keys: keys)
                .padding(.horizontal, 14)
        case .alabaster:
            YapDeckRoundRow(deck: deck, keys: keys)
                .padding(.horizontal, 14)
        case .monolith:
            YapDeckRoundRow(deck: deck, keys: keys)
                .padding(.horizontal, 10)
        }
    }
}

/// A rotary knob: skirt and cap.
struct YapDeckKnob: View {
    let deck: YapDeck
    var tone: YapDeckKeyTone = .plain
    var size: CGFloat = 50

    private var colors: [Color] {
        switch tone {
        case .orange: return [Color(red: 1, green: 0.45, blue: 0.22), Color(red: 0.9, green: 0.28, blue: 0.07)]
        case .ivory: return [Color(hex: 0xF7F5EF), Color(hex: 0xD9D5CB)]
        default: return deck.dark ? [Color(hex: 0x3D4145), Color(hex: 0x222528)] : [Color.white, Color(hex: 0xE2E2E0)]
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(deck.well).frame(width: size + 8, height: size + 8)
            Circle()
                .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                .frame(width: size, height: size)
                .shadow(color: .black.opacity(deck.dark ? 0.6 : 0.25), radius: 3, y: 3)
            Circle()
                .fill(LinearGradient(colors: [colors[0], colors[1]], startPoint: .bottom, endPoint: .top))
                .frame(width: size * 0.6, height: size * 0.6)
                .overlay(Circle().strokeBorder(Color.white.opacity(deck.dark ? 0.1 : 0.7), lineWidth: 0.5))
        }
        .frame(width: size + 8, height: size + 8)
    }
}

// MARK: - Screens

/// A black glass screen set into the chassis.
struct YapDeckOLED<Content: View>: View {
    var radius: CGFloat = 14
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(YapDeckInk.oled))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.04), .clear],
                            startPoint: .topLeading, endPoint: UnitPoint(x: 0.6, y: 0.6))
                    )
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.15), Color.white.opacity(0.04)],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .padding(2.5)
            .background(RoundedRectangle(cornerRadius: radius + 2.5, style: .continuous).fill(Color.black))
            // What is on black glass is always drawn for black.
            .environment(\.colorScheme, .dark)
    }
}

/// The microphone's level as bars, oldest on the left. Live: older bars fade and the
/// newest are accented. Played: bars up to `played` are solid and the rest dim.
struct YapDeckLevelBars: View {
    /// Oldest first, each 0 to 1. Spread over however many bars there is room for.
    var levels: [Double]
    var color: Color = .white
    var accent: Color = YapDeckInk.orange
    var dim: Color = Color.white.opacity(0.22)
    var barWidth: CGFloat = 2
    var gap: CGFloat = 2
    var accentCount = 4
    var played: Double?

    var body: some View {
        Canvas { ctx, size in
            let n = max(1, Int((size.width + gap) / (barWidth + gap)))
            for i in 0..<n {
                let level = Self.level(at: i, of: n, in: levels, live: played == nil)
                let h = max(2, CGFloat(level) * size.height)
                let rect = CGRect(
                    x: CGFloat(i) * (barWidth + gap), y: (size.height - h) / 2, width: barWidth, height: h)
                let t = Double(i) / Double(max(1, n - 1))
                let c: Color
                if let played {
                    c = t <= played ? color : dim
                } else {
                    c = i >= n - accentCount && level > 0.07 ? accent : color.opacity(0.28 + 0.72 * t)
                }
                ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(c))
            }
        }
        .accessibilityHidden(true)
    }

    /// The level bar `index` of `count` shows. Live, the newest levels are on the right and
    /// what there is no level for yet is silence; played, the levels are the whole
    /// recording, spread across the width.
    static func level(at index: Int, of count: Int, in levels: [Double], live: Bool) -> Double {
        guard !levels.isEmpty else { return 0 }
        if live {
            let offset = index - (count - levels.count)
            return offset >= 0 && offset < levels.count ? levels[offset] : 0
        }
        let position = Double(index) / Double(max(1, count - 1)) * Double(levels.count - 1)
        return levels[min(levels.count - 1, max(0, Int(position.rounded())))]
    }
}

/// Text on a 5×7 dot matrix, unlit dots faintly visible.
struct YapDeckDotMatrix: View {
    let text: String
    var pitch: CGFloat = 2
    var lit: Color = .white
    var unlit: Color = Color.white.opacity(0.075)

    var body: some View {
        let cols = Self.columns(for: text)
        Canvas { ctx, _ in
            let d = pitch * 0.8
            for (x, col) in cols.enumerated() {
                for y in 0..<7 {
                    let r = CGRect(
                        x: CGFloat(x) * pitch + (pitch - d) / 2, y: CGFloat(y) * pitch + (pitch - d) / 2,
                        width: d, height: d)
                    ctx.fill(Path(ellipseIn: r), with: .color(col[y] ? lit : unlit))
                }
            }
        }
        .frame(width: CGFloat(cols.count) * pitch, height: 7 * pitch)
        .accessibilityHidden(true)
    }

    /// How wide `text` is at `pitch`.
    static func width(of text: String, pitch: CGFloat) -> CGFloat {
        CGFloat(columns(for: text).count) * pitch
    }

    static func columns(for text: String) -> [[Bool]] {
        var out: [[Bool]] = [Array(repeating: false, count: 7)]
        for ch in text.uppercased() {
            let rows = (glyphs[ch] ?? glyphs[" "]!).map { Array($0) }
            for x in 0..<rows[0].count {
                out.append(rows.map { $0[x] == "1" })
            }
            out.append(Array(repeating: false, count: 7))
        }
        return out
    }

    static let glyphs: [Character: [String]] = [
        "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
        "B": ["11110", "10001", "10001", "11110", "10001", "10001", "11110"],
        "C": ["01110", "10001", "10000", "10000", "10000", "10001", "01110"],
        "D": ["11110", "10001", "10001", "10001", "10001", "10001", "11110"],
        "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
        "F": ["11111", "10000", "10000", "11110", "10000", "10000", "10000"],
        "G": ["01110", "10001", "10000", "10111", "10001", "10001", "01111"],
        "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
        "I": ["111", "010", "010", "010", "010", "010", "111"],
        "J": ["00111", "00010", "00010", "00010", "00010", "10010", "01100"],
        "K": ["10001", "10010", "10100", "11000", "10100", "10010", "10001"],
        "L": ["10000", "10000", "10000", "10000", "10000", "10000", "11111"],
        "M": ["10001", "11011", "10101", "10101", "10001", "10001", "10001"],
        "N": ["10001", "11001", "10101", "10011", "10001", "10001", "10001"],
        "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
        "P": ["11110", "10001", "10001", "11110", "10000", "10000", "10000"],
        "Q": ["01110", "10001", "10001", "10001", "10101", "10010", "01101"],
        "R": ["11110", "10001", "10001", "11110", "10100", "10010", "10001"],
        "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
        "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
        "U": ["10001", "10001", "10001", "10001", "10001", "10001", "01110"],
        "V": ["10001", "10001", "10001", "10001", "10001", "01010", "00100"],
        "W": ["10001", "10001", "10001", "10101", "10101", "11011", "10001"],
        "X": ["10001", "10001", "01010", "00100", "01010", "10001", "10001"],
        "Y": ["10001", "10001", "01010", "00100", "00100", "00100", "00100"],
        "Z": ["11111", "00001", "00010", "00100", "01000", "10000", "11111"],
        "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
        "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
        "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
        "3": ["11110", "00001", "00001", "01110", "00001", "00001", "11110"],
        "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
        "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
        "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
        "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
        "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
        "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
        ":": ["0", "0", "1", "0", "1", "0", "0"],
        "·": ["000", "000", "000", "010", "000", "000", "000"],
        " ": ["00", "00", "00", "00", "00", "00", "00"],
        "-": ["0000", "0000", "0000", "1111", "0000", "0000", "0000"],
        "/": ["00001", "00001", "00010", "00100", "01000", "10000", "10000"],
        ".": ["0", "0", "0", "0", "0", "0", "1"],
    ]
}

/// A black glass pill with dot-matrix lettering. The lettering is made smaller when the
/// pill is too narrow for it at `pitch`, and is never cut off.
struct YapDeckMatrixPill: View {
    let text: String
    var pitch: CGFloat = 2.5
    var width: CGFloat?
    var height: CGFloat = 54
    var lamp: Color?

    var body: some View {
        let inset = height * 0.34
        let lampWidth: CGFloat = lamp == nil ? 0 : pitch * 5.4
        let fitted: CGFloat = {
            guard let width else { return pitch }
            let room = width - inset * 2 - lampWidth
            let needed = YapDeckDotMatrix.width(of: text, pitch: 1)
            return needed > 0 ? min(pitch, max(1.2, room / needed)) : pitch
        }()
        ZStack {
            Capsule().fill(Color.black)
            Capsule()
                .strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 1)
            HStack(spacing: fitted * 3) {
                if let lamp {
                    Circle().fill(lamp).frame(width: fitted * 2.4, height: fitted * 2.4)
                        .shadow(color: lamp.opacity(0.9), radius: 3)
                }
                YapDeckDotMatrix(text: text, pitch: fitted)
                    .shadow(color: Color.white.opacity(0.35), radius: 1.5)
            }
            .padding(.horizontal, inset)
        }
        .frame(width: width, height: height)
        .fixedSize(horizontal: width == nil, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// Ticks, arcs and dot rings drawn about a centre. Angles are clockwise from twelve o'clock.
struct YapDeckDial {
    let ctx: GraphicsContext
    let centre: CGPoint

    func point(_ radius: CGFloat, _ degrees: Double) -> CGPoint {
        let a = (degrees - 90) * .pi / 180
        return CGPoint(x: centre.x + radius * CGFloat(cos(a)), y: centre.y + radius * CGFloat(sin(a)))
    }

    func tick(_ degrees: Double, from r1: CGFloat, to r2: CGFloat, _ color: Color, width: CGFloat = 1) {
        var p = Path()
        p.move(to: point(r1, degrees))
        p.addLine(to: point(r2, degrees))
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    func dot(_ degrees: Double, radius: CGFloat, size: CGFloat, _ color: Color) {
        let c = point(radius, degrees)
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size)), with: .color(color))
    }

    func arc(radius: CGFloat, from a1: Double, to a2: Double, _ color: Color, width: CGFloat = 1.5) {
        var p = Path()
        p.addArc(center: centre, radius: radius, startAngle: .degrees(a1 - 90), endAngle: .degrees(a2 - 90), clockwise: false)
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

// MARK: - The Matte-White Housing

/// The dot-matrix pill in the recess the white housing has for it.
struct YapDeckRecessedPill: View {
    let text: String
    var pitch: CGFloat = 2.7
    var height: CGFloat = 46
    var lamp: Color?

    var body: some View {
        YapDeckMatrixPill(text: text, pitch: pitch, height: height, lamp: lamp)
            .padding(5)
            .background(
                Capsule()
                    .fill(LinearGradient(colors: [Color(hex: 0xE2E3E1), Color(hex: 0xD6D7D5)], startPoint: .top, endPoint: .bottom))
            )
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [Color.black.opacity(0.16), Color.white], startPoint: .top, endPoint: .bottom),
                    lineWidth: 1)
            )
    }
}

/// The white panel the lower half of the alabaster deck is moulded from.
struct YapDeckAlabasterPanel: View {
    var radius: CGFloat = 30
    /// Where the panel is seen to end, on a page that scrolls on past the deck.
    var footRadius: CGFloat = 0

    var body: some View {
        shape
            .fill(LinearGradient(colors: [Color(hex: 0xFAFAF9), Color(hex: 0xF0F0EE)], startPoint: .top, endPoint: .bottom))
            .overlay(
                shape.strokeBorder(Color.black.opacity(0.09), lineWidth: 0.75)
            )
            .padding(.horizontal, 8)
            .accessibilityHidden(true)
    }

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: radius, bottomLeadingRadius: footRadius,
            bottomTrailingRadius: footRadius, topTrailingRadius: radius, style: .continuous
        )
    }
}

// MARK: - Transcript and Attachments

/// A time in the gutter of a transcript.
struct YapDeckTimeStamp: View {
    let deck: YapDeck
    let time: String
    var lit = false

    var body: some View {
        Text(time)
            .font(.deckMono(10))
            .foregroundStyle(lit ? YapDeckInk.orange : deck.ink3)
            .frame(width: 38, alignment: .leading)
    }
}

/// One turn of a transcript on a deck: when, who, and what was said.
struct YapDeckTurnRow: View {
    let deck: YapDeck
    let time: String
    let name: String
    let nameColor: Color
    let text: String
    var size: CGFloat = 14.5
    /// Still being spoken: the stamp is lit and an orange caret follows the last word.
    var live = false
    var dim = false
    var lineLimit: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            YapDeckTimeStamp(deck: deck, time: time, lit: live)
            Text("\(Text(name).font(.yap(size - 0.5, .semibold, relativeTo: .subheadline, limit: 1.25)).foregroundStyle(nameColor))  \(Text(text).foregroundStyle(deck.ink))\(Text(live ? " ▍" : "").foregroundStyle(YapDeckInk.orange))")
                .font(.yap(size, relativeTo: .subheadline, limit: 1.25))
                .lineSpacing(2.5)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(dim ? 0.74 : 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A photo or a clip that has landed in the stream: its picture, what kind it is, and what
/// it says.
struct YapDeckVisualCard: View {
    let deck: YapDeck
    let moment: YapVisualMoment
    let detail: String
    /// Something still to come of it: that it is waiting to sync.
    var status: String?

    var body: some View {
        HStack(spacing: 11) {
            YapDeckVisualThumb(moment: moment, width: 84, height: 58, radius: 6)
            VStack(alignment: .leading, spacing: 4.5) {
                Text(moment.displayLabel)
                    .font(.deckUI(13.5, .semibold))
                    .foregroundStyle(deck.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(.deckUI(12))
                    .foregroundStyle(deck.ink2)
                    .lineLimit(1)
                if let status {
                    YapDeckLegend(status, size: 11, color: deck.ink3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(deck.card))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(deck.cardStroke, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(deck.dark ? 0.25 : 0.06), radius: 3, y: 1.5)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A photo, or a clip's poster frame, at any shape. A clip says how long it is. Of a locked moment
/// its colours and a lock and nothing else, from the same update of the screen on that the lock is
/// in: the photo does not fade out (`YapVisualThumbnail`).
struct YapDeckVisualThumb: View {
    let moment: YapVisualMoment
    var width: CGFloat?
    var height: CGFloat
    var radius: CGFloat = 7
    var showsDuration = true

    private let maxPixel: Int
    @State private var picture: YapDecodedPicture?
    @ObservedObject private var looks = YapLookSwitches.shared

    /// `isJournal`: as large as the page is wide, and decoded with the pixels for it.
    init(
        moment: YapVisualMoment, width: CGFloat? = nil, height: CGFloat, radius: CGFloat = 7, showsDuration: Bool = true, isJournal: Bool = false
    ) {
        self.moment = moment
        self.width = width
        self.height = height
        self.radius = radius
        self.showsDuration = showsDuration
        let points = max(width ?? 0, height), scale = UITraitCollection.current.displayScale
        maxPixel = isJournal
            ? YapThumbnailBucket.journalPixels(points: points, scale: scale) : YapThumbnailBucket.pixels(points: points, scale: scale)
        _picture = State(initialValue: .ready(for: moment, maxPixel: maxPixel))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if moment.isLocked {
                YapLockedMomentFace(moment: moment, glyph: max(10, min(width ?? height, height) * 0.26))
                    .transition(.identity)
            } else {
                VibePaletteGradient(palette: moment.displayPalette)
                    .overlay {
                        if let picture, picture.shows(moment) {
                            Image(uiImage: picture.image)
                                .resizable()
                                .scaledToFill()
                                .transition(.identity)
                        }
                    }
                    .transition(.identity)
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(shape)
        // What is cut off of a wide picture is not there for a finger either: it would take the taps
        // of the one beside it.
        .contentShape(shape)
        .overlay(alignment: .bottomTrailing) {
            if showsDuration, !moment.isLocked, let video = moment.video {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill").font(.system(size: 6.5, weight: .bold))
                    Text(video.durationLabel).font(.deckMono(8.5, .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.66), in: Capsule())
                .padding(4)
            }
        }
        .accessibilityHidden(true)
        .task(id: YapDecodedPicture.key(of: moment, maxPixel: maxPixel, looks.rules)) {
            let loaded = await YapDecodedPicture.load(for: moment, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            picture = loaded
        }
    }
}
