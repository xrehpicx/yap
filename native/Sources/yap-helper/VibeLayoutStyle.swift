import SwiftUI

// MARK: - Vibes Layout Style & Shared Design Tokens

enum VibeLayoutStyle: String, Codable, CaseIterable, Identifiable {
    case almanac
    case portrait
    case instrument
    case journal
    case poster
    case orbit
    case spotlight

    static let storageKey = "yap.vibes.layoutStyle"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .almanac: return "Almanac"
        case .portrait: return "Portrait / Field"
        case .instrument: return "Instrument"
        case .journal: return "Journal"
        case .poster: return "Poster"
        case .orbit: return "Orbit"
        case .spotlight: return "Spotlight"
        }
    }

    var subtitle: String {
        switch self {
        case .almanac: return "Zero-card editorial ledger, index gutter & blinking caret."
        case .portrait: return "Warm fixed portrait pane with a smooth calm curve."
        case .instrument: return "Analog needle meter, 14-ch LED EQ & fader mixer."
        case .journal: return "Editorial voice diary with collapsed quiet days."
        case .poster: return "Swiss typographic poster with cropped score & ruler."
        case .orbit: return "Your circle mapped around you with 14-day rim beads."
        case .spotlight: return "Social-first ranked circle with inline honor ribbons."
        }
    }
}

enum VibePalette {
    static let moodOrder: [MeetingEmotion] = [.neutral, .happy, .surprised, .sad, .angry]

    static func paper(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.clear
            : Color.clear
    }

    static func warmPane(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.032)
            : Color.black.opacity(0.028)
    }

    static func panel(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.black.opacity(0.10)
            : Color.black.opacity(0.025)
    }

    static func popoverSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.125)
            : Color(red: 0.969, green: 0.953, blue: 0.918)
    }

    static func miniatureBackdrop(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.11)
            : Color(red: 0.969, green: 0.953, blue: 0.918)
    }

    static func ink(_ scheme: ColorScheme, opacity: Double = 1.0) -> Color {
        let base = scheme == .dark
            ? Color(red: 0.957, green: 0.957, blue: 0.949) // #F4F4F2
            : Color(red: 0.078, green: 0.078, blue: 0.075) // #141413
        return base.opacity(opacity)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.09)
    }

    static func specular(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.70)
    }

    static func mood(_ mood: MeetingEmotion, _ scheme: ColorScheme) -> Color {
        if scheme == .dark {
            switch mood {
            case .neutral:   return Color(red: 0.557, green: 0.694, blue: 0.780) // #8EB1C7 mist
            case .happy:     return Color(red: 0.639, green: 0.745, blue: 0.549) // #A3BE8C sage
            case .surprised: return Color(red: 0.847, green: 0.690, blue: 0.416) // #D8B06A ochre
            case .sad:       return Color(red: 0.663, green: 0.612, blue: 0.796) // #A99CCB heather
            case .angry:     return Color(red: 0.788, green: 0.459, blue: 0.400) // #C97566 terracotta
            }
        } else {
            switch mood {
            case .neutral:   return Color(red: 0.310, green: 0.478, blue: 0.580) // #4F7A94
            case .happy:     return Color(red: 0.369, green: 0.498, blue: 0.290) // #5E7F4A
            case .surprised: return Color(red: 0.604, green: 0.443, blue: 0.188) // #9A7130
            case .sad:       return Color(red: 0.424, green: 0.369, blue: 0.596) // #6C5E98
            case .angry:     return Color(red: 0.635, green: 0.286, blue: 0.227) // #A2493A
            }
        }
    }

    static func awardCode(_ id: String) -> String {
        switch id {
        case "chillest": return "CHL"
        case "upbeat": return "UPB"
        case "serious": return "INT"
        case "reflective": return "REF"
        default: return String(id.prefix(3)).uppercased()
        }
    }

    static func ribbonLabel(_ id: String) -> String {
        switch id {
        case "chillest": return "Chillest"
        case "upbeat": return "Most upbeat"
        case "serious": return "Most intense"
        case "reflective": return "Reflective"
        default: return id.capitalized
        }
    }
}

// MARK: - Inline Vibes Layout Switcher Popover

/// Compact inline popover listing all 7 `VibeLayoutStyle` layouts with live instant switching.
/// Bound to `@AppStorage(VibeLayoutStyle.storageKey)` and mirrored into `AppStore` so Settings stays in sync.
struct VibeLayoutSwitcherPopover: View {
    let selection: VibeLayoutStyle
    let onSelect: (VibeLayoutStyle) -> Void
    @AppStorage(VibeLayoutStyle.storageKey) private var storedStyleRaw: String = VibeLayoutStyle.almanac.rawValue
    @Environment(\.colorScheme) private var scheme
    @State private var hoveredStyle: VibeLayoutStyle? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Vibes layout")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("7 styles")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)

            Rectangle()
                .fill(VibePalette.hairline(scheme))
                .frame(height: 0.5)

            VStack(spacing: 1.5) {
                ForEach(VibeLayoutStyle.allCases) { style in
                    let isSelected = selection == style
                    let isHovered = hoveredStyle == style
                    Button {
                        storedStyleRaw = style.rawValue
                        onSelect(style)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                                .frame(width: 12)
                                .opacity(isSelected ? 1 : 0)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(style.title)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                Text(style.subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(
                                    isSelected
                                        ? Palette.accent.opacity(scheme == .dark ? 0.14 : 0.10)
                                        : (isHovered ? Color.primary.opacity(scheme == .dark ? 0.07 : 0.05) : .clear)
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveredStyle = $0 ? style : (hoveredStyle == style ? nil : hoveredStyle) }
                }
            }
        }
        .padding(10)
        .frame(width: 262)
        .background(VibePalette.popoverSurface(scheme))
    }
}

// MARK: - Settings Layout Picker

struct VibeLayoutStylePicker: View {
    @Binding var selection: VibeLayoutStyle

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
            alignment: .leading,
            spacing: 10
        ) {
            ForEach(VibeLayoutStyle.allCases) { style in
                VibeLayoutStyleCard(style: style, selected: selection == style) {
                    withAnimation(.snappy(duration: 0.2)) {
                        selection = style
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice Vibes layout style")
    }
}

private struct VibeLayoutStyleCard: View {
    let style: VibeLayoutStyle
    let selected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                VibeLayoutMiniature(style: style)
                    .frame(height: 76)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(style.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        if style == .almanac {
                            Text("Default")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.accent)
                            .opacity(selected ? 1 : 0)
                    }
                    Text(style.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                shape.fill(
                    selected
                        ? Palette.accent.opacity(scheme == .dark ? 0.11 : 0.07)
                        : Surface.card(scheme).opacity(hovering ? 1 : 0.86)
                )
            )
            .overlay(
                shape.strokeBorder(
                    selected
                        ? Palette.accent.opacity(0.75)
                        : (hovering ? Color.primary.opacity(0.18) : Surface.hairline(scheme)),
                    lineWidth: selected ? 1.2 : 0.6
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct VibeLayoutMiniature: View {
    let style: VibeLayoutStyle
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        ZStack {
            shape.fill(VibePalette.miniatureBackdrop(scheme))
            content
                .padding(8)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(VibePalette.hairline(scheme), lineWidth: 0.5))
    }

    @ViewBuilder
    private var content: some View {
        let ink = VibePalette.ink(scheme)
        let ink3 = VibePalette.ink(scheme, opacity: 0.35)
        let line = VibePalette.hairline(scheme)
        let calm = VibePalette.mood(.neutral, scheme)
        let upbeat = VibePalette.mood(.happy, scheme)
        let refl = VibePalette.mood(.sad, scheme)

        switch style {
        case .almanac:
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    Text("01")
                        .font(.system(size: 7, design: .monospaced))
                        .foregroundStyle(ink3)
                        .frame(width: 14, alignment: .leading)
                    HStack(spacing: 2) {
                        Text("94")
                            .font(.system(size: 15, weight: .light).monospacedDigit())
                            .foregroundStyle(ink)
                        Rectangle().fill(Palette.accent).frame(width: 1.5, height: 12)
                    }
                    Text("Zen Operator")
                        .font(.system(size: 8.5, design: .serif))
                        .italic()
                        .foregroundStyle(ink.opacity(0.7))
                    Spacer()
                }
                Rectangle().fill(line).frame(height: 0.5)
                HStack(alignment: .bottom, spacing: 6) {
                    Text("02")
                        .font(.system(size: 7, design: .monospaced))
                        .foregroundStyle(ink3)
                        .frame(width: 14, alignment: .leading)
                    HStack(alignment: .bottom, spacing: 4) {
                        ForEach(0..<10, id: \.self) { i in
                            if [2, 5, 6, 8, 9].contains(i) {
                                RoundedRectangle(cornerRadius: 0.5)
                                    .fill(i == 9 ? Palette.accent : calm)
                                    .frame(width: 1.5, height: i == 8 ? 14 : (i == 9 ? 10 : 7))
                            } else {
                                Circle().fill(ink3.opacity(0.5)).frame(width: 1.5, height: 1.5)
                            }
                        }
                    }
                    Spacer()
                }
                Rectangle().fill(line).frame(height: 0.5)
                HStack(spacing: 6) {
                    Text("03")
                        .font(.system(size: 7, design: .monospaced))
                        .foregroundStyle(ink3)
                        .frame(width: 14, alignment: .leading)
                    Circle().fill(Palette.accent).frame(width: 3, height: 3)
                    RoundedRectangle(cornerRadius: 1).fill(calm).frame(width: 24, height: 2)
                    Spacer()
                    RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 14, height: 2)
                }
            }

        case .portrait:
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Zen")
                        .font(.system(size: 8, design: .serif))
                        .foregroundStyle(ink)
                    Text("94%")
                        .font(.system(size: 14, weight: .ultraLight).monospacedDigit())
                        .foregroundStyle(ink)
                    Spacer()
                    HStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 1).fill(calm).frame(width: 14, height: 2)
                        RoundedRectangle(cornerRadius: 1).fill(upbeat).frame(width: 22, height: 2)
                    }
                }
                .padding(5)
                .frame(width: 52, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 4).fill(VibePalette.warmPane(scheme)))
                Rectangle().fill(line).frame(width: 0.5)
                VStack(alignment: .leading, spacing: 6) {
                    Canvas { ctx, size in
                        var p = Path()
                        p.move(to: CGPoint(x: 2, y: size.height * 0.3))
                        p.addCurve(
                            to: CGPoint(x: size.width - 2, y: size.height * 0.25),
                            control1: CGPoint(x: size.width * 0.35, y: size.height * 0.7),
                            control2: CGPoint(x: size.width * 0.65, y: size.height * 0.1)
                        )
                        ctx.stroke(p, with: .color(calm), lineWidth: 1.2)
                    }
                    .frame(height: 22)
                    HStack(spacing: 4) {
                        Circle().fill(calm).frame(width: 4, height: 4)
                        RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 22, height: 2)
                        Spacer()
                        Circle().fill(upbeat).frame(width: 4, height: 4)
                        RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 18, height: 2)
                    }
                    Spacer()
                }
            }

        case .instrument:
            HStack(spacing: 6) {
                VStack(spacing: 3) {
                    Canvas { ctx, size in
                        let c = CGPoint(x: size.width / 2, y: size.height * 0.82)
                        var arc = Path()
                        arc.addArc(center: c, radius: 14, startAngle: .degrees(-160), endAngle: .degrees(-20), clockwise: false)
                        ctx.stroke(arc, with: .color(ink3), lineWidth: 1)
                        var needle = Path()
                        needle.move(to: c)
                        needle.addLine(to: CGPoint(x: c.x + 11, y: c.y - 6))
                        ctx.stroke(needle, with: .color(Palette.accent), lineWidth: 1.2)
                    }
                    .frame(width: 34, height: 28)
                    Text("94%")
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ink)
                }
                Rectangle().fill(line).frame(width: 0.5)
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(0..<8, id: \.self) { i in
                        VStack(spacing: 1.5) {
                            let h = [1, 3, 1, 5, 2, 1, 6, 4][i]
                            ForEach(0..<6, id: \.self) { s in
                                RoundedRectangle(cornerRadius: 0.5)
                                    .fill((5 - s) < h ? (i == 7 ? upbeat : calm) : ink3.opacity(0.22))
                                    .frame(width: 4, height: 2.5)
                            }
                        }
                    }
                }
                Rectangle().fill(line).frame(width: 0.5)
                VStack(spacing: 7) {
                    ForEach([0.9, 0.72, 0.55], id: \.self) { pos in
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(ink3.opacity(0.35)).frame(height: 1)
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(pos > 0.85 ? Palette.accent : ink)
                                    .frame(width: 4, height: 6)
                                    .offset(x: max(0, geo.size.width * pos - 4))
                            }
                        }
                        .frame(height: 6)
                    }
                }
                .frame(width: 32)
            }

        case .journal:
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Zen Operator — 94%")
                        .font(.system(size: 8.5, design: .serif))
                        .foregroundStyle(ink)
                    HStack(spacing: 4) {
                        Rectangle().fill(Palette.accent).frame(width: 1.5, height: 7)
                        RoundedRectangle(cornerRadius: 1).fill(calm).frame(width: 38, height: 2)
                    }
                    Text("· · · 3 quiet days")
                        .font(.system(size: 6.5))
                        .italic()
                        .foregroundStyle(ink3)
                    HStack(spacing: 4) {
                        Circle().fill(calm).frame(width: 4, height: 4)
                        RoundedRectangle(cornerRadius: 1).fill(upbeat).frame(width: 30, height: 2)
                    }
                    Spacer()
                }
                Spacer()
                Rectangle().fill(line).frame(width: 0.5)
                VStack(alignment: .leading, spacing: 4) {
                    RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 24, height: 2)
                    RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.6)).frame(width: 28, height: 2)
                    RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 20, height: 2)
                    Spacer()
                }
                .frame(width: 34)
            }

        case .poster:
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text("94")
                        .font(.system(size: 30, weight: .ultraLight).monospacedDigit())
                        .foregroundStyle(ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .offset(x: -2, y: -4)
                    Rectangle().fill(Palette.accent).frame(width: 1.5)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ZEN")
                            .font(.system(size: 6.5, weight: .bold))
                            .tracking(1)
                            .foregroundStyle(ink)
                        RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 28, height: 2)
                        Spacer()
                        Text("24  61")
                            .font(.system(size: 7.5, weight: .light).monospacedDigit())
                            .foregroundStyle(ink.opacity(0.7))
                    }
                    .padding(.leading, 6)
                    .frame(width: 48, alignment: .leading)
                }
                .frame(height: 36)
                Rectangle().fill(line).frame(height: 0.5)
                HStack(alignment: .bottom, spacing: 5) {
                    ForEach(0..<12, id: \.self) { i in
                        Rectangle()
                            .fill(i == 11 ? Palette.accent : (i == 3 || i == 8 ? calm : ink3.opacity(0.4)))
                            .frame(width: 1.5, height: i == 8 ? 10 : (i == 11 ? 7 : 3))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 5)
            }

        case .orbit:
            HStack(spacing: 8) {
                ZStack {
                    Circle().stroke(ink3.opacity(0.25), style: StrokeStyle(lineWidth: 0.6, dash: [2, 2])).frame(width: 44, height: 44)
                    Circle().stroke(ink3.opacity(0.38), style: StrokeStyle(lineWidth: 0.6, dash: [2, 2])).frame(width: 24, height: 24)
                    Circle().fill(Palette.accent).frame(width: 6, height: 6)
                    Circle().fill(calm).frame(width: 5, height: 5).offset(x: 9, y: -7)
                    Circle().fill(upbeat).frame(width: 4.5, height: 4.5).offset(x: 16, y: 4)
                    Circle().fill(refl).frame(width: 4, height: 4).offset(x: -14, y: -10)
                    Rectangle().fill(Palette.accent).frame(width: 1.2, height: 4).offset(y: -22)
                }
                .frame(width: 54, height: 54)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Zen Operator")
                        .font(.system(size: 8.5, design: .serif))
                        .foregroundStyle(ink)
                    Text("94%")
                        .font(.system(size: 13, weight: .ultraLight).monospacedDigit())
                        .foregroundStyle(ink)
                    RoundedRectangle(cornerRadius: 1).fill(ink3).frame(width: 34, height: 2)
                    Spacer()
                }
                Spacer()
            }

        case .spotlight:
            VStack(alignment: .leading, spacing: 4) {
                Text("Chillest voice in your circle.")
                    .font(.system(size: 8.5, design: .serif))
                    .foregroundStyle(ink)
                ForEach(0..<3, id: \.self) { idx in
                    HStack(spacing: 4) {
                        Text("0\(idx + 1)")
                            .font(.system(size: 6.5, design: .monospaced))
                            .foregroundStyle(idx == 0 ? Palette.accent : ink3)
                        if idx == 0 {
                            Rectangle().fill(Palette.accent).frame(width: 1.5, height: 7)
                        }
                        RoundedRectangle(cornerRadius: 1).fill(ink.opacity(idx == 0 ? 0.85 : 0.45)).frame(width: 24, height: 2.5)
                        if idx == 0 {
                            Capsule().stroke(calm, lineWidth: 0.6).frame(width: 18, height: 6)
                        }
                        Spacer()
                        RoundedRectangle(cornerRadius: 1).fill(idx == 1 ? upbeat : calm).frame(width: 26, height: 2)
                    }
                    .padding(.vertical, 1.5)
                    .padding(.horizontal, 3)
                    .background(idx == 0 ? Palette.accent.opacity(0.08) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Spacer()
            }
        }
    }
}

// MARK: - How It Works & Local Privacy Popover (`ⓘ`)

struct VibeHowItWorksPopover: View {
    let report: VibeAnalytics.Report?
    let isScanning: Bool
    let scanStatus: String?
    let onScanUntagged: () -> Void
    let onRescanAll: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    @State private var phase: CGFloat = 0

    var body: some View {
        TabVisibilityReader { _, windowOnScreen in
            let shouldAnimateTrace = WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: windowOnScreen,
                isWindowKey: activeState == .key,
                reduceMotion: reduceMotion
            )
            popoverContent
                .onAppear { syncPhase(active: shouldAnimateTrace) }
                .onChange(of: shouldAnimateTrace) { _, active in syncPhase(active: active) }
                .onDisappear { syncPhase(active: false) }
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Editorial header
            HStack(alignment: .firstTextBaseline) {
                Text("How Voice Vibes works")
                    .font(.system(size: 16, design: .serif))
                    .italic()
                    .foregroundStyle(VibePalette.ink(scheme))
                Spacer()
                Text("100% local on Mac")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
            }

            // Minimal hairline acoustic trace (zero boxes)
            signalTraceVisual
                .frame(height: 44)

            Text("SenseVoice runs privately on Apple Silicon to tag vocal tone across your dictations and named meeting speakers. Only tiny mood labels are written to local files — audio never leaves your Mac.")
                .font(.system(size: 11.5))
                .lineSpacing(2)
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.68))
                .fixedSize(horizontal: false, vertical: true)

            Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)

            // Clean tabular weights ledger (no colored boxes)
            VStack(alignment: .leading, spacing: 6) {
                Text("Chill weights")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
                HStack(spacing: 0) {
                    weightItem("Calm", "100", .neutral)
                    weightItem("Upbeat", "72", .happy)
                    weightItem("Reflect", "65", .sad)
                    weightItem("Excited", "45", .surprised)
                    weightItem("Heated", "0", .angry)
                }
            }

            Text("Calm solo dictations are discounted (0.20×) so flat typing voice doesn’t skew your score, and Your Circle compares your meeting voice apples-to-apples with everyone else.")
                .font(.system(size: 10.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.56))
                .fixedSize(horizontal: false, vertical: true)

            Text("Generic diarization labels (Speaker 1, Speaker 2) are hidden. Switch layouts anytime in Settings → Vibes.")
                .font(.system(size: 10.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.48))
                .fixedSize(horizontal: false, vertical: true)

            Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)

            HStack(spacing: 12) {
                if isScanning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(scanStatus ?? "Scanning…")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.55))
                    }
                } else {
                    if let report, report.untaggedMeetingCount > 0 {
                        Button(action: onScanUntagged) {
                            Text("Scan \(report.untaggedMeetingCount) unread →")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Palette.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    Button(action: onRescanAll) {
                        Text("Rescan all meetings")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.72))
                    }
                    .buttonStyle(.plain)
                    .disabled(!MeetingEmotionAnalyzer.isModelCached)
                }
                Spacer()
            }
        }
        .padding(18)
        .frame(width: 344)
        .background(VibePalette.popoverSurface(scheme))
    }

    private func syncPhase(active: Bool) {
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) { phase = 0 }
        if active {
            withAnimation(.linear(duration: 3.6).repeatForever(autoreverses: false)) {
                phase = 1
            }
        }
    }

    private var signalTraceVisual: some View {
        VStack(spacing: 6) {
            Canvas { ctx, size in
                let midY = size.height * 0.5
                let leftX: CGFloat = 4
                let rightX = size.width - 4
                let span = rightX - leftX

                // Hairline rail
                var rail = Path()
                rail.move(to: CGPoint(x: leftX, y: midY))
                rail.addLine(to: CGPoint(x: rightX, y: midY))
                ctx.stroke(rail, with: .color(VibePalette.hairline(scheme)), lineWidth: 0.7)

                // Subtle acoustic wave on left third
                var wave = Path()
                let waveEnd = leftX + span * 0.34
                let steps = 28
                for i in 0...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let x = leftX + t * (waveEnd - leftX)
                    let env = sin(t * .pi)
                    let y = midY + sin(t * .pi * 5.0 + phase * .pi * 2.0) * 7.5 * env
                    if i == 0 { wave.move(to: CGPoint(x: x, y: y)) }
                    else { wave.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.stroke(wave, with: .color(VibePalette.mood(.neutral, scheme)), lineWidth: 1.2)

                // Center Core ML orange caret node
                let midX = leftX + span * 0.52
                ctx.fill(
                    Path(roundedRect: CGRect(x: midX - 1, y: midY - 7, width: 2, height: 14), cornerRadius: 1),
                    with: .color(Palette.accent)
                )

                // Right mood beads (stored locally)
                let moods: [MeetingEmotion] = [.neutral, .happy, .sad, .surprised]
                for (idx, m) in moods.enumerated() {
                    let bx = leftX + span * (0.72 + CGFloat(idx) * 0.08)
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: bx - 2.5, y: midY - 2.5, width: 5, height: 5)),
                        with: .color(VibePalette.mood(m, scheme))
                    )
                }
            }
            .frame(height: 24)

            HStack {
                Text("Voice")
                Spacer()
                Text("SenseVoice · Core ML")
                    .foregroundStyle(Palette.accent.opacity(0.9))
                Spacer()
                Text("This Mac only")
            }
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
        }
    }

    private func weightItem(_ label: String, _ score: String, _ mood: MeetingEmotion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle()
                    .fill(VibePalette.mood(mood, scheme))
                    .frame(width: 4.5, height: 4.5)
                Text(score)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(VibePalette.ink(scheme))
            }
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
